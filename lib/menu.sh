#!/usr/bin/env bash
# lib/menu.sh — `vibe menu`: a full-screen text menu for managing the
# appliance from an SSH session, with arrow keys and Enter, no commands
# to type. Drawn with whiptail (Ubuntu's own dialog tool).
#
# Every item runs a script the appliance already has (vibe enable,
# disable, update, doctor, self-update, identity, ufw-rules.sh); the menu
# adds no new way to change the system. Same split as the web console
# (CLAUDE.md rule 4): routine actions run from here after a confirm;
# surgical ones (editing env files, rotating secrets) are SHOWN as
# commands to copy, never run. The app list comes from the manifests
# (lib/menu_data.py), so a new app appears here with no menu change.
#
# Idempotency: read-only until an action is confirmed; each action is the
#   idempotent script it calls.
# Reverse: nothing to reverse for the menu itself. "Show this menu at
#   login" is the flag file ${VIBE_DIR}/menu-at-login (rm it to turn off).
#
# Test hooks: VIBE_WHIPTAIL (the dialog program), VIBE_BIN (the vibe CLI),
# VIBE_MENU_NO_PAUSE=1 (skip "Press Enter"), VIBE_MENU_NO_CLEAR=1,
# VIBE_MENU_NO_SUDO=1 (do not re-run itself under sudo).
#
# Menus pass --notags: whiptail has no number or letter shortcuts, so a
# visible "1 … 0" column invited key presses that do nothing. Items are
# plain text, chosen with the arrow keys and Enter.

set -uo pipefail

VIBE_DIR="${VIBE_DIR:-/opt/vibe}"
APPLIANCE_DIR="${APPLIANCE_DIR:-${VIBE_DIR}/appliance}"
export VIBE_DIR APPLIANCE_DIR
VIBE_BIN="${VIBE_BIN:-${APPLIANCE_DIR}/bin/vibe}"
WT="${VIBE_WHIPTAIL:-whiptail}"
DATA="${APPLIANCE_DIR}/lib/menu_data.py"
LOGIN_FLAG="${VIBE_DIR}/menu-at-login"
TITLE="Vibe Appliance"
TMP="$(mktemp -d 2>/dev/null || echo /tmp/vibe-menu.$$)"
mkdir -p "$TMP"
trap 'rm -rf "$TMP"' EXIT

# --- screen helpers --------------------------------------------------------

_size() {
  local l c
  l="$(tput lines 2>/dev/null || echo 24)"; c="$(tput cols 2>/dev/null || echo 80)"
  [[ "$l" =~ ^[0-9]+$ ]] || l=24; [[ "$c" =~ ^[0-9]+$ ]] || c=80
  H=$(( l - 4 )); W=$(( c - 6 ))
  (( H > 30 )) && H=30; (( W > 100 )) && W=100
  (( H < 18 )) && H=18; (( W < 60 )) && W=60
  LH=$(( H - 9 ))
}

# _menu <title> <text> tag item [tag item…] → chosen tag on stdout; rc 1 = back.
_menu() {
  local t="$1" x="$2"; shift 2; _size
  "$WT" --title "$t" --notags --ok-button "Select" --cancel-button "Back" \
    --menu "$x" "$H" "$W" "$LH" "$@" 3>&1 1>&2 2>&3
}
_yesno() { _size; "$WT" --title "$1" --yes-button "Yes" --no-button "No" --yesno "$2" 14 "$W"; }
_msg()   { _size; "$WT" --title "$1" --msgbox "$2" 16 "$W"; }
# _text <title> <file> — long text in the `less` viewer, not whiptail's
# textbox: there Enter does nothing until you Tab to <Ok>, which reads as
# a frozen screen. The prompt line says how to scroll and how to leave.
_text() {
  local pager="${VIBE_PAGER:-less}"
  if ! command -v "$pager" >/dev/null 2>&1; then
    _clear; echo "=== $1 ==="; echo; cat "$2"; _pause; return 0
  fi
  _clear
  { echo "=== $1 ==="; echo; cat "$2"; } >"$TMP/view.txt"
  "$pager" -R -P "Arrow keys or PgUp/PgDn scroll · press q to go back to the menu" "$TMP/view.txt"
}

