# lib/compose-files.sh — build the `-f` list for every docker compose call.
#
# Host-specific customisation belongs in an UNTRACKED override file, never
# in an edit to a tracked one. An operator who hand-edits apps/<slug>.yml
# has to keep re-applying that edit past every update, and lib/self-update.sh
# refuses to run at all while the tree is dirty — so the appliance stops
# updating until someone discards their own work.
#
# Two override files, both optional, both gitignored:
#
#   docker-compose.override.yml   — core services (caddy, postgres, …)
#   apps/<slug>.override.yml      — one app's services
#
# THE BUG THIS FIXES. `docker compose` auto-loads docker-compose.override.yml
# ONLY when no `-f` is passed. bootstrap.sh calls bare `docker compose up -d`
# and so honoured it; every per-app path passes explicit `-f` and so silently
# ignored it. One override file therefore produced two different definitions
# of the same core service depending on which command ran — bootstrap would
# apply it, `vibe update <slug>` would quietly drop it, and the container you
# ended up with depended on which command touched it last. Routing every call
# through this helper makes the file list identical on all paths.
#
# Both spellings docker compose accepts (.yml and .yaml) are honoured, so
# switching a call site from auto-load to explicit -f can't change which
# file wins.
#
# Idempotency: pure function; sets COMPOSE_FILES and touches nothing else.
# Reverse: delete the override file — the next command drops it from the list.

# compose_files [slug]
#
# Sets COMPOSE_FILES to the `-f …` arguments for a compose invocation.
# With no slug: core only. With a slug: core + that app's overlay.
# Later files win on conflict, so overrides come after what they override.
#
# Usage:
#   compose_files "$slug"
#   docker compose "${COMPOSE_FILES[@]}" up -d $services
compose_files() {
  local slug="${1:-}"
  local dir="${APPLIANCE_DIR:-/opt/vibe/appliance}"
  local f

  COMPOSE_FILES=( -f "${dir}/docker-compose.yml" )

  for f in "${dir}/docker-compose.override.yml" "${dir}/docker-compose.override.yaml"; do
    if [[ -f "$f" ]]; then
      COMPOSE_FILES+=( -f "$f" )
      break
    fi
  done

  if [[ -n "$slug" ]]; then
    COMPOSE_FILES+=( -f "${dir}/apps/${slug}.yml" )
    for f in "${dir}/apps/${slug}.override.yml" "${dir}/apps/${slug}.override.yaml"; do
      if [[ -f "$f" ]]; then
        COMPOSE_FILES+=( -f "$f" )
        break
      fi
    done
  fi

  # Every compose call goes through here, so this is also where the
  # registry credential for private app images is picked up.
  registry_auth_env
  return 0
}

# app_image_tag <slug> <default-tag>
#
# The tag this app is meant to run on. After a rollback that is the rollback
# tag, and it stays so until the operator updates the app: recreating it on
# the default tag would silently put back the version that was rolled back,
# with no database backup.
app_image_tag() {
  local slug="$1" default="$2" tag=""
  tag="$(python3 - "${VIBE_STATE_FILE:-${VIBE_DIR:-/opt/vibe}/state.json}" "$slug" <<'PYEOF' 2>/dev/null
import json, sys
print(((json.load(open(sys.argv[1])).get("apps") or {}).get(sys.argv[2]) or {}).get("image_tag") or "")
PYEOF
)" || tag=""
  if [[ "$tag" == "vibe-rollback-${slug}" ]]; then printf '%s' "$tag"; else printf '%s' "$default"; fi
}

# pull_failure_hint <captured-output-file>
#
# One line saying why an image pull failed and what to do, from the
# output docker printed. Private images are the case that matters: GHCR
# answers "denied" / "unauthorized" for an image this appliance has no
# token for, a revoked token, and an image that was never published —
# they cannot be told apart from here, so the hint names all three.
#
# Idempotency: pure; reads the file, prints one line.
pull_failure_hint() {
  local out="${1:-}"
  if [[ -f "$out" ]] && grep -q '^vibe: pull stalled' "$out"; then
    printf '%s' "the download stopped making progress and was stopped. Usually a flaky connection to the registry: retry. If it stalls again at the same point, check for a Tailscale exit node (tailscale status --json | jq .ExitNodeStatus) or a network MTU below 1500 (set {\"mtu\": 1400} in /etc/docker/daemon.json, then systemctl restart docker)."
  elif [[ -f "$out" ]] && grep -qiE 'unauthorized|denied|authentication required|403 Forbidden' "$out"; then
    if [[ -f "${VIBE_DIR:-/opt/vibe}/docker/config.json" ]]; then
      printf '%s' "the registry refused the image: the saved GitHub token was revoked or expired, it has no access to this image, or the image is not published. Check Configuration → System → GitHub access (Test)."
    else
      printf '%s' "the registry refused the image: it is private (or not published yet). If your vendor sent you a GitHub token, add it in Configuration → System → GitHub access, then retry."
    fi
  elif [[ -f "$out" ]] && grep -qiE 'manifest unknown|manifest for .* not found|repository does not exist|name unknown' "$out"; then
    # Registry phrasings only. A bare 'not found' also matches compose's
    # own 'env file ... not found' and a missing docker CLI, which would
    # send the operator to the vendor for a host-side problem.
    printf '%s' "the image or tag does not exist in the registry yet; the app's maintainers owe a published build."
  elif [[ -f "$out" ]] && grep -qiE 'toomanyrequests|rate limit|retry-after' "$out"; then
    printf '%s' "the registry is rate-limiting this host; wait a few minutes and retry."
  else
    printf '%s' "common causes: no internet, DNS, or a registry outage or rate limit; retry in a minute."
  fi
}

