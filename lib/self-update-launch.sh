#!/usr/bin/env bash
# lib/self-update-launch.sh — `vibe self-update`: start lib/self-update.sh
# detached on the host and follow its progress in the terminal.
#
# Detached as its own transient systemd unit, the same launch the console's
# Update button uses (selfUpdateLaunchCommand in console/server.js): the
# update recreates the console and can outlive a dropped SSH session, so it
# must not be a child of this shell. Ctrl-C stops the FOLLOWING only.
#
# Usage:
#   vibe self-update              start the update and follow it
#   vibe self-update --no-follow  start it and return
#   vibe self-update --status     show the last (or current) run
#
# Idempotency: self-update.sh holds its own lock, so a second start while
#   one runs is refused by it; this script also notices a run in progress
#   and follows that one instead of starting another.
# Test hooks: VIBE_SELF_UPDATE_ALLOW_USER=1 (skip the root check),
#   VIBE_SELF_UPDATE_NO_SYSTEMD=1 (use the setsid fallback).
# Reverse: the status file's rollback_cmd (printed on failure and by
#   --status).

set -uo pipefail

VIBE_DIR="${VIBE_DIR:-/opt/vibe}"
APPLIANCE_DIR="${APPLIANCE_DIR:-${VIBE_DIR}/appliance}"
LOG_DIR="${VIBE_LOG_DIR:-${VIBE_DIR}/logs}"
STATUS_FILE="${LOG_DIR}/self-update.status.json"
LOG_FILE="${LOG_DIR}/self-update.log"
SCRIPT="${APPLIANCE_DIR}/lib/self-update.sh"
POLL_S="${VIBE_SELF_UPDATE_POLL_S:-2}"
START_WAIT_S="${VIBE_SELF_UPDATE_START_WAIT_S:-90}"

# _field <key> → one value from the status file ("" when absent/unreadable).
_field() {
  python3 - "$STATUS_FILE" "$1" <<'PYEOF' 2>/dev/null || true
import json, sys
try:
    v = json.load(open(sys.argv[1])).get(sys.argv[2])
except Exception:
    v = None
print("" if v is None else v)
PYEOF
}

# _running_recent → 0 when the status says running and was written in the
# last 30 minutes (self-update's own staleness cap).
_running_recent() {
  [[ -f "$STATUS_FILE" ]] || return 1
  [[ "$(_field state)" == "running" ]] || return 1
  local age=$(( $(date +%s) - $(stat -c %Y "$STATUS_FILE" 2>/dev/null || echo 0) ))
  (( age < 1800 ))
}

_print_status() {
  if [[ ! -f "$STATUS_FILE" ]]; then
    echo "No appliance update has run on this box yet."
    return 0
  fi
  echo "Last appliance update: $(_field state) ($(_field phase))"
  echo "  $(_field message)"
  local err; err="$(_field error)"
  [[ -n "$err" ]] && echo "  Problem: $err"
  local rb; rb="$(_field rollback_cmd)"
  [[ -n "$rb" ]] && echo "  To go back: $rb"
  echo "  Full log: $LOG_FILE"
}

_launch() {
  [[ -f "$SCRIPT" ]] || { echo "ERROR: $SCRIPT is missing. Fix: sudo vibe bootstrap" >&2; return 1; }
  mkdir -p "$LOG_DIR"
  if [[ "${VIBE_SELF_UPDATE_NO_SYSTEMD:-}" != 1 ]] && command -v systemd-run >/dev/null 2>&1; then
    systemd-run --quiet --collect --unit="vibe-self-update-$(date +%s)" \
      --setenv="VIBE_DIR=${VIBE_DIR}" --setenv="APPLIANCE_DIR=${APPLIANCE_DIR}" \
      --setenv=HOME=/root --property=StandardInput=null \
      --property="StandardOutput=append:${LOG_FILE}" \
      --property="StandardError=append:${LOG_FILE}" \
      /bin/bash "$SCRIPT"
  else
    setsid nohup env "VIBE_DIR=${VIBE_DIR}" "APPLIANCE_DIR=${APPLIANCE_DIR}" \
      bash "$SCRIPT" </dev/null >>"$LOG_FILE" 2>&1 &
  fi
}

# _follow <previous run_id> — print each new phase until the run ends.
_follow() {
  local prev_run="$1" waited=0 last="" run state phase msg
  trap 'echo; echo "Stopped watching. The update keeps running in the background."; echo "Check it with: sudo vibe self-update --status"; exit 130' INT
  echo "Following the update (Ctrl-C stops watching, not the update)…"
  while :; do
    run="$(_field run_id)"
    if [[ -z "$run" || "$run" == "$prev_run" || "$run" == "launching" ]]; then
      if (( waited >= START_WAIT_S )); then
        echo "ERROR: the update did not start within ${START_WAIT_S}s." >&2
        echo "  Common causes: another update holds the lock; systemd refused the unit." >&2
        echo "  Diagnose: sudo journalctl -n 50 -u 'vibe-self-update-*'; sudo tail -40 $LOG_FILE" >&2
        echo "  Fix: wait a minute and run: sudo vibe self-update" >&2
        return 1
      fi
      sleep "$POLL_S"; waited=$(( waited + POLL_S )); continue
    fi
    state="$(_field state)"; phase="$(_field phase)"; msg="$(_field message)"
    if [[ "$phase|$msg" != "$last" ]]; then
      echo "  $(date +%H:%M:%S)  ${msg:-$phase}"
      last="$phase|$msg"
    fi
    case "$state" in
      success) echo; echo "Done: ${msg}"; return 0 ;;
      failed)  echo; echo "The update did not finish."; _print_status; return 1 ;;
    esac
    sleep "$POLL_S"
  done
}

main() {
  local follow=1
  case "${1:-}" in
    --status) _print_status; return 0 ;;
    --no-follow) follow=0 ;;
    ""|--follow) ;;
    -h|--help) sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; return 0 ;;
    *) echo "usage: vibe self-update [--no-follow | --status]" >&2; return 2 ;;
  esac
  [[ $EUID -eq 0 || "${VIBE_SELF_UPDATE_ALLOW_USER:-}" == 1 ]] || { echo "vibe self-update must run as root: sudo vibe self-update" >&2; return 1; }

  if _running_recent; then
    echo "An appliance update is already running; following it."
    (( follow )) || return 0
    _follow ""
    return $?
  fi

  local prev; prev="$(_field run_id)"
  if ! _launch; then
    echo "ERROR: could not start the update." >&2
    echo "  Diagnose: sudo journalctl -n 50 -u 'vibe-self-update-*'" >&2
    echo "  Fix: check that systemd is running (systemctl is-system-running), then retry." >&2
    return 1
  fi
  echo "Appliance update started. It runs on its own; a dropped SSH session does not stop it."
  (( follow )) || { echo "Check it with: sudo vibe self-update --status"; return 0; }
  _follow "$prev"
}

main "$@"