_clear() { [[ "${VIBE_MENU_NO_CLEAR:-}" == 1 ]] || clear 2>/dev/null || true; }
_pause() {
  [[ "${VIBE_MENU_NO_PAUSE:-}" == 1 ]] && return 0
  echo; read -r -p "Press Enter to go back to the menu. " _ || true
}

# _run <title> <command…> — run in the plain terminal so long output and
# progress stay visible, then say plainly whether it worked.
_run() {
  local t="$1"; shift
  _clear
  echo "=== $t ==="; echo
  "$@"; local rc=$?
  echo
  if (( rc == 0 )); then echo "Finished: OK."
  else echo "Finished with a problem (exit code $rc). The lines above say what failed and how to fix it."
  fi
  _pause
  return $rc
}

_vibe() { /bin/bash "$VIBE_BIN" "$@"; }

# --- data ------------------------------------------------------------------

_apps() { python3 "$DATA" apps 2>/dev/null; }

# _app_field <slug> <n> — column n (1-based) of that app's row.
_app_field() { _apps | awk -F'\t' -v s="$1" -v n="$2" '$1==s {print $n; exit}'; }

_host_ip() {
  python3 - "${VIBE_DIR}/state.json" <<'PYEOF' 2>/dev/null || true
import json, sys
try:
    print((json.load(open(sys.argv[1])).get("config") or {}).get("host_ip") or "")
except Exception:
    print("")
PYEOF
}

_header() {
  local host build mode en run standby
  IFS=$'\t' read -r host build mode en run standby < <(python3 "$DATA" summary 2>/dev/null) || true
  local h="${host:-this server} · build ${build:-unknown} · ${mode:-unknown} mode"$'\n'
  h+="${run:-0} of ${en:-0} turned-on apps running"
  [[ "${standby:-no}" == yes ]] && h+=$'\n'"This box is a STANDBY: app changes are refused until it is promoted."
  printf '%s' "$h"
}

# --- Apps ------------------------------------------------------------------

_apps_menu() {
  local choice items slug name enabled status update sso services label
  while :; do
    items=(check "Check all apps for updates")
    while IFS=$'\t' read -r slug name enabled status update sso services; do
      [[ -n "$slug" ]] || continue
      label="$(printf '%-30s %s' "$name" "$status")"
      [[ "$update" == yes ]] && label+="  · update available"
      items+=("$slug" "$label")
    done < <(_apps)
    choice="$(_menu "Apps" "Pick an app to turn it on or off, update it or see its logs." "${items[@]}")" || return 0
    case "$choice" in
      check) _run "Checking every app for updates" _check_updates ;;
      *) _app_menu "$choice" ;;
    esac
  done
}

_check_updates() {
  echo "Asking the image registry about each turned-on app…"
  _vibe update --check >/dev/null 2>&1 || true
  echo
  python3 "$DATA" table
}

_app_menu() {
  local slug="$1" name enabled update choice items
  while :; do
    name="$(_app_field "$slug" 2)"; enabled="$(_app_field "$slug" 3)"; update="$(_app_field "$slug" 5)"
    [[ -n "$name" ]] || return 0
    if [[ "$enabled" == yes ]]; then
      items=(update "Update to the newest version$([[ "$update" == yes ]] && echo '  (available)')"
             rollback "Undo the last update"
             off "Turn off (its data is kept)"
             logs "Show its recent log lines"
             address "Where to open it")
    else
      items=(on "Turn on" address "Where to open it")
    fi
    choice="$(_menu "$name" "Status: $(_app_field "$slug" 4)" "${items[@]}")" || return 0
    case "$choice" in
      on)
        _yesno "Turn on $name" "Turn on $name?\n\nThe appliance downloads it if needed, creates its database and waits until it is healthy. This can take several minutes." \
          && _run "Turning on $name" _vibe enable "$slug" ;;
      off)
        _yesno "Turn off $name" "Turn off $name?\n\nIts data, settings and database are kept. Turn it on again any time." \
          && _run "Turning off $name" _vibe disable "$slug" ;;
      update)
        _yesno "Update $name" "Update $name to the newest version?\n\nIts database is backed up first. If the new version does not come up healthy, the appliance puts the old one back by itself." \
          && _run "Updating $name" _vibe update "$slug" ;;
      rollback)
        _yesno "Undo the last update" "Switch $name back to the version it ran before its last update?\n\nThe program goes back; the data stays as it is now." \
          && _run "Undoing the last update of $name" _vibe update "$slug" --rollback ;;
      logs) _app_logs "$slug" "$name" ;;
      address) _app_address "$slug" "$name" ;;
    esac
  done
}

