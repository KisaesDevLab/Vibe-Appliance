# lib/preflight.sh — pre-flight checks for bootstrap phase 1.
#
# Idempotency: every check is read-only; calling preflight_run_all twice
#   produces the same result.
# Reverse: none (read-only).
#
# Each check is its own function. They:
#   - return 0 on PASS or WARN (warn is non-fatal; the user is told but
#     bootstrap continues)
#   - return 1 on FAIL — and emit a canonical recovery-hint block via
#     log_check_fail, per docs/PLAN.md §6.2.
#
# The format is:
#   what failed → common causes → diagnose command → fix command → next step
#
# preflight_run_all aggregates, and is the single entry point used by
# bootstrap.sh phase 1.

# shellcheck shell=bash
# shellcheck source=lib/log.sh
# Depends on: log_check_pass, log_check_warn, log_check_fail (from lib/log.sh)

# ---- OS check ----------------------------------------------------------
# Ubuntu 24.04 LTS: PASS. Ubuntu 22.04: WARN (it'll probably work, but it's
# not the supported target). Anything else: FAIL.
preflight_os() {
  local title="OS is Ubuntu 24.04 LTS"

  if [[ ! -r /etc/os-release ]]; then
    log_check_fail "$title" \
      "/etc/os-release is missing — cannot identify the OS." \
      "cause:This host is not running a standard Linux distribution." \
      "cause:/etc was modified or corrupted." \
      "diagnose:cat /etc/os-release" \
      "diagnose:lsb_release -a" \
      "fix:Reinstall on a fresh Ubuntu 24.04 LTS host. The Vibe Appliance does not support other distributions."
    return 1
  fi

  # shellcheck disable=SC1091
  . /etc/os-release

  if [[ "${ID:-}" != "ubuntu" ]]; then
    log_check_fail "$title" \
      "Detected ${PRETTY_NAME:-unknown} — the appliance requires Ubuntu." \
      "cause:You're on Debian, RHEL/CentOS/Rocky/Alma, Fedora, or another non-Ubuntu distro." \
      "cause:You're on a derivative that doesn't set ID=ubuntu in /etc/os-release." \
      "diagnose:cat /etc/os-release" \
      "fix:Reinstall on Ubuntu 24.04 LTS. The fastest path is a fresh DigitalOcean droplet (s-1vcpu-2gb, Ubuntu 24.04 LTS x64)."
    return 1
  fi

  case "${VERSION_ID:-}" in
    24.04)
      log_check_pass "$title"
      return 0
      ;;
    22.04)
      log_check_warn "$title" \
        "Detected Ubuntu 22.04. The appliance targets 24.04; 22.04 is unsupported but may work. Upgrade is recommended."
      return 0
      ;;
    20.04|18.04|16.04)
      log_check_fail "$title" \
        "Detected Ubuntu ${VERSION_ID}. The appliance requires 24.04." \
        "cause:Long-running server that hasn't been upgraded." \
        "cause:DigitalOcean image still on an older LTS." \
        "diagnose:lsb_release -a" \
        "fix:Reinstall on a fresh Ubuntu 24.04 LTS host." \
        "fix:If migrating, do an in-place do-release-upgrade FIRST and verify before running bootstrap."
      return 1
      ;;
    *)
      log_check_fail "$title" \
        "Detected Ubuntu ${VERSION_ID:-unknown} — the appliance only supports 24.04 (with a soft warning for 22.04)." \
        "cause:Pre-release or non-LTS Ubuntu." \
        "diagnose:lsb_release -a" \
        "fix:Reinstall on Ubuntu 24.04 LTS."
      return 1
      ;;
  esac
}

# ---- root / sudo check -------------------------------------------------
preflight_root() {
  local title="Running as root (or via sudo)"
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    log_check_fail "$title" \
      "bootstrap.sh must be run as root. Re-run with sudo." \
      "cause:You ran the script directly as a regular user." \
      "diagnose:id" \
      "fix:sudo ${BASH_SOURCE[1]:-/opt/vibe/appliance/bootstrap.sh}" \
      "fix:Or pipe the installer through sudo: curl -fsSL https://raw.githubusercontent.com/KisaesDevLab/Vibe-Appliance/main/bootstrap.sh | sudo bash"
    return 1
  fi
  log_check_pass "$title"
}

# ---- RAM check ---------------------------------------------------------
# Hard floor: 1.5 GiB. Warn between 1.5 and 2 GiB. Comfortable: 2 GiB+ for
# Phase 1 core. Once apps are toggled on the realistic floor will rise but
# Phase 1 is just core (Caddy + Postgres + Redis + Console).
preflight_ram() {
  local title="System RAM ≥ 2 GiB"
  local mem_kb mem_mib
  mem_kb="$(awk '/^MemTotal:/ {print $2}' /proc/meminfo)"
  if [[ -z "$mem_kb" ]]; then
    log_check_fail "$title" \
      "Could not read /proc/meminfo." \
      "cause:Non-standard kernel or container without /proc mounted." \
      "diagnose:cat /proc/meminfo | head" \
      "fix:Run on a real Linux host or VM, not a stripped container."
    return 1
  fi
  mem_mib=$((mem_kb / 1024))

  if (( mem_mib < 1500 )); then
    log_check_fail "$title" \
      "Detected ${mem_mib} MiB — below the 1.5 GiB hard minimum." \
      "cause:Droplet/VM size too small (e.g. s-1vcpu-1gb)." \
      "diagnose:free -h" \
      "fix:Resize to at least s-1vcpu-2gb on DigitalOcean (or 2 GB equivalent on Hetzner/EC2)." \
      "fix:After resize, reboot and re-run bootstrap."
    return 1
  fi

  if (( mem_mib < 2000 )); then
    log_check_warn "$title" \
      "Detected ${mem_mib} MiB — above the hard floor but below the 2 GiB target. Likely workable for a couple of apps; tight if you enable all six."
    return 0
  fi

  log_check_pass "$title"
}

