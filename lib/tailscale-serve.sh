# lib/tailscale-serve.sh — which tailnet HTTPS port fronts local Caddy.
#
# `tailscale serve --https=<port> http://127.0.0.1:80` gives the appliance
# a real-certificate address on the tailnet. tailscaled then listens on
# <tailnet-ip>:<port>. Caddy only binds 127.0.0.1 in tailscale mode; in
# LAN and domain mode it publishes 0.0.0.0:443, and the kernel refuses
# that bind while tailscaled holds 443 on the tailnet address — Docker
# fails to start Caddy with "address already in use". So:
#
#   tailscale mode     → 443   https://<host>.<tailnet>.ts.net/
#   lan / domain mode  → 8443  https://<host>.<tailnet>.ts.net:8443/
#
# The console mirrors this in console/lib/tailscale-serve.js; keep the
# two in step.
#
# Idempotency: ts_serve_converge only moves an existing rule that proxies
#   to local Caddy; a second run finds it on the right port and does
#   nothing. Other rules (Cockpit's :9090) are never touched.
# Reverse: sudo tailscale serve --https=8443 off && sudo tailscale serve --bg --https=443 http://127.0.0.1:80
#   (only correct in tailscale mode, or with Caddy stopped).

# shellcheck shell=bash

TS_SERVE_CADDY_TARGET="http://127.0.0.1:80"

ts_serve_port_for_mode() {
  if [[ "${1:-}" == "tailscale" ]]; then echo 443; else echo 8443; fi
}

# Print, one per line, every serve HTTPS port whose handler proxies to
# local Caddy. Reads `tailscale serve status --json` from stdin when
# given "-", otherwise runs it. Prints nothing on any error.
ts_serve_caddy_ports() {
  local json
  if [[ "${1:-}" == "-" ]]; then
    json="$(cat)"
  else
    command -v tailscale >/dev/null 2>&1 || return 0
    json="$(timeout 15 tailscale serve status --json 2>/dev/null)" || return 0
  fi
  python3 -c '
import json, sys
try:
    d = json.loads(sys.argv[1] or "{}") or {}
except Exception:
    sys.exit(0)
seen = []
for hostport, web in (d.get("Web") or {}).items():
    port = hostport.rsplit(":", 1)[-1]
    for h in ((web or {}).get("Handlers") or {}).values():
        proxy = str((h or {}).get("Proxy", "")).rstrip("/")
        if proxy in ("http://127.0.0.1:80", "http://localhost:80", "127.0.0.1:80", "localhost:80"):
            if port not in seen:
                seen.append(port)
            break
print("\n".join(seen))
' "$json" 2>/dev/null || true
}

# ts_serve_converge <mode>
# Move the serve rule that fronts Caddy onto the port for <mode>. Never
# creates one (that is infra/tailscale-up.sh's and the console's job).
# Returns non-zero only when a needed change failed.
ts_serve_converge() {
  local mode="${1:-}" want ports p rc=0
  want="$(ts_serve_port_for_mode "$mode")"
  ports="$(ts_serve_caddy_ports)"
  [[ -n "$ports" ]] || return 0
  if ! grep -qx "$want" <<<"$ports"; then
    log_step "moving tailscale serve for this appliance to port ${want}" mode="$mode"
    if ! timeout 30 tailscale serve --bg --https="$want" "$TS_SERVE_CADDY_TARGET" >>"${VIBE_LOG_FILE:-/dev/null}" 2>&1; then
      log_warn "could not add the tailscale serve rule on port ${want}; the tailnet HTTPS address is off until it is added" \
        "diagnose:sudo tailscale serve status" \
        "fix:sudo timeout 30 tailscale serve --bg --https=${want} ${TS_SERVE_CADDY_TARGET}"
      rc=1
      # In tailscale mode the old rule (8443) harms nothing: keep it so
      # the tailnet HTTPS address still works. Outside it the old rule is
      # on 443 and keeps Caddy from starting, so it goes regardless.
      [[ "$want" == "443" ]] && return 1
    fi
  fi
  for p in $ports; do
    [[ "$p" == "$want" ]] && continue
    if timeout 30 tailscale serve --https="$p" off >>"${VIBE_LOG_FILE:-/dev/null}" 2>&1; then
      log_info "removed tailscale serve rule on port ${p}" mode="$mode"
    else
      log_warn "could not remove the tailscale serve rule on port ${p}" \
        "diagnose:sudo tailscale serve status" \
        "fix:sudo tailscale serve --https=${p} off"
      rc=1
    fi
  done
  return "$rc"
}