_app_logs() {
  local slug="$1" name="$2" svc cname out="$TMP/logs.txt" any=0
  : >"$out"
  for svc in $(_app_field "$slug" 7); do
    while read -r cname; do
      [[ -n "$cname" ]] || continue
      any=1
      { echo "===== $cname (last 60 lines) ====="; docker logs --tail 60 "$cname" 2>&1; echo; } >>"$out"
    done < <(docker ps -a --filter "label=com.docker.compose.service=${svc}" --format '{{.Names}}' 2>/dev/null)
  done
  (( any )) || echo "No containers found for $name. It may never have been turned on." >"$out"
  _text "$name: recent log lines" "$out"
}

_app_address() {
  local slug="$1" name="$2" mode urls ip
  mode="$(python3 "$DATA" summary 2>/dev/null | cut -f3)"
  if [[ "$mode" == domain ]]; then
    urls="$(python3 "${APPLIANCE_DIR}/lib/vibe_hosts.py" list doctor --slug "$slug" 2>/dev/null | sed 's#^#https://#')"
  fi
  ip="$(_host_ip)"; [[ -n "$ip" ]] || ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
  if [[ -n "${urls:-}" ]]; then
    _msg "$name" "Open $name in a browser on any computer:\n\n${urls}\n\nThe landing page http://${ip}/ also links to every app."
  else
    _msg "$name" "Open the landing page in a browser on any computer on this network:\n\n  http://${ip:-<this server address>}/\n\nIt links to every turned-on app, $name included. From outside the network, use an SSH tunnel:\n  ssh -L 8080:localhost:80 <you>@${ip:-<server>}\nthen open http://localhost:8080/ on your computer."
  fi
}

# --- other sections --------------------------------------------------------

_self_update() {
  local build; build="$(python3 "$DATA" summary 2>/dev/null | cut -f2)"
  _yesno "Update the appliance" "This box runs build ${build:-unknown}.\n\nCheck GitHub for a newer appliance and install it? Apps keep running; the console restarts once. Takes about 10 to 15 minutes, and keeps going if your SSH session drops.\n\nApps are updated separately, from Apps." \
    && _run "Updating the appliance" _vibe self-update \
    && exec /bin/bash "${APPLIANCE_DIR}/lib/menu.sh"   # reopen on the new version
}

_passwords() {
  local f="${VIBE_DIR}/CREDENTIALS.txt"
  [[ -r "$f" ]] || { _msg "Passwords" "No credentials file yet at $f.\n\nIt is written at the end of setup. Fix: Advanced → Re-run the full setup."; return 0; }
  _yesno "Passwords" "Show every password on screen, including the console admin and each app's emergency login?\n\nMake sure no one can see your screen." \
    && _text "Passwords and sign-in details" "$f"
}

_sso_menu() {
  local choice
  if [[ "$(_app_field vibe-auth 3)" != yes ]]; then
    _msg "Single sign-on" "Vibe Auth is turned off, so apps use their own sign-in.\n\nTo use single sign-on, turn on Vibe Auth from Apps, then finish its setup in the web console."
    return 0
  fi
  while :; do
    choice="$(_menu "Single sign-on (Vibe Auth)" "Each app's emergency admin is the way in when single sign-on is down." \
      check "Check every app's emergency login" \
      register "Connect an app to Vibe Auth again" \
      names "Put the firm name on every sign-in button")" || return 0
    case "$choice" in
      check) _run "Checking emergency logins" _sso_check ;;
      register) _sso_register ;;
      names) _run "Updating sign-in buttons" _vibe identity sync-idp-name ;;
    esac
  done
}