# ---- Disk check --------------------------------------------------------
# ≥ 20 GiB free on the filesystem that holds /var/lib/docker (or / if
# Docker isn't installed yet).
preflight_disk() {
  local title="Disk ≥ 20 GiB free"
  local target="/var/lib/docker"
  [[ -d "$target" ]] || target="/"

  # df -BG gives whole gibibytes; column 4 is "Available".
  local free_gib
  free_gib="$(df -BG --output=avail "$target" 2>/dev/null | tail -n1 | tr -d ' G')"
  if [[ -z "$free_gib" ]] || ! [[ "$free_gib" =~ ^[0-9]+$ ]]; then
    log_check_fail "$title" \
      "Could not determine free disk on ${target}." \
      "diagnose:df -h ${target}" \
      "fix:Make sure ${target} exists and is on a real filesystem."
    return 1
  fi

  # On a box that is already set up, this runs before every repair and update.
  # 20 GiB is what a new install needs; refusing to repair a box that has less
  # would leave it broken.
  if (( free_gib < 20 && free_gib >= 5 )) && [[ -s "${VIBE_ENV_SHARED:-${VIBE_DIR:-/opt/vibe}/env/shared.env}" ]]; then
    log_check_warn "$title" \
      "Only ${free_gib} GiB free on ${target}. Going on, because this appliance is already installed. Free up space soon: sudo docker image prune -a; sudo du -shx /var/* /opt/vibe/data/* | sort -h | tail -20"
    return 0
  fi

  if (( free_gib < 20 )); then
    log_check_fail "$title" \
      "Only ${free_gib} GiB free on ${target} — minimum is 20 GiB." \
      "cause:Small droplet plan." \
      "cause:Pre-existing data on the host." \
      "diagnose:df -h" \
      "diagnose:du -shx /var/* /home/* 2>/dev/null | sort -h | tail -20" \
      "fix:Resize to a larger droplet (DigitalOcean s-1vcpu-2gb has 50 GiB; one tier up has 80 GiB)." \
      "fix:Or clean up large directories shown by the diagnose command above."
    return 1
  fi

  if (( free_gib < 40 )); then
    log_check_warn "$title" \
      "${free_gib} GiB free — above the 20 GiB minimum. With all six apps + database + backups you'll want 40 GiB+ within a few months."
    return 0
  fi

  log_check_pass "$title"
}

# ---- hostname check ----------------------------------------------------
preflight_hostname() {
  local title="Hostname is set (not localhost)"
  local hn
  hn="$(hostname 2>/dev/null || true)"

  if [[ -z "$hn" ]]; then
    log_check_fail "$title" \
      "hostname is empty." \
      "cause:/etc/hostname is missing or empty." \
      "diagnose:cat /etc/hostname" \
      "diagnose:hostnamectl status" \
      "fix:sudo hostnamectl set-hostname your-server-name" \
      "fix:sudo systemctl restart systemd-hostnamed"
    return 1
  fi

  if [[ "$hn" == "localhost" || "$hn" == "localhost.localdomain" ]]; then
    log_check_fail "$title" \
      "hostname is '${hn}' — this breaks Caddy, Avahi, and Tailscale in non-obvious ways." \
      "cause:Default DigitalOcean image without setup completed." \
      "cause:Custom image where /etc/hostname wasn't set." \
      "diagnose:hostnamectl status" \
      "fix:sudo hostnamectl set-hostname your-server-name (e.g. 'vibe' or 'firm-vibe')" \
      "fix:sudo systemctl restart systemd-hostnamed"
    return 1
  fi

  log_check_pass "$title"
}

# ---- DNS resolution check ----------------------------------------------
# Resolve a known stable hostname. We don't care which IP we get, only
# that resolution works at all.
preflight_dns() {
  local title="DNS resolution works"
  if ! getent hosts ghcr.io >/dev/null 2>&1; then
    log_check_fail "$title" \
      "Cannot resolve ghcr.io via the system resolver." \
      "cause:/etc/resolv.conf points at an unreachable DNS server." \
      "cause:DigitalOcean nameservers temporarily down." \
      "cause:Egress UDP 53 blocked by an upstream firewall." \
      "diagnose:cat /etc/resolv.conf" \
      "diagnose:resolvectl status" \
      "diagnose:getent hosts ghcr.io" \
      "fix:sudo sh -c 'echo nameserver 1.1.1.1 >> /etc/resolv.conf'  (temporary)" \
      "fix:Or fix systemd-resolved: sudo systemctl restart systemd-resolved"
    return 1
  fi
  log_check_pass "$title"
}

