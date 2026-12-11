#!/usr/bin/env bash
# prune-images.sh — reclaim disk by removing unused Docker images.
#
# Idempotency: safe to re-run. The second run is a no-op (everything
#   already pruned). Removes images NOT referenced by any container,
#   running or stopped — so currently-enabled app images stay because
#   they're attached to running containers. Rollback images
#   (<image>:vibe-rollback-<slug>) and a standby's app images are kept.
# Reverse: none. Removed images are re-pulled automatically the next
#   time `lib/enable-app.sh <slug>` or `update.sh <slug>` runs against
#   that app. state.json, env files, and the Caddyfile are untouched.
#
# Usage:
#   prune-images.sh
#
# Output:
#   - human progress to stderr (via lib/log.sh)
#   - the literal `docker image prune` summary on stderr
#   - one final JSON line to stdout, e.g.
#       {"phase":"prune-images","reclaimed":"1.234GB","ok":true}
#     The console's runShell helper captures stdout/stderr and surfaces
#     them in the admin UI.

set -uo pipefail

_self="$(readlink -f "${BASH_SOURCE[0]}")"
APPLIANCE_DIR="${APPLIANCE_DIR:-$(dirname "$_self")}"
export APPLIANCE_DIR

VIBE_DIR="${VIBE_DIR:-/opt/vibe}"
VIBE_LOG_DIR="${VIBE_LOG_DIR:-${VIBE_DIR}/logs}"
VIBE_LOG_FILE="${VIBE_LOG_FILE:-${VIBE_LOG_DIR}/prune-images.log}"
VIBE_LOG_PHASE=prune-images

# shellcheck source=/dev/null
. "${APPLIANCE_DIR}/lib/log.sh"
log_init

# Pre-flight: docker daemon reachable? If not, bail with the canonical
# what/causes/diagnose/fix/next recovery hint.
if ! docker info >/dev/null 2>&1; then
  log_error "Docker daemon not reachable from this context.

  Common causes:
    - the docker daemon is not running
    - /var/run/docker.sock is not mounted into this container
    - the calling user lacks access to the docker socket

  Diagnose: sudo docker info
  Fix:      sudo systemctl start docker
  Next:     re-run this script"
  exit 1
fi

# What is kept:
#   - every image a container uses, running or stopped;
#   - every image tagged <image>:vibe-rollback-<slug>. update.sh tags the
#     version an update replaced that way, and no container uses it, so a
#     plain `docker image prune -a` deleted it and "Undo the last update"
#     then failed with "no local rollback image";
#   - on a standby, every image: it keeps the primary's app images ready
#     for a drill or a promote, and no container uses those either. There,
#     only dangling layers are removed.
standby=0
if python3 -c "import json,sys; sys.exit(0 if (json.load(open(sys.argv[1])).get('config') or {}).get('standby_mode') else 1)" "${VIBE_DIR}/state.json" 2>/dev/null; then
  standby=1
  log_info "this box is a standby: keeping the primary's app images, removing only unused leftover layers"
fi

log_info "removing dangling image layers (docker image prune -f)"
prune_out="$(docker image prune -f 2>&1)"
rc=$?
printf '%s\n' "$prune_out" >&2
if [[ $rc -ne 0 ]]; then
  log_error "docker image prune failed (exit $rc)" \
    "diagnose:sudo docker info; df -h /var/lib/docker" \
    "fix:sudo systemctl restart docker, then retry"
  exit "$rc"
fi
reclaimed_bytes=0
if (( standby == 0 )); then
  # Image IDs some container uses.
  # (.Image of a container is the exact image ID it was created from,
  # even after its tag moved to a newer pull.) docker rmi refuses an
  # image a container uses anyway; this just avoids asking.
  used="$(docker ps -aq 2>/dev/null | xargs -r docker inspect --format '{{.Image}}' 2>/dev/null | sort -u)"
  # Every image, one line per tag: <id> <size-bytes> <repo:tag>
  while read -r id size ref; do
    [[ -n "$id" ]] || continue
    grep -qx "$id" <<<"$used" && continue
    # Any tag of this image marks it as a rollback image: keep all of it.
    if docker image inspect --format '{{join .RepoTags " "}}' "$id" 2>/dev/null | grep -q ':vibe-rollback-'; then
      log_info "keeping rollback image" image="$ref"
      continue
    fi
    # An untagged image (pulled by digest: repo:<none>) cannot be removed
    # by name; use its ID.
    if [[ "$ref" == *":<none>" ]]; then target="$id"; else target="$ref"; fi
    if docker rmi "$target" >/dev/null 2>&1; then
      echo "Deleted: $ref" >&2
      # An image's size is counted once, when its last tag goes.
      docker image inspect "$id" >/dev/null 2>&1 || reclaimed_bytes=$(( reclaimed_bytes + size ))
    fi
  done < <(docker images --no-trunc --format '{{.ID}} {{.Size}} {{.Repository}}:{{.Tag}}' 2>/dev/null \
           | while read -r id _ ref; do
               printf '%s %s %s\n' "$id" "$(docker image inspect --format '{{.Size}}' "$id" 2>/dev/null || echo 0)" "$ref"
             done)
fi

# Docker prints "Total reclaimed space: 1.234GB" for the dangling pass;
# add what the unused-image pass freed.
dangling="$(printf '%s\n' "$prune_out" | awk -F': ' '/^Total reclaimed space:/ { print $2 }' | tail -n1)"
reclaimed="$(python3 - "${dangling:-0B}" "$reclaimed_bytes" <<'PYEOF2'
import re, sys
units = {"B": 1, "KB": 1e3, "MB": 1e6, "GB": 1e9, "TB": 1e12, "kB": 1e3}
m = re.match(r"([\d.]+)\s*([kKMGT]?B)", sys.argv[1])
total = (float(m.group(1)) * units.get(m.group(2), 1) if m else 0) + int(sys.argv[2])
for u, f in (("GB", 1e9), ("MB", 1e6), ("kB", 1e3)):
    if total >= f:
        print("%.3g%s" % (total / f, u)); break
else:
    print("%dB" % total)
PYEOF2
)" || reclaimed="unknown"

log_ok "image prune complete" reclaimed="$reclaimed"

# Final JSON summary line on stdout — the console parses this.
printf '{"phase":"prune-images","reclaimed":"%s","ok":true}\n' "$reclaimed"