# pull_watched <outfile> <command> [args...]
#
# Run an image pull (any command: a `docker compose ... pull`, or a
# function wrapping one) with its output captured in <outfile>, and stop
# it when it stalls. A registry connection can hang mid-layer forever:
# compose keeps printing the same "Downloading 13.63MB" line and never
# exits, so a bootstrap or an enable started from the console just sits
# there. "Progress" is a new distinct output line: a moving download
# changes its byte count, a stalled one repeats itself.
#
#   VIBE_PULL_STALL_SECS      no new line for this long = stalled (300)
#   VIBE_PULL_ATTEMPTS        tries in total when a pull stalls (2); layers
#                             already downloaded are kept between tries
#   VIBE_PULL_HEARTBEAT_SECS  print the latest progress line this often (60;
#                             0 = never), so a slow pull doesn't look hung
#
# Returns the command's own exit code, or 124 when every attempt
# stalled. On a stall, <outfile> ends with a "vibe: pull stalled" line
# that pull_failure_hint recognises.
#
# Idempotency: a pull is idempotent; a stopped one is simply re-run.
# Reverse: none needed; nothing but image layers is written.
pull_watched() {
  local out="$1"; shift
  local stall="${VIBE_PULL_STALL_SECS:-300}" attempts="${VIBE_PULL_ATTEMPTS:-2}"
  local beat="${VIBE_PULL_HEARTBEAT_SECS:-60}" poll="${VIBE_PULL_POLL_SECS:-2}"
  local try=1 pid seen n changed beat_at rc
  : >"$out"
  while :; do
    "$@" >>"$out" 2>&1 &
    pid=$!
    seen=-1; changed=$SECONDS; beat_at=$SECONDS
    while kill -0 "$pid" 2>/dev/null; do
      sleep "$poll"
      n="$(sort -u "$out" 2>/dev/null | wc -l)" || n=0
      if [[ "$n" != "$seen" ]]; then seen="$n"; changed=$SECONDS; fi
      if (( SECONDS - changed >= stall )); then
        _pull_kill_tree "$pid"
        wait "$pid" 2>/dev/null || true
        printf 'vibe: pull stalled: no new download progress for %ss (attempt %s of %s); stopped it.\n' \
          "$stall" "$try" "$attempts" >>"$out"
        break
      fi
      if (( beat > 0 && SECONDS - beat_at >= beat )); then
        beat_at=$SECONDS
        log_info "still ${VIBE_PULL_WHAT:-pulling}: $(grep -v '^vibe: ' "$out" 2>/dev/null | tail -n1 | cut -c1-120)"
      fi
    done
    if ! tail -n1 "$out" 2>/dev/null | grep -q '^vibe: pull stalled'; then
      rc=0; wait "$pid" || rc=$?
      # ghcr.io answers "retry-after: 706µs, allowed: 44000/minute" when it is
      # briefly busy. It means now, not later: ask again.
      if (( rc != 0 && try < attempts )) && grep -qiE 'retry-after|toomanyrequests' "$out"; then
        try=$((try + 1))
        log_warn "the registry is busy; asking again in 10 seconds (attempt ${try} of ${attempts})"
        : >"$out"
        sleep "${VIBE_PULL_BUSY_SECS:-10}"
        continue
      fi
      return "$rc"
    fi
    if (( try >= attempts )); then
      return 124
    fi
    try=$((try + 1))
    log_warn "no progress for ${stall}s (${VIBE_PULL_WHAT:-pulling} images); retrying (attempt ${try} of ${attempts})" \
      "diagnose:tailscale status --json | jq .ExitNodeStatus; curl -sSI https://ghcr.io/v2/ | head -1"
  done
}

# Stop a process and everything it started (docker → docker-compose).
# Killing only the top pid would leave compose running on its own.
_pull_kill_tree() {
  local c
  for c in $(_pull_children "$1"); do _pull_kill_tree "$c"; done
  kill -TERM "$1" 2>/dev/null || true
}

# Child pids of a process. pgrep is not in the console image
# (node:24-bookworm-slim has no procps), so fall back to /proc.
_pull_children() {
  if command -v pgrep >/dev/null 2>&1; then
    pgrep -P "$1" 2>/dev/null || true
    return 0
  fi
  grep -l "^PPid:[[:space:]]*$1\$" /proc/[0-9]*/status 2>/dev/null \
    | sed -E 's#^/proc/([0-9]+)/status$#\1#' || true
}

# registry_auth_env
#
# Point docker at the appliance's own client config when it holds a
# GitHub token for ghcr.io (written by lib/registry-auth.sh from the
# console's Configuration → System → GitHub access). Docker reads
# registry credentials on the CLI side, so this must be set in whichever
# process runs `docker compose pull` / `up` — the console container or
# the host (bootstrap, the `vibe` CLI). Without a stored token nothing is
# exported and docker keeps its default (~/.docker), exactly as before.
#
# DOCKER_CONFIG REPLACES the default directory; docker does not merge the
# two. registry-auth.sh therefore copies root's other registry logins
# (a Docker Hub `docker login`, for example) into the appliance config
# when the token is stored, so they keep working for every compose call.
# A credential helper (credsStore) in root's config is not carried over.
#
# Idempotency: pure; only exports DOCKER_CONFIG. Reverse: remove the
# token (registry-auth.sh remove) — the next call exports nothing.
registry_auth_env() {
  local dir="${VIBE_DIR:-/opt/vibe}/docker"
  if [[ -f "${dir}/config.json" ]]; then
    export DOCKER_CONFIG="$dir"
  fi
}