# ---- port-free check ---------------------------------------------------
# Phase 1 doesn't bind any ports yet, so 80/443 must be free. Once Caddy
# is running (Phase 2) this check will need to recognise our own listener;
# for now any listener fails.
_preflight_port_check() {
  local port="$1"
  # ss is in iproute2, always present on Ubuntu Server.
  ss -Hltn "sport = :${port}" 2>/dev/null | head -n1
}

# True when EVERY listener on the port is tailscaled bound to a tailnet
# address (100.64.0.0/10 or fd7a:115c:a1e0::/48). That is what
# `tailscale serve --https=<port>` (infra/tailscale-up.sh) leaves behind:
# tailscaled binds the port on its tailnet IP only, pinned to the
# tailscale0 device. Without root, ss -p shows no process names, so
# this returns false and the generic check applies.
_preflight_port_tailscale_only() {
  local port="$1"
  local lines
  lines="$(ss -Hltnp "sport = :${port}" 2>/dev/null)"
  [[ -n "$lines" ]] || return 1
  local line local_addr
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    [[ "$line" == *'"tailscaled"'* ]] || return 1
    local_addr="$(awk '{print $4}' <<<"$line")"
    local_addr="${local_addr#[}"
    case "$local_addr" in
      100.*) # 100.64.0.0/10 → second octet 64..127
        local o2="${local_addr#100.}"; o2="${o2%%.*}"
        [[ "$o2" =~ ^[0-9]+$ ]] && (( o2 >= 64 && o2 <= 127 )) || return 1 ;;
      fd7a:115c:a1e0:*) ;;
      *) return 1 ;;
    esac
  done <<<"$lines"
  return 0
}

preflight_port() {
  local port="$1"
  local owner_container="${2:-vibe-caddy}"
  local title="Port ${port} is free"
  local listener
  listener="$(_preflight_port_check "$port")"

  if [[ -n "$listener" ]]; then
    # Try to identify the process; needs root for -p.
    local who=""
    if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
      who="$(ss -Hltnp "sport = :${port}" 2>/dev/null | head -n1)"
    fi

    # Tailscale Serve: on a re-run in tailscale mode, tailscaled holding
    # the port on the tailnet IP is our own `tailscale serve` rule, not a
    # conflict — Caddy binds 127.0.0.1 in that mode (_write_compose_env_file
    # in bootstrap.sh), and tailscaled's socket is pinned to tailscale0, so
    # the two coexist. In domain/LAN mode Caddy binds 0.0.0.0, which the
    # kernel refuses while tailscaled holds the same port, so it stays a
    # failure there, with a hint aimed at the actual cause.
    if _preflight_port_tailscale_only "$port"; then
      if [[ "${CONFIG_MODE:-}" == "tailscale" ]]; then
        log_check_pass "$title (tailnet address held by tailscale serve; Caddy binds 127.0.0.1)"
        return 0
      fi
      log_check_fail "$title" \
        "Tailscale Serve is listening on port ${port} of this host's tailnet address, so Caddy cannot publish ${port} in ${CONFIG_MODE:-this} mode." \
        "cause:Someone ran \`tailscale serve\` or \`tailscale funnel\` on port ${port} by hand. (Outside tailscale mode this appliance serves its tailnet address on 8443, and bootstrap moves its own older :443 rule there before this check.)" \
        "cause:Moving this appliance's own rule off :443 failed just now; the warning above this check says why." \
        "diagnose:sudo tailscale serve status" \
        "fix:Turn off only the :${port} rule (Tailscale and other Serve rules keep running): sudo tailscale serve --https=${port} off" \
        "fix:For the tailnet HTTPS address in this mode: sudo tailscale serve --bg --https=8443 http://127.0.0.1:80" \
        "fix:Re-run bootstrap. Pre-flight should now pass."
      [[ -n "$who" ]] && printf '        Listener: %s\n\n' "$who" >&2 || true
      return 1
    fi

    # Idempotency: if our own container is already running, the port
    # being held by docker-proxy is the EXPECTED state on a re-run,
    # not a conflict. Bootstrap must converge on a healthy install.
    # The check requires both signals — listener is docker-proxy AND
    # the named container is up — to avoid passing on a port held
    # by some unrelated docker container.
    if [[ "$who" == *docker-proxy* ]] \
       && command -v docker >/dev/null 2>&1 \
       && docker ps --filter "name=^${owner_container}$" --filter status=running --format '{{.Names}}' 2>/dev/null \
            | grep -q "^${owner_container}\$"; then
      log_check_pass "$title (held by ${owner_container} from prior bootstrap)"
      return 0
    fi

    # Orphan-rename detection: docker-proxy is holding the port, the
    # canonical container name is absent, but compose has a running
    # container for this service under a different name. That's the
    # state docker compose leaves behind when a 'compose up
    # --force-recreate' is interrupted mid-recreation — the old
    # container gets renamed with a hash prefix and never replaced.
    # The "stop and rm vibe-caddy" hint the generic message offers is
    # a no-op in this case (there IS no vibe-caddy to stop), so
    # surface the actual fix: docker rename.
    #
    # owner_container is "vibe-<service>"; the compose service name
    # is the part after "vibe-". docker-compose.yml sets the project
    # name to "vibe", so filtering by both project + service labels
    # uniquely identifies a Vibe-owned container regardless of name.
    if [[ "$who" == *docker-proxy* ]] \
       && command -v docker >/dev/null 2>&1; then
      local service_name="${owner_container#vibe-}"
      local orphan
      orphan="$(docker ps \
                  --filter "label=com.docker.compose.project=vibe" \
                  --filter "label=com.docker.compose.service=${service_name}" \
                  --filter status=running \
                  --format '{{.Names}}' 2>/dev/null \
                | grep -v "^${owner_container}\$" | head -n1)"
      if [[ -n "$orphan" ]]; then
        log_check_fail "$title (orphaned container)" \
          "An orphan container '${orphan}' is bound to port ${port}." \
          "cause:A prior 'docker compose up --force-recreate' was interrupted mid-recreation. Compose renamed the old container with a hash prefix and never replaced it, so the live container has the compose service label '${service_name}' but its name doesn't match what bootstrap expects (${owner_container})." \
          "diagnose:sudo docker ps --filter label=com.docker.compose.service=${service_name}" \
          "fix:Rename the orphan to its canonical name — instant, no restart, no downtime: sudo docker rename ${orphan} ${owner_container}" \
          "fix:Re-run bootstrap. Pre-flight should now pass."

        [[ -n "$who" ]] && printf '        Listener: %s\n\n' "$who" >&2 || true
        return 1
      fi
    fi

    log_check_fail "$title" \
      "Something is already listening on port ${port}." \
      "cause:An existing service (Apache, Nginx, Plesk, dev server) is bound to ${port}." \
      "cause:A previous Vibe install left a container running and bootstrap state was wiped." \
      "cause:A test process (e.g. \`nc -l ${port}\`) was left running." \
      "diagnose:sudo ss -ltnp 'sport = :${port}'" \
      "diagnose:sudo lsof -iTCP:${port} -sTCP:LISTEN" \
      "fix:Stop the conflicting service: sudo systemctl stop <service-name>." \
      "fix:Disable on boot: sudo systemctl disable <service-name>." \
      "fix:If it's a leftover Vibe container: sudo docker stop ${owner_container} 2>/dev/null; sudo docker rm ${owner_container} 2>/dev/null"

    [[ -n "$who" ]] && printf '        Listener: %s\n\n' "$who" >&2 || true
    return 1
  fi

  log_check_pass "$title"
}

