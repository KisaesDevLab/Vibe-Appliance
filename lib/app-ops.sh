#!/usr/bin/env bash
# lib/app-ops.sh — `vibe restart <service|app>` and `vibe health <app>`.
#
#   restart <core-service>  e.g. caddy, console, postgres: a running one is
#       restarted; a stopped or missing one is (re)created with
#       `docker compose up -d --no-deps`, which also picks up a changed
#       port binding. Then waits until it runs (and is healthy, if it has a
#       health check), or prints its last error and log lines.
#   restart <app>           restarts the app's RUNNING containers only (a
#       one-shot job such as a migration is not run again), then checks
#       its health endpoint. Refused on a standby, while Vibe Standby holds
#       the apps at boot, when the app is not turned on, or while it is
#       being turned on, updated or turned off.
#   health <app>            asks the app's health endpoint once, through the
#       console container (the path enable and update use).
#
# Names come from docker-compose.yml (core) and console/manifests (apps);
# anything else is refused, so nothing typed reaches docker unchecked.
#
# Idempotency: restart converges on "running"; health is read-only.
# Reverse: none needed. A restart changes no data or settings.

set -uo pipefail

_self="$(readlink -f "${BASH_SOURCE[0]}")"
APPLIANCE_DIR="${APPLIANCE_DIR:-$(cd "$(dirname "$_self")/.." && pwd)}"
VIBE_DIR="${VIBE_DIR:-/opt/vibe}"
export APPLIANCE_DIR VIBE_DIR
VIBE_LOG_DIR="${VIBE_LOG_DIR:-${VIBE_DIR}/logs}"
VIBE_LOG_FILE="${VIBE_LOG_FILE:-${VIBE_LOG_DIR}/app-ops.log}"
VIBE_LOG_PHASE=app-ops
export VIBE_LOG_DIR VIBE_LOG_FILE VIBE_LOG_PHASE
# shellcheck source=/dev/null
. "${APPLIANCE_DIR}/lib/log.sh"
# shellcheck source=/dev/null
. "${APPLIANCE_DIR}/lib/compose-files.sh"
# shellcheck source=/dev/null
. "${APPLIANCE_DIR}/lib/health-probe.sh"
log_init 2>/dev/null || true

DATA="${APPLIANCE_DIR}/lib/menu_data.py"
STATE="${VIBE_STATE_FILE:-${VIBE_DIR}/state.json}"
HELD="${VIBE_STANDBY_DIR:-${VIBE_DIR}/standby}/boot-held.json"
WAIT_S="${VIBE_RESTART_WAIT_S:-90}"

fail() { # <what> <fix>
  echo "ERROR: $1" >&2
  [[ -n "${2:-}" ]] && echo "  fix: $2" >&2
  exit 1
}

_core_row() { python3 "$DATA" core 2>/dev/null | awk -F'\t' -v s="$1" '$1==s'; }
_app_row()  { python3 "$DATA" apps 2>/dev/null | awk -F'\t' -v s="$1" '$1==s'; }

_state_field() { # <python expr on s>
  python3 -c 'import json,sys
try: s=json.load(open(sys.argv[1]))
except Exception: s={}
print(eval(sys.argv[2]) or "")' "$STATE" "$1" 2>/dev/null
}

_manifest_value() { # <slug> <python expr on m>
  python3 -c 'import json,sys
m=json.load(open(sys.argv[1]))
print(eval(sys.argv[2]) or "")' "${APPLIANCE_DIR}/console/manifests/$1.json" "$2" 2>/dev/null
}

_container_state() { docker inspect --format '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' "$1" 2>/dev/null; }

