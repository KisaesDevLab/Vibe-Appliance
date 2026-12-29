#!/usr/bin/env bash
# infra/tailscale-up.sh — install + bring up Tailscale on the host.
#
# Idempotency: if tailscaled is already installed and the node is
#   already authenticated, this is a no-op aside from re-applying the
#   `tailscale serve` config (also idempotent — tailscale serve diffs).
# Reverse: `sudo tailscale logout && sudo apt-get remove -y tailscale`.
#
# Sourced from bootstrap.sh's phase_tailscale OR runnable standalone:
#   sudo /opt/vibe/appliance/infra/tailscale-up.sh
#
# Inputs (env or sourced shared.env):
#   CONFIG_TAILSCALE_AUTHKEY   pre-shared authkey for unattended `tailscale up`.
#                              May be empty on a re-run if the node is already authed.
#
# After bring-up, configures `tailscale serve` to proxy
#   https://<host>.<tailnet>.ts.net        →  http://127.0.0.1:80   (tailscale mode)
#   https://<host>.<tailnet>.ts.net:8443   →  http://127.0.0.1:80   (lan / domain mode,
#   where Caddy itself publishes 0.0.0.0:443 — see lib/tailscale-serve.sh)
# so all incoming tailnet HTTPS lands on local Caddy. Caddy's path-
# prefix routes (rendered by lib/render-caddyfile.sh in tailscale or
# domain-with-tailscale modes) then dispatch per app.

set -euo pipefail

# Standalone? Source siblings.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  _self_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  APPLIANCE_DIR="${APPLIANCE_DIR:-$(cd "${_self_dir}/.." && pwd)}"
  export APPLIANCE_DIR
  # shellcheck source=/dev/null
  . "${APPLIANCE_DIR}/lib/log.sh"
  log_init
  log_set_phase "tailscale"
fi

VIBE_DIR="${VIBE_DIR:-/opt/vibe}"

# shellcheck source=/dev/null
. "${APPLIANCE_DIR:-/opt/vibe/appliance}/lib/tailscale-serve.sh"

# Network mode decides the serve port (lib/tailscale-serve.sh). Bootstrap
# passes CONFIG_MODE; standalone and console runs read it from state.json.
TS_MODE="${CONFIG_MODE:-}"
if [[ -z "$TS_MODE" ]]; then
  TS_MODE="$(python3 -c 'import json,sys
try: print((json.load(open(sys.argv[1])).get("config") or {}).get("mode") or "lan")
except Exception: print("lan")' "${VIBE_STATE_FILE:-${VIBE_DIR}/state.json}" 2>/dev/null || echo lan)"
fi
TS_SERVE_PORT="$(ts_serve_port_for_mode "$TS_MODE")"

# Authkey via env (bootstrap's flag path exports CONFIG_TAILSCALE_AUTHKEY),
# falling back to TAILSCALE_AUTHKEY in /opt/vibe/env/appliance.env (the
# admin panel's "Install Tailscale" button path). The fallback lets the
# script run unattended from the panel without the caller having to
# wire env vars through nsenter.
AUTHKEY="${CONFIG_TAILSCALE_AUTHKEY:-${TAILSCALE_AUTHKEY:-}}"
if [[ -z "$AUTHKEY" && -f /opt/vibe/env/appliance.env ]]; then
  AUTHKEY="$(grep -m1 '^TAILSCALE_AUTHKEY=' /opt/vibe/env/appliance.env 2>/dev/null | cut -d= -f2- || true)"
fi