# Phase 8.5 Workstream D — emergency-access ports.
#
# The port list is READ FROM docker-compose.yml rather than hardcoded.
# A hardcoded list drifts the moment an app is added: the previous
# version checked only 5171 5172 5181 5182 5191 5192 5199 while compose
# had grown to also publish 5174 5175 5193 5194 5197 5198, so a conflict
# on any of those slipped past pre-flight and surfaced much later as an
# opaque `docker compose up` "port is already allocated".
#
# Parsing is deliberately regex-based, not `docker compose config`:
# pre-flight runs as bootstrap phase 1, BEFORE Docker is installed in
# phase 2. python3 is guaranteed present (checked in main()).
#
# Each port can legitimately be held by `vibe-emergency-proxy` on a
# re-bootstrap (idempotent) or by an unrelated process (a real conflict).
_emergency_ports_from_compose() {
  local compose="${APPLIANCE_DIR:-/opt/vibe/appliance}/docker-compose.yml"
  [[ -f "$compose" ]] || return 0
  python3 - "$compose" <<'PYEOF' 2>/dev/null
import re, sys
# Only the emergency-proxy service block. Service keys sit at two-space
# indentation under `services:`; the block ends at the next such key.
text = open(sys.argv[1]).read()
m = re.search(r"^  emergency-proxy:\s*$", text, re.M)
if not m:
    sys.exit(0)
rest = text[m.end():]
nxt = re.search(r"^  [a-zA-Z0-9_.-]+:\s*$", rest, re.M)
block = rest[:nxt.start()] if nxt else rest
# Publish lines look like `- "5171:5171"` or `- "127.0.0.1:5199:5199"`.
# Caddy's `${HOST_BIND_HTTP:-0.0.0.0}:80:80` form deliberately does not
# match, and :80/:443 are checked separately anyway.
seen = []
for host_port in re.findall(r'^\s*-\s*"(?:\d{1,3}(?:\.\d{1,3}){3}:)?(\d+):\d+"', block, re.M):
    if host_port not in seen:
        seen.append(host_port)
print(" ".join(seen))
PYEOF
}