_sso_check() {
  local slug name enabled status update sso services js
  while IFS=$'\t' read -r slug name enabled status update sso services; do
    [[ "$enabled" == yes && "$sso" == yes && "$slug" != vibe-auth ]] || continue
    js="$(_vibe identity breakglass-status "$slug" 2>/dev/null | tail -n 1)"
    printf '  %-30s %s\n' "$name" "$(python3 -c 'import json,sys
words={"verified":"OK, password tested","unverified":"exists, password not tested","not_ready":"NOT READY","not_provided":"uses its own sign-in instead"}
try: s=json.loads(sys.argv[1]).get("state") or "unknown"
except Exception: s="unknown"
print(words.get(s, s))' "$js")"
  done < <(_apps)
  echo
  echo "NOT READY means nobody could get into that app if single sign-on went down."
  echo "Fix it with: Single sign-on → Connect an app to Vibe Auth again."
}

_sso_register() {
  local items=() slug name enabled status update sso services choice
  while IFS=$'\t' read -r slug name enabled status update sso services; do
    [[ "$enabled" == yes && "$sso" == yes && "$slug" != vibe-auth ]] && items+=("$slug" "$name")
  done < <(_apps)
  (( ${#items[@]} )) || { _msg "Single sign-on" "No turned-on app supports single sign-on."; return 0; }
  choice="$(_menu "Connect to Vibe Auth" "Pick the app to connect again. It restarts once." "${items[@]}")" || return 0
  _run "Connecting $(_app_field "$choice" 2) to Vibe Auth" _vibe identity register "$choice"
}

_backups() {
  local out="$TMP/backups.txt" d
  {
    if [[ "$(_app_field vibe-backup 3)" == yes ]]; then
      echo "Vibe Backup is ON. Set it up, check it and restore files from its page in the web console."
    else
      echo "Vibe Backup is OFF. Turn it on from Apps to back up to Backblaze B2 and a local disk."
    fi
    echo
    echo "Database copies made automatically before each app update (newest first):"
    for d in "${VIBE_DIR}"/data/apps/*/pre-update-backups; do
      [[ -d "$d" ]] || continue
      echo "  $(basename "$(dirname "$d")"):"
      ls -1t "$d" 2>/dev/null | head -3 | sed 's/^/      /'
    done
  } >"$out"
  _text "Backups" "$out"
}

_logs_menu() {
  local items=() f choice
  for f in "${VIBE_DIR}"/logs/*.log; do
    [[ -f "$f" ]] || continue
    items+=("$(basename "$f" .log)" "$(date -r "$f" '+changed %b %d %H:%M' 2>/dev/null)")
  done
  (( ${#items[@]} )) || { _msg "Logs" "No logs yet in ${VIBE_DIR}/logs."; return 0; }
  while choice="$(_menu "Logs" "The last 200 lines of each appliance log." "${items[@]}")"; do
    tail -n 200 "${VIBE_DIR}/logs/${choice}.log" >"$TMP/log.txt" 2>&1
    _text "Log: $choice" "$TMP/log.txt"
  done
}

_network_menu() {
  local choice out="$TMP/net.txt"
  while :; do
    choice="$(_menu "Network and firewall" "" \
      show "Show addresses and firewall rules" \
      reapply "Re-apply the appliance's firewall rules")" || return 0
    case "$choice" in
      show)
        {
          echo "Mode: $(python3 "$DATA" summary 2>/dev/null | cut -f3)"
          echo "This server's address: $(_host_ip) (all: $(hostname -I 2>/dev/null))"
          echo
          echo "Firewall:"; ufw status verbose 2>&1 | sed 's/^/  /'
          if command -v tailscale >/dev/null 2>&1; then
            echo; echo "Tailscale:"; tailscale status 2>&1 | head -20 | sed 's/^/  /'
          fi
        } >"$out"
        _text "Network and firewall" "$out" ;;
      reapply)
        _yesno "Firewall" "Re-apply the appliance's firewall rules?\n\nSSH stays allowed. Keep a second SSH session open until you have checked you can still connect." \
          && _run "Re-applying firewall rules" /bin/bash "${APPLIANCE_DIR}/lib/ufw-rules.sh" ;;
    esac
  done
}

_advanced_menu() {
  local choice login
  while :; do
    if [[ -f "$LOGIN_FLAG" ]]; then login="ON"; else login="OFF"; fi
    choice="$(_menu "Advanced" "" \
      login "Open this menu when I log in over SSH: ${login}" \
      setup "Re-run the full setup (repairs most problems)" \
      commands "Commands for careful changes (shown, not run)" \
      shell "Leave the menu for the command line")" || return 0
    case "$choice" in
      login)
        if [[ -f "$LOGIN_FLAG" ]]; then rm -f "$LOGIN_FLAG"; _msg "Login" "The menu will no longer open at login. Type: vibe menu"
        else : >"$LOGIN_FLAG"; _msg "Login" "The menu now opens when an administrator logs in over SSH.\n\nChoose Exit to get the normal command line."
        fi ;;
      setup)
        _yesno "Re-run setup" "Re-run the full appliance setup?\n\nSafe to repeat: it checks everything and fixes what is missing. Apps restart briefly. Takes several minutes." \
          && _run "Re-running setup" _vibe bootstrap ;;
      commands) _commands ;;
      shell) exit 0 ;;
    esac
  done
}

_commands() {
  cat >"$TMP/cmds.txt" <<EOF
These change things that are hard to undo, so the menu never runs them.
Copy the one you need, after reading what it does.

Change an app's settings file (then turn the app off and on again):
  sudo nano ${VIBE_DIR}/env/<app>.env

Rotate secrets (passwords and keys; data keys are kept):
  sudo ${APPLIANCE_DIR}/bootstrap.sh --reset-env

Go back to the previous appliance version after an update:
  sudo vibe self-update --status      (shows the exact command)

Single sign-on mode for one app (local | both | oidc_only):
  sudo vibe identity mode <app> both

Remove the appliance but keep all data:
  sudo vibe uninstall

App names to use in these commands:
$(python3 "$DATA" apps 2>/dev/null | awk -F'\t' '{printf "  %-24s %s\n", $1, $2}')
EOF
  _text "Commands for careful changes" "$TMP/cmds.txt"
}

# --- main ------------------------------------------------------------------

main() {
  if ! command -v "$WT" >/dev/null 2>&1; then
    echo "ERROR: the menu needs whiptail, which is not installed." >&2
    echo "  Fix: sudo apt-get install -y whiptail   then run: vibe menu" >&2
    exit 1
  fi
  if [[ $EUID -ne 0 && "${VIBE_MENU_NO_SUDO:-}" != 1 ]]; then
    exec sudo VIBE_DIR="$VIBE_DIR" APPLIANCE_DIR="$APPLIANCE_DIR" /bin/bash "${BASH_SOURCE[0]}" "$@"
  fi
  local choice
  while :; do
    choice="$(_menu "$TITLE" "$(_header)" \
      apps "Apps: turn on or off, update, logs" \
      health "Health check" \
      selfupdate "Update the appliance" \
      passwords "Passwords and sign-in details" \
      sso "Single sign-on (Vibe Auth)" \
      backups "Backups" \
      logs "Logs" \
      network "Network and firewall" \
      advanced "Advanced" \
      exit "Exit to the command line")" || break
    case "$choice" in
      apps) _apps_menu ;;
      health) _run "Health check" _vibe doctor ;;
      selfupdate) _self_update ;;
      passwords) _passwords ;;
      sso) _sso_menu ;;
      backups) _backups ;;
      logs) _logs_menu ;;
      network) _network_menu ;;
      advanced) _advanced_menu ;;
      exit) break ;;
    esac
  done
  _clear
  echo "Left the Vibe menu. Type 'vibe menu' to open it again."
}

main "$@"