# ---- core service ---------------------------------------------------------
restart_core() {
  local svc="$1" row cname state detail files
  row="$(_core_row "$svc")"
  cname="$(cut -f2 <<<"$row")"; state="$(cut -f3 <<<"$row")"; detail="$(cut -f6 <<<"$row")"
  # Same file list every other compose call uses (base + override), plus
  # the tunnel add-on for its connector.
  compose_files ""
  files=("${COMPOSE_FILES[@]}")
  if grep -qE "^  ${svc}:\s*$" "${APPLIANCE_DIR}/infra/cloudflared.yml" 2>/dev/null; then
    files+=(-f "${APPLIANCE_DIR}/infra/cloudflared.yml")
  fi
  [[ "$state" == unknown ]] && fail "Docker is not answering, so ${svc} cannot be restarted." "sudo systemctl restart docker, then try again"
  # On a standby, or while Vibe Standby holds the apps at boot, Redis and
  # the tunnel connector are stopped on purpose. A second live tunnel
  # connector would send the firm's traffic to a box whose apps are off.
  [[ "$state" == standby-stopped ]] && fail "${svc} is ${detail}." \
    "nothing to do here; it starts when this box is promoted (web console: Standby)"

  if [[ "$state" == running ]]; then
    echo "Restarting ${svc} (${cname})…"
    docker restart "$cname" >/dev/null 2>&1 \
      || fail "docker could not restart ${cname}." "sudo docker logs --tail 50 ${cname}"
  else
    echo "${svc} is ${state}; starting it again (docker compose up -d ${svc})…"
    ( cd "$APPLIANCE_DIR" && docker compose "${files[@]}" up -d --no-deps "$svc" ) 2>&1 | tail -n 5
  fi

  local deadline=$(( SECONDS + WAIT_S )) st
  while (( SECONDS < deadline )); do
    st="$(_container_state "$cname")"
    case "$st" in
      "running "|"running healthy") echo "OK: ${svc} is running${st#running }."; return 0 ;;
      running\ unhealthy) break ;;
      exited*|dead*) break ;;
    esac
    sleep 2
  done
  st="$(_container_state "$cname")"
  echo >&2
  echo "PROBLEM: ${svc} is not running properly (state: ${st:-missing})." >&2
  local err; err="$(docker inspect --format '{{.State.Error}}' "$cname" 2>/dev/null)"
  [[ -n "$err" ]] && echo "  Docker said: ${err}" >&2
  if [[ "$err" == *"address already in use"* ]]; then
    echo "  Something else holds that port. Diagnose: sudo ss -ltnp | grep -E ':(80|443) '" >&2
    echo "  If it is tailscaled on :443, re-run setup: it moves Tailscale serve to 8443 in LAN/domain mode." >&2
  fi
  echo "  Last log lines:" >&2
  docker logs --tail 15 "$cname" 2>&1 | sed 's/^/    /' >&2
  echo "  Next: sudo vibe doctor   (or re-run setup: sudo vibe bootstrap)" >&2
  return 1
}

# ---- app ------------------------------------------------------------------
_app_gates() {
  local slug="$1" row enabled status
  row="$(_app_row "$slug")"
  [[ "$(_state_field 's.get("config",{}).get("standby_mode") is True and "yes"')" == yes ]] \
    && fail "this box is a standby (Vibe Standby), so its apps stay stopped." "restart the app on the primary"
  [[ -f "$HELD" ]] \
    && fail "Vibe Standby is holding the apps at boot (the other box may be live)." "decide in the web console: Standby"
  enabled="$(cut -f3 <<<"$row")"; status="$(cut -f4 <<<"$row")"
  [[ "$enabled" == yes ]] || fail "${slug} is not turned on, so there is nothing to restart." "turn it on: sudo vibe enable ${slug}"
  case "$status" in
    enabling|updating|stopping)   # what enable-app.sh, update.sh, disable-app.sh write
      fail "${slug} is busy (${status}). Restarting now would interrupt it." "wait for it to finish, then retry" ;;
  esac
}

_app_health_url() {
  local slug="$1" upstream health
  upstream="$(_manifest_value "$slug" '(m["routing"]["matchers"][0]["upstream"] if m["routing"].get("matchers") else m["routing"]["default_upstream"])')"
  health="$(_manifest_value "$slug" 'm.get("health","/health")')"
  [[ -n "$upstream" ]] && printf 'http://%s%s' "$upstream" "${health:-/health}"
}