preflight_emergency_ports() {
  local errors=0
  local ports p
  ports="$(_emergency_ports_from_compose)"
  if [[ -z "$ports" ]]; then
    # Fall back to a copy of docker-compose.yml's publish list rather than
    # skipping the check entirely if that file can't be parsed. It is a copy,
    # so it drifts: it was missing 5176 (vibe-1099) and 5177 (vibe-1040), which
    # meant the one code path that runs when compose is unreadable silently
    # under-reported. tests/manifests/validate-manifests.test.js now asserts
    # this list matches the compose publishes exactly.
    log_check_warn "Emergency-access ports" \
      "Could not read the emergency-proxy port list from docker-compose.yml; falling back to the known set. If bootstrap later fails with 'port is already allocated', that's the cause."
    ports="5171 5172 5174 5175 5176 5177 5180 5183 5191 5192 5193 5194 5197 5198 5199"
  fi
  for p in $ports; do
    if ! preflight_port "$p" vibe-emergency-proxy; then
      ((errors++)) || true
    fi
  done
  return "$errors"
}

# ---- outbound HTTPS check ----------------------------------------------
# Verify we can reach key services that bootstrap will need:
#   - ghcr.io (container images)
#   - acme-v02.api.letsencrypt.org (cert issuance)
#
# We don't need a 2xx; a successful TLS handshake plus any HTTP response
# is sufficient. `curl -fsS` would FAIL on a 404 — we use a more lenient
# invocation that distinguishes connection failure (exit non-zero) from
# any-HTTP-response (exit 0).
preflight_https() {
  local host="$1"
  local title="Outbound HTTPS to ${host}"
  local url="${2:-https://${host}/}"

  # --max-time 10: novice users on bad networks shouldn't wait forever.
  # -o /dev/null: throw away the body.
  # -s: silent. -S: but show errors. We capture exit code separately.
  # We don't use -f; a 404 from ghcr.io's root is a SUCCESS for our purposes.
  local http_code
  if ! http_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "$url" 2>/dev/null)"; then
    http_code="000"
  fi

  if [[ "$http_code" == "000" ]]; then
    log_check_fail "$title" \
      "${host} is unreachable from this server." \
      "cause:Cloud-provider firewall blocks egress on 443 (DigitalOcean droplet firewall, AWS SG, etc.)." \
      "cause:Corporate proxy not configured for this host." \
      "cause:DNS resolver broken (also fails the DNS check above)." \
      "cause:TLS interception MITM by an enterprise security appliance." \
      "diagnose:curl -v https://${host}/ 2>&1 | head -20" \
      "diagnose:dig ${host} +short" \
      "diagnose:traceroute -T -p 443 ${host}" \
      "fix:DigitalOcean — open egress on 443 in the droplet's firewall (Networking > Firewalls)." \
      "fix:Corporate — set HTTPS_PROXY in /etc/environment, then re-login." \
      "fix:Hetzner Cloud — by default egress is open; check VPC ACLs if you've customised them."
    return 1
  fi

  log_check_pass "$title"
}

# Phase 8.5 Workstream D — DigitalOcean cloud-firewall detection.
# When this droplet runs behind DO's metadata-aware cloud firewall, the
# emergency-access ports (5171-5198) are blocked at the cloud edge —
# UFW rules on the host alone don't help because traffic never reaches
# the host. Detect the metadata service and surface an actionable NOTE.
#
# WARN-not-FAIL: a DO droplet without an attached firewall has no rule
# to set, so this check is informational. Operators get a copy-paste
# instruction for adding the right exception when applicable.
preflight_do_firewall() {
  local title="DigitalOcean cloud-firewall detection"

  # The DO metadata service is reachable from inside the droplet only.
  # Short --max-time so this never blocks bootstrap on non-DO hosts.
  if ! curl -fsS --max-time 2 \
        http://169.254.169.254/metadata/v1/id >/dev/null 2>&1; then
    # Not on a DO droplet — silently skip. No PASS line either; this
    # check is only informational when DO is actually detected.
    return 0
  fi

  log_check_warn "$title" \
    "This droplet is behind DigitalOcean. If you've attached a cloud firewall, the emergency-access ports (5171-5198/TCP) are blocked at the DO edge — UFW alone won't help." \
    "cause:DO cloud firewalls deny all inbound by default unless an explicit allow rule exists." \
    "fix:If you want emergency access via Tailscale on this droplet, add a DO firewall rule:" \
    "fix:  Source: Tag, value 'tailscale-access' (or specific Tailscale node IPs)" \
    "fix:  Ports:  TCP 5171-5198" \
    "fix:Without this rule, emergency access is unavailable on this droplet."
  return 0
}

# Soft variant: log WARN, not FAIL. Used for opt-in egress checks
# (Claude Code) where the appliance core works fine without the target.
# Returns 0 always so the aggregator doesn't count it.
preflight_https_soft() {
  local host="$1"
  local url="${2:-https://${host}/}"
  local title="Outbound HTTPS to ${host} (optional)"

  local http_code
  if ! http_code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 "$url" 2>/dev/null)"; then
    http_code="000"
  fi

  if [[ "$http_code" == "000" ]]; then
    log_check_warn "$title" \
      "${host} is unreachable. The feature using this endpoint will not work, but the appliance core can still be installed." \
      "diagnose:curl -v https://${host}/ 2>&1 | head -20" \
      "fix:Open outbound 443 to ${host} or set HTTPS_PROXY in /etc/environment."
    return 0
  fi

  log_check_pass "$title"
  return 0
}