tailscale_install() {
  if command -v tailscale >/dev/null 2>&1; then
    log_info "tailscale already installed: $(tailscale version | head -1)"
    return 0
  fi

  log_step "installing tailscale via apt"
  export DEBIAN_FRONTEND=noninteractive
  {
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends curl ca-certificates gnupg

    # Use Tailscale's official apt repo (stable channel for Ubuntu 24.04
    # 'noble'). Falls back gracefully if curl can't reach pkgs.tailscale.com.
    curl -fsSL https://pkgs.tailscale.com/stable/ubuntu/noble.noarmor.gpg \
      -o /usr/share/keyrings/tailscale-archive-keyring.gpg
    curl -fsSL https://pkgs.tailscale.com/stable/ubuntu/noble.tailscale-keyring.list \
      -o /etc/apt/sources.list.d/tailscale.list

    apt-get update -qq
    apt-get install -y -qq --no-install-recommends tailscale
  } >>"$VIBE_LOG_FILE" 2>&1

  log_ok "tailscale installed: $(tailscale version | head -1)"
}

tailscale_bring_up() {
  log_step "checking tailscale state"
  systemctl enable --now tailscaled >>"$VIBE_LOG_FILE" 2>&1 || \
    die "Could not start tailscaled. systemctl status tailscaled for details."

  local status
  status="$(tailscale status --json 2>/dev/null | python3 -c 'import json,sys
try: d=json.load(sys.stdin)
except: print("error"); sys.exit()
print(d.get("BackendState","unknown"))' 2>/dev/null || echo error)"

  if [[ "$status" == "Running" ]]; then
    local self
    self="$(tailscale status --json 2>/dev/null | python3 -c 'import json,sys
d=json.load(sys.stdin)
print(d["Self"]["DNSName"].rstrip("."))' 2>/dev/null || echo unknown)"
    log_ok "tailscale already authenticated as ${self}"
    return 0
  fi

  if [[ -z "$AUTHKEY" ]]; then
    log_check_fail "Tailscale authkey required" \
      "tailscale is installed but not authenticated, and no --tailscale-authkey was provided." \
      "cause:Re-running on an existing host without re-passing the authkey." \
      "diagnose:tailscale status" \
      "fix:Generate a reusable authkey at https://login.tailscale.com/admin/settings/keys" \
      "fix:Re-run: sudo bootstrap.sh --tailscale-authkey tskey-auth-..."
    die "tailscale not authenticated and no authkey provided"
  fi

  log_step "authenticating tailscale (this may take 5-10 seconds)"
  # From a file, not an argument: arguments are visible to every user in `ps`.
  local _key_file _ts_rc=0
  _key_file="$(mktemp)"   # mktemp makes it readable by root only
  printf '%s' "$AUTHKEY" >"$_key_file"
  tailscale up --authkey="file:$_key_file" --hostname="${TS_HOSTNAME:-$(hostname)}" \
       >>"$VIBE_LOG_FILE" 2>&1 || _ts_rc=$?
  rm -f "$_key_file"
  if (( _ts_rc != 0 )); then
    die "tailscale up failed. Check $VIBE_LOG_FILE; common cause is an expired or single-use authkey already consumed."
  fi
  log_ok "tailscale up: $(tailscale status | head -1)"
}