# Prints a plain answer; returns 0 healthy, 1 not healthy, 2 cannot check.
health_once() {
  local slug="$1" url code
  url="$(_app_health_url "$slug")"
  [[ -n "$url" ]] || { echo "cannot check: the manifest names no upstream for ${slug}"; return 2; }
  if [[ "$(docker inspect --format '{{.State.Running}}' vibe-console 2>/dev/null)" != true ]]; then
    echo "cannot check: the console container is not running (it does the asking). See Core services."
    return 2
  fi
  code="$(probe_http_code "$url")"
  case "$code" in
    200) echo "healthy (HTTP 200 from ${url})"; return 0 ;;
    000|"") echo "not answering (${url}). It may still be starting, or it has stopped."; return 1 ;;
    *) echo "not healthy (HTTP ${code} from ${url})"; return 1 ;;
  esac
}

restart_app() {
  local slug="$1" svc cname names=() row
  _app_gates "$slug"
  row="$(_app_row "$slug")"
  for svc in $(cut -f7 <<<"$row"); do
    while read -r cname; do [[ -n "$cname" ]] && names+=("$cname"); done < <(
      docker ps --filter "label=com.docker.compose.project=vibe" \
        --filter "label=com.docker.compose.service=${svc}" --format '{{.Names}}' 2>/dev/null)
  done
  (( ${#names[@]} )) || fail "none of ${slug}'s containers is running, so a restart would do nothing." \
    "turn it off and on again: sudo vibe disable ${slug} && sudo vibe enable ${slug}"
  echo "Restarting ${slug}: ${names[*]}"
  log_info "restart requested" slug="$slug" containers="${names[*]}"
  docker restart "${names[@]}" >/dev/null 2>&1 || fail "docker could not restart ${names[*]}." "sudo docker logs --tail 50 ${names[0]}"

  local deadline=$(( SECONDS + WAIT_S )) msg rc=1
  echo "Waiting up to ${WAIT_S}s for it to answer its health check…"
  while (( SECONDS < deadline )); do
    msg="$(health_once "$slug")"; rc=$?
    (( rc == 0 || rc == 2 )) && break
    sleep 3
  done
  case "$rc" in
    0) echo "OK: ${slug} is ${msg}"; return 0 ;;
    2) echo "Restarted, but its health ${msg}"; return 0 ;;
    *) echo "PROBLEM: ${slug} is ${msg}" >&2
       echo "  Look at its log lines: sudo docker logs --tail 50 ${names[0]}" >&2
       echo "  Next: sudo vibe doctor" >&2
       return 1 ;;
  esac
}

# ---- dispatch ---------------------------------------------------------------
cmd="${1:-}"; name="${2:-}"
case "$cmd" in
  restart)
    [[ -n "$name" ]] || fail "usage: vibe restart <service|app>" "list them: sudo vibe services ; sudo vibe apps"
    [[ $EUID -eq 0 || "${VIBE_APP_OPS_ALLOW_USER:-}" == 1 ]] || fail "vibe restart must run as root" "sudo vibe restart ${name}"
    if [[ -n "$(_core_row "$name")" ]]; then restart_core "$name"
    elif [[ -n "$(_app_row "$name")" ]]; then restart_app "$name"
    else
      fail "no core service or app is called '${name}'." \
        "core services: $(python3 "$DATA" core 2>/dev/null | cut -f1 | paste -sd' ' -); apps: sudo vibe apps"
    fi ;;
  health)
    [[ -n "$name" && -n "$(_app_row "$name")" ]] || fail "usage: vibe health <app>" "app names: sudo vibe apps"
    health_once "$name" ;;
  *)
    echo "usage: app-ops.sh restart <service|app> | health <app>" >&2; exit 2 ;;
esac