# The catalog's on/off state for every Sentinel module, taken from the installer's
# own record: `modules.selected` in its config.json. A setup finished in a
# terminal, or a module switched with modules/module.sh, never passes through
# this appliance, and the console then offered no working Enable or Disable.
# With no config file given, Sentinel is gone and every module is off.
#
# A module this catalog did not already know as running is asked for its health
# first: selected is not the same as running. One that is being switched right
# now is left to the action that is doing it. Converges; a second run changes
# nothing. An unreadable config changes nothing.
_pf_sentinel_modules_sync() { # <manifest dir> [config.json]
  python3 - "$VIBE_STATE_FILE" "$1" "${2:-}" "${SENTINEL_INSTALLER_DIR:-/opt/vibe-sentinel-installer}" <<'PYEOF'
import fcntl, json, os, subprocess, sys, time
path, mdir, config, installer = sys.argv[1:5]

selected = set()
if config:
    try:
        selected = set(json.load(open(config))["modules"]["selected"])
    except (OSError, ValueError, KeyError, TypeError):
        sys.exit(0)

mods = {}
for f in sorted(os.listdir(mdir)):
    if not f.endswith(".json"):
        continue
    try:
        m = json.load(open(os.path.join(mdir, f), encoding="utf-8"))
    except (OSError, ValueError):
        continue
    if isinstance(m, dict) and m.get("runtime") == "sentinel":
        mods[f[:-5]] = m

BUSY = ("enabling", "stopping")
mid = lambda slug: slug[len("sentinel-"):] if slug.startswith("sentinel-") else slug
known = lambda a: a.get("enabled") is True and a.get("status") == "running"

def script(slug):
    h = mods[slug].get("health")
    name = h.get("script") if isinstance(h, dict) else None
    for base in (os.path.join(os.path.dirname(config), "modules"), os.path.join(installer, "modules")):
        p = os.path.join(base, mid(slug), name or "")
        if name and os.path.isfile(p):
            return p
    return None

# Health first, all at once and outside the lock: other writers must not wait.
with open(path) as f:
    apps = json.load(f).get("apps") or {}
checks, healthy = {}, {}
for slug in mods:
    a = apps.get(slug) or {}
    if mid(slug) in selected and not known(a) and a.get("status") not in BUSY:
        p = script(slug)
        healthy[slug] = p is None
        if p:
            checks[slug] = subprocess.Popen(["bash", p], stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
deadline = time.monotonic() + 60
for slug, c in checks.items():
    try:
        healthy[slug] = c.wait(max(0.1, deadline - time.monotonic())) == 0
    except subprocess.TimeoutExpired:
        c.kill()

with open(path + ".lock", "w") as lk:
    fcntl.flock(lk.fileno(), fcntl.LOCK_EX)
    with open(path) as f:
        s = json.load(f)
    apps, changed = s.setdefault("apps", {}), False
    for slug in mods:
        a = apps.get(slug) or {}
        if config and a.get("status") in BUSY:
            continue
        if mid(slug) in selected:
            if known(a) or slug not in healthy:
                continue
            new = dict(enabled=True, status="running", error="") if healthy[slug] else dict(
                enabled=True, status="failed",
                error="This module is switched on, but its health check does not pass. See why: sudo bash "
                      + installer + "/modules/module.sh health " + mid(slug) + " - then press Try again.")
        elif a.get("enabled") is True:
            new = dict(enabled=False, status="stopped" if config else "not-installed", error="")
        else:
            continue
        if any(a.get(k) != v for k, v in new.items()):
            apps[slug] = dict(a, **new)
            changed = True
    if changed:
        with open(path + ".tmp", "w") as f:
            json.dump(s, f, indent=2, sort_keys=True)
            f.write("\n")
        os.replace(path + ".tmp", path)
PYEOF
}

# ---- Sentinel host-prereq attestation ----------------------------------
# Not a gate: records host truth for probes that cannot run inside the
# console container. The dpkg database and systemd's timesync state
# belong to the host OS — the console's Debian-bookworm namespace answers
# for the wrong system — so lib/sentinel-module.sh's pre-flight (spawned
# in-container by the Enable button) reads these state.host_services
# entries instead of probing.
#
# Which prereqs to attest comes from the Sentinel manifests themselves
# (hostPrereqs, per console/manifest.schema.json) — no hardcoded package
# list. sysctl:* needs no attestation (/proc/sys is not namespaced, so
# the container reads the host's real value) and kernel:* reads the
# shared kernel; only pkg:* and timesync are host-only.
#
# Runs on the host as root: bootstrap phase 1, and doctor.sh refreshes it
# so an operator who just installed a package is not stuck with a stale
# verdict until the next full bootstrap. Each entry carries state.sh's
# `at` timestamp, which the in-container reader prints with its verdict.
# Always returns 0.
preflight_sentinel_host_prereqs() {
  # In the console container /etc/vibe-sentinel does not exist: "absent" there
  # would be a guess.
  ! state_in_container || return 0
  local mdir="${APPLIANCE_DIR:-/opt/vibe/appliance}/console/manifests"
  [[ -d "$mdir" ]] || return 0
  # Whether Sentinel is installed on this host, for the console's catalog
  # (it cannot see /etc/vibe-sentinel). The merged compose file is written
  # only after the installer's preflight passes; config.json is not proof,
  # since the installer saves it before checking anything.
  #
  # A setup from the console that failed part-way also leaves that file. The
  # host-action runner records it as "incomplete", which stands until the
  # installer's own finished mark appears, so Set up can be pressed again.
  # An install from before that mark existed was never recorded incomplete.
  local setc="${VIBE_SENTINEL_ETC:-/etc/vibe-sentinel}" sdom
  # The firm's domain goes along, so the cards show Sentinel's real addresses.
  sdom="$(python3 -c 'import json,sys; print((json.load(open(sys.argv[1])).get("firm") or {}).get("domain") or "")' \
    "$setc/config.json" 2>/dev/null || true)"
  if [[ -s "$setc/compose.yml" && ! -e "$setc/.install-complete" \
        && "$(state_get_host_service sentinel status)" == "incomplete" ]]; then
    state_set_host_service sentinel incomplete "$sdom"
  elif [[ -s "$setc/compose.yml" ]]; then
    state_set_host_service sentinel installed "$sdom"
    _pf_sentinel_modules_sync "$mdir" "$setc/config.json" || true
    # Sentinel's single sign-on status, for the console's panel (it cannot
    # read /etc/vibe-sentinel): one fact per Sentinel unit that declares sso.
    bash "${APPLIANCE_DIR:-/opt/vibe/appliance}/lib/identity.sh" report-sentinel >/dev/null 2>&1 </dev/null || true
  else
    state_set_host_service sentinel absent
    _pf_sentinel_modules_sync "$mdir" || true
  fi
  local reqs
  reqs="$(python3 - "$mdir" <<'PYEOF' 2>/dev/null
import json, os, sys
mdir = sys.argv[1]
seen = []
for f in sorted(os.listdir(mdir)):
    if not f.endswith(".json"):
        continue
    try:
        with open(os.path.join(mdir, f), encoding="utf-8") as fh:
            data = json.load(fh)
    except Exception:
        continue
    if data.get("runtime") != "sentinel":
        continue
    for r in data.get("hostPrereqs") or []:
        if isinstance(r, str) and r not in seen:
            seen.append(r)
print("\n".join(seen))
PYEOF
)"
  [[ -n "$reqs" ]] || return 0
  local r key
  while IFS= read -r r; do
    [[ -n "$r" ]] || continue
    case "$r" in
      pkg:*)
        key="${r#pkg:}"
        if command -v "$key" >/dev/null 2>&1 || dpkg -s "$key" >/dev/null 2>&1; then
          state_set_host_service "pkg:${key}" installed
        else
          state_set_host_service "pkg:${key}" missing
        fi
        ;;
      timesync)
        if timedatectl show -p NTPSynchronized --value 2>/dev/null | grep -q yes \
           || systemctl is-active --quiet systemd-timesyncd 2>/dev/null \
           || systemctl is-active --quiet chrony 2>/dev/null; then
          state_set_host_service timesync active
        else
          state_set_host_service timesync inactive
        fi
        ;;
    esac
  done <<< "$reqs"
  return 0
}