# Configure `tailscale serve` so all tailnet HTTPS:443 traffic lands on
# local Caddy at 127.0.0.1:80. Caddy then routes by Host header / path.
tailscale_configure_serve() {
  log_step "configuring tailscale serve :${TS_SERVE_PORT} → http://127.0.0.1:80" mode="$TS_MODE"

  # Wipe any prior serve config (idempotent).
  tailscale serve reset >>"$VIBE_LOG_FILE" 2>&1 || true

  # `tailscale serve --https=…` blocks indefinitely on cert acquisition
  # when the tailnet doesn't have HTTPS certificates enabled. Probe
  # status JSON for CertDomains; if empty, skip all serve rules and
  # surface a clear hint instead of hanging bootstrap.
  local ts_status_json
  ts_status_json="$(tailscale status --json 2>/dev/null || echo '{}')"
  local has_https
  has_https="$(echo "$ts_status_json" | python3 -c '
import json, sys
try:
    print("yes" if json.load(sys.stdin).get("CertDomains") else "no")
except Exception:
    print("no")' 2>/dev/null || echo no)"

  if [[ "$has_https" != "yes" ]]; then
    log_warn "skipping tailscale serve rules — HTTPS certificates not enabled in the tailnet" \
      "diagnose:visit https://login.tailscale.com/admin/dns and enable HTTPS Certificates" \
      "fix:after enabling, re-run: sudo bash /opt/vibe/appliance/infra/tailscale-up.sh"
    log_info "tailnet membership is up; HTTPS termination needs the admin-side toggle"
    return 0
  fi

  # `--bg` is supposed to return immediately, but old tailscale versions
  # and transient control-plane issues have hung this for minutes.
  # 30s is well past the expected ~1-2s for --bg to register the rule.
  if ! timeout 30 tailscale serve --bg --https="$TS_SERVE_PORT" http://127.0.0.1:80 >>"$VIBE_LOG_FILE" 2>&1; then
    log_warn "tailscale serve failed or timed out; the tailnet URL won't terminate TLS until this is fixed" \
      "diagnose:tailscale serve status; tailscale version" \
      "fix:sudo timeout 30 tailscale serve --bg --https=${TS_SERVE_PORT} http://127.0.0.1:80"
    return 0
  fi
  log_ok "tailscale serve configured"

  # Phase 8.5 Workstream A — Cockpit access via tailnet on :9090.
  # Tailscale's CA issues a valid HTTPS cert for the tailnet hostname on
  # any port, so https://<host>.<tailnet>.ts.net:9090 just works. Only
  # add the rule when Cockpit is actually installed.
  if dpkg -s cockpit >/dev/null 2>&1; then
    log_step "adding tailscale serve rule for cockpit (:9090)"
    if ! timeout 30 tailscale serve --bg --https=9090 https+insecure://localhost:9090 \
         >>"$VIBE_LOG_FILE" 2>&1; then
      log_warn "tailscale serve rule for :9090 failed or timed out; cockpit not reachable on the tailnet" \
        "diagnose:tailscale serve status" \
        "fix:sudo timeout 30 tailscale serve --bg --https=9090 https+insecure://localhost:9090"
    else
      log_ok "tailscale :9090 → cockpit configured"
    fi
  fi

  local ts_url
  ts_url="$(tailscale status --json 2>/dev/null | python3 -c 'import json,sys
d=json.load(sys.stdin)
n=d["Self"]["DNSName"].rstrip(".")
print("https://"+n)' 2>/dev/null || true)"
  if [[ -n "$ts_url" && "$TS_SERVE_PORT" != "443" ]]; then ts_url="${ts_url}:${TS_SERVE_PORT}"; fi
  if [[ -n "$ts_url" ]]; then
    log_info "tailnet URL: $ts_url"
  fi
}

tailscale_install

# SKIP_BRING_UP=1 — install the CLI + daemon, then exit. The admin
# panel's "Install Tailscale on host" button uses this; the panel's
# Connect button then drives `tailscale up`. Explicit systemctl
# enable here because the apt postinst's systemctl call can silently
# no-op when running under nsenter from a privileged container —
# leaving the package installed but the daemon dead. The socket-wait
# loop avoids racing the immediate-next /tailscale/status call.
if [[ "${SKIP_BRING_UP:-0}" == "1" ]]; then
  log_step "enabling tailscaled (skipping authentication)"
  systemctl enable --now tailscaled >>"$VIBE_LOG_FILE" 2>&1 || \
    log_warn "systemctl enable --now tailscaled returned non-zero — daemon may need manual start"
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    [[ -S /var/run/tailscale/tailscaled.sock ]] && break
    sleep 0.5
  done
  log_ok "tailscale CLI installed; bring-up skipped (SKIP_BRING_UP=1)"
  exit 0
fi

tailscale_bring_up
tailscale_configure_serve