# ---- host OS update attestation ----------------------------------------
# Not a gate: records the host's pending-update picture into
# state.host_services["system-updates"] so the console's Host services
# panel (and doctor, in-container) can show "N updates (M security),
# reboot required" without being able to run apt from a container.
# Same producer pattern as preflight_sentinel_host_prereqs: written on
# the host as root by bootstrap phase 1 and refreshed by doctor's host
# path, each entry carrying state.sh's `at` timestamp.
#
# Counting: /usr/lib/update-notifier/apt-check (update-notifier-common,
# present on stock Ubuntu Server) prints "total;security" to stderr and
# is the accurate, fast source. Fallback: `apt-get -s upgrade` counted
# by hand — a simulation, no lock held, no changes made. If neither
# yields a number the entry says so rather than fabricating a zero
# (same unknown-is-not-zero principle as the sentinel sysctl probe).
# Always returns 0.
preflight_host_updates() {
  command -v apt-get >/dev/null 2>&1 || return 0

  local total="" security=""
  if [[ -x /usr/lib/update-notifier/apt-check ]]; then
    local out
    out="$(/usr/lib/update-notifier/apt-check 2>&1 >/dev/null || true)"
    if [[ "$out" =~ ^([0-9]+)\;([0-9]+)$ ]]; then
      total="${BASH_REMATCH[1]}"; security="${BASH_REMATCH[2]}"
    fi
  fi
  if [[ -z "$total" ]]; then
    local sim
    sim="$(apt-get -s upgrade 2>/dev/null | grep '^Inst ' || true)"
    if [[ -n "$sim" ]]; then
      total="$(printf '%s\n' "$sim" | wc -l | tr -d ' ')"
      security="$(printf '%s\n' "$sim" | grep -c -- '-security' || true)"
    elif apt-get -s upgrade >/dev/null 2>&1; then
      total=0; security=0
    fi
  fi

  local unattended="off"
  if apt-config dump APT::Periodic::Unattended-Upgrade 2>/dev/null | grep -q '"1"'; then
    unattended="on"
  fi

  local status detail
  if [[ -z "$total" ]]; then
    status="unknown"
    detail="could not count pending updates (apt lists unreadable?); automatic security updates: ${unattended}"
  elif [[ -f /run/reboot-required ]]; then
    status="reboot-required"
    detail="${total} update(s) pending (${security:-0} security); a kernel or core library update needs a reboot to take effect; automatic security updates: ${unattended}"
  elif (( ${security:-0} > 0 )); then
    status="security-updates-available"
    detail="${total} update(s) pending, ${security} security; automatic security updates: ${unattended}"
  elif (( total > 0 )); then
    status="updates-available"
    detail="${total} non-security update(s) pending; automatic security updates: ${unattended}"
  else
    status="up-to-date"
    detail="no pending package updates; automatic security updates: ${unattended}"
  fi
  state_set_host_service system-updates "$status" "$detail"
  return 0
}

# ---- CPU architecture ---------------------------------------------------
# Most Vibe app images are published for amd64 only. Without this check an
# ARM host installs the core cleanly and then fails on the first app enable
# with "no matching manifest for linux/arm64". A box that is already
# installed only gets a warning, so re-running bootstrap still converges.
preflight_arch() {
  local title="CPU architecture is x86_64" arch
  arch="$(uname -m)"
  case "$arch" in
    x86_64|amd64)
      log_check_pass "$title"
      return 0
      ;;
  esac
  if [[ -f "${VIBE_DIR:-/opt/vibe}/env/shared.env" ]]; then
    log_check_warn "$title" \
      "Detected ${arch}. Most Vibe apps are published for x86_64 only and will not start here. Apps that already run keep working."
    return 0
  fi
  log_check_fail "$title" \
    "Detected ${arch}. Most Vibe apps are published for x86_64 (Intel/AMD) only and cannot run on this host." \
    "cause:An ARM server (AWS Graviton, Ampere, Raspberry Pi)." \
    "cause:A virtual machine on an Apple Silicon Mac." \
    "diagnose:uname -m" \
    "fix:Install on an Intel/AMD host. The fastest path is a fresh DigitalOcean droplet (s-1vcpu-2gb, Ubuntu 24.04 LTS x64)."
  return 1
}

# ---- aggregator --------------------------------------------------------
# Run every check. Return 0 if all PASSED (including WARN), non-zero with
# the count of FAILED checks otherwise. Bootstrap exits on a non-zero
# return; the user fixes the listed problems and re-runs.
preflight_run_all() {
  local errors=0

  if ! preflight_root;     then ((errors++)) || true; fi
  if ! preflight_os;       then ((errors++)) || true; fi
  if ! preflight_arch;     then ((errors++)) || true; fi
  if ! preflight_ram;      then ((errors++)) || true; fi
  if ! preflight_disk;     then ((errors++)) || true; fi
  if ! preflight_hostname; then ((errors++)) || true; fi
  if ! preflight_dns;      then ((errors++)) || true; fi
  if ! preflight_port 80;  then ((errors++)) || true; fi
  if ! preflight_port 443; then ((errors++)) || true; fi
  # Vibe Standby's peer channel (direct mode), published by the `standby`
  # core service. A conflict here would fail `compose up` for the whole stack.
  if ! preflight_port 4480 vibe-standby; then ((errors++)) || true; fi
  # Phase 8.5 Workstream D — emergency-access ports. Loops 7 ports,
  # each with vibe-emergency-proxy as the expected idempotent owner.
  preflight_emergency_ports
  local _eperr=$?
  if (( _eperr > 0 )); then ((errors+=_eperr)) || true; fi
  if ! preflight_https ghcr.io;                                    then ((errors++)) || true; fi
  if ! preflight_https acme-v02.api.letsencrypt.org \
        https://acme-v02.api.letsencrypt.org/directory;            then ((errors++)) || true; fi

  # Phase 8.5 Workstream D — DO cloud-firewall detection. Soft check;
  # only emits a WARN when a DO metadata service is reachable AND
  # operator chose to keep emergency-proxy enabled (it's always on).
  preflight_do_firewall

  # Phase 8.5 Workstream B — Claude Code egress checks. Gated on
  # --with-claude-code, soft (WARN-not-FAIL) so a blocked Anthropic
  # endpoint doesn't abort the appliance install.
  if [[ "${CONFIG_CLAUDE_CODE:-false}" == "true" ]]; then
    preflight_https_soft api.anthropic.com  https://api.anthropic.com/
    preflight_https_soft deb.nodesource.com https://deb.nodesource.com/
  fi

  # Phase D federation — attest the Sentinel host prereqs (pkg:*/timesync)
  # into state.host_services while we're on the host, where dpkg and
  # systemd answer truthfully. Not a gate; never adds to $errors.
  preflight_sentinel_host_prereqs

  # Host OS update picture (pending/security counts, reboot-required)
  # for the console's Host services panel. Not a gate either.
  preflight_host_updates

  return "$errors"
}
