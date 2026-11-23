#!/usr/bin/env bash
# bootstrap.sh — single entry point for the Vibe Appliance.
#
# Idempotency: every phase is safe to re-run. State lives in
#   /opt/vibe/state.json; Docker install detects an existing install and
#   skips. Pre-flight is read-only and runs every time. Re-running after
#   any partial-failure converges from the first incomplete phase.
# Reverse: see uninstall.sh (Phase 1 only stubs that — for now,
#   `sudo apt-get remove -y docker-ce docker-ce-cli containerd.io
#   docker-buildx-plugin docker-compose-plugin && rm -rf /opt/vibe`
#   reverses what Phase 1 did).
#
# Invocation forms (all equivalent — bootstrap.sh always ends up
# running from /opt/vibe/appliance):
#
#   # Pipe from the public release channel:
#   curl -fsSL https://raw.githubusercontent.com/KisaesDevLab/vibe-appliance-releases/main/bootstrap.sh \
#     | sudo bash -s -- --mode lan
#
#   # Aspirational redirector (v1.1+ — not yet live):
#   curl -fsSL https://install.kisaes.com/vibe.sh | sudo bash
#
#   # Re-run on an installed box (the standard recovery step):
#   sudo /opt/vibe/appliance/bootstrap.sh --mode domain --domain firm.com --email me@firm.com
#
# Where the code comes from (lib/release-channel.sh): customer boxes install
# a verified release tarball from GitHub Releases on
# KisaesDevLab/vibe-appliance-releases, with no git. A box whose tree is still
# a git checkout is converted on its next bootstrap. Developer boxes opt out
# with --channel=git (persisted), which keeps the old clone/pull behaviour.
#
# Phases (per docs/PLAN.md §2):
#   1. Pre-flight              [implemented in build phase 1]
#   2. Install Docker          [implemented in build phase 1]
#   3. Install Tailscale       [stubbed; build phase 6]
#   4. Generate secrets        [implemented in build phase 2]
#   5. Pull images             [implemented in build phase 2]
#   6. Render Caddyfile        [implemented in build phase 2]
#   7. Bring up core           [implemented in build phase 2]
#   8. Print credentials       [implemented in build phase 2]

set -euo pipefail

# ----------------------------------------------------------------------
# Constants and defaults
# ----------------------------------------------------------------------

# Where the appliance code lives once installed. The `curl | bash` path
# below installs a release here (or, on the git channel, clones the repo).
VIBE_APPLIANCE_DIR_DEFAULT="/opt/vibe/appliance"
# Release channel (default). RELEASE_BASE can point at a mirror;
# VERSION pins a release (e.g. 0.5.0) instead of the latest one.
# An explicit RELEASE_BASE is persisted (config.appliance_release_base) so
# self-update and standby syncs use the same mirror; when it is unset,
# lib/release-channel.sh falls back to the persisted value, then GitHub.
VIBE_APPLIANCE_RELEASE_BASE_DEFAULT="https://github.com/KisaesDevLab/vibe-appliance-releases/releases"
CONFIG_RELEASE_BASE="${VIBE_APPLIANCE_RELEASE_BASE:-}"
if [[ -n "$CONFIG_RELEASE_BASE" ]]; then export VIBE_APPLIANCE_RELEASE_BASE; fi
export VIBE_APPLIANCE_VERSION="${VIBE_APPLIANCE_VERSION:-latest}"
# Git channel (developer boxes only; needs access to the private repo).
VIBE_APPLIANCE_REPO="${VIBE_APPLIANCE_REPO:-https://github.com/KisaesDevLab/Vibe-Appliance.git}"
VIBE_APPLIANCE_BRANCH="${VIBE_APPLIANCE_BRANCH:-main}"
# --channel this run ("" = keep the persisted choice, default release).
CONFIG_CHANNEL="${VIBE_APPLIANCE_CHANNEL:-}"

# Where runtime state lives on the host.
export VIBE_DIR="${VIBE_DIR:-/opt/vibe}"
export VIBE_LOG_DIR="${VIBE_DIR}/logs"
export VIBE_LOG_FILE="${VIBE_LOG_DIR}/bootstrap.log"
export VIBE_STATE_FILE="${VIBE_DIR}/state.json"

# Default config.
CONFIG_MODE="lan"
CONFIG_DOMAIN=""
CONFIG_EMAIL=""
# Track whether the operator explicitly passed each network-identity flag
# THIS invocation. A bare re-run (`sudo bash bootstrap.sh` — the recovery
# step every error message recommends) must inherit the persisted
# mode/domain/email from state.json rather than silently resetting a
# domain-mode HTTPS install back to LAN defaults. Same pattern as
# CONFIG_TAILSCALE_EXPLICIT below.
CONFIG_MODE_EXPLICIT="false"
CONFIG_DOMAIN_EXPLICIT="false"
CONFIG_EMAIL_EXPLICIT="false"
CONFIG_TUNNEL_SUBDOMAIN_EXPLICIT="false"
# In domain mode every app serves from a single hostname under
# `${TUNNEL_SUBDOMAIN}.${DOMAIN}` with path-prefix routing (mirroring
# LAN mode). Default subdomain label is "vibe" — operators can override
# via --tunnel-subdomain. Per-app subdomains were the prior model;
# they broke login flows because the bundled SPAs are built with
# `base: '/<slug>/'` and any per-host mount required a catch-all 302
# that downgraded POST→GET (RFC 7231 §6.4.3). See commits 3a6ffee /
# 4907588 for the history.
CONFIG_TUNNEL_SUBDOMAIN="vibe"
# Hostname tag and apex ownership — for running more than one appliance
# under one domain. Both live in /opt/vibe/env/appliance.env (HOST_TAG,
# APEX_DOMAIN_OWNED) so the console's Network settings edit the same
# values; a flag here only writes when it is passed, so a bare re-run
# keeps whatever is already set. See lib/vibe_hosts.py for the naming
# rules.
CONFIG_HOST_TAG=""
CONFIG_HOST_TAG_EXPLICIT="false"
CONFIG_APEX_OWNED=""
CONFIG_TAILSCALE="false"
CONFIG_TAILSCALE_AUTHKEY=""
# Tracks whether the operator explicitly opted into Tailscale this
# invocation (--tailscale or --tailscale-authkey). The persisted
# state.config.tailscale flag is only overwritten when this is true —
# otherwise a re-bootstrap clobbers panel-driven Tailscale setup
# back to "false" on every run, which broke the admin status banner.
CONFIG_TAILSCALE_EXPLICIT="false"
CONFIG_RESET_ENV="false"
CONFIG_FORCE="false"
# Whether to install Cockpit on the host. Default true; can be turned
# off via --no-cockpit on hosts that already have their own admin
# tooling or that don't need a host-OS UI.
CONFIG_COCKPIT="true"
# UFW. Tri-state: "" = default (turn it on once, see lib/ufw-rules.sh
# _ufw_should_turn_on), "off" = --no-firewall (remembered in
# state.config.firewall), "on" = --firewall (turn it on now regardless).
CONFIG_FIREWALL=""
# Cloudflare DNS-01 token — OPT-IN, used only with the custom Caddy
# build (caddy/Dockerfile.cloudflare). Default install uses HTTP-01 and
# ignores this. Read from --cloudflare-api-token flag or the
# CLOUDFLARE_API_TOKEN env var; persisted to /opt/vibe/env/shared.env
# after secrets phase. Caddy reads it via env_file at runtime IF the
# operator has switched to the custom image.
CONFIG_CLOUDFLARE_API_TOKEN="${CLOUDFLARE_API_TOKEN:-}"
# Phase 8.5 Workstream B — opt-in Claude Code install on the host for
# operator-driven troubleshooting. Default off; flip via
# --with-claude-code. The optional API key is persisted to appliance.env
# (Workstream C) by phase_secrets.
CONFIG_CLAUDE_CODE="false"
# Tri-state on purpose: "" means "leave whatever the operator already chose".
# A bare re-run of bootstrap must never silently revoke or grant this.
CONFIG_LAN_ONLY_COOKIES=""
CONFIG_ANTHROPIC_API_KEY="${ANTHROPIC_API_KEY:-}"

# ----------------------------------------------------------------------
# Minimal output helpers (used before lib/log.sh is available)
# ----------------------------------------------------------------------

_pre_log() {
  printf '[bootstrap] %s\n' "$*" >&2
}
_pre_die() {
  printf '[bootstrap] ERROR: %s\n' "$*" >&2
  exit 1
}

# ----------------------------------------------------------------------
# Flag parsing
# ----------------------------------------------------------------------

usage() {
  cat <<'EOF'
bootstrap.sh — install / reconfigure the Vibe Appliance.

USAGE
  sudo ./bootstrap.sh [flags]
  curl -fsSL https://raw.githubusercontent.com/KisaesDevLab/vibe-appliance-releases/main/bootstrap.sh | sudo bash -s -- [flags]

FLAGS
  --mode {domain,lan,tailscale}   Deployment mode. Default: lan.
  --domain DOMAIN                 Required for --mode domain.
  --host-tag TAG                  Only for running more than one appliance under
                                  one domain. Every built-in hostname becomes
                                  <label>-TAG (vibe-TAG, tb-TAG, cockpit-TAG) so
                                  the appliances do not collide. Labels you set
                                  yourself are never tagged. Persisted; pass
                                  --host-tag '' to clear it.
  --no-apex | --apex              Whether this appliance serves the bare DOMAIN
                                  and www.DOMAIN (default: yes). Use --no-apex on
                                  every appliance after the first under a domain.
  --tunnel-subdomain SUB          Single subdomain label that fronts every app
                                  in --mode domain. Default: vibe. The full
                                  host is ${SUB}.${DOMAIN}; apps live at
                                  /${prefix}/ underneath it, where ${prefix}
                                  is the app slug with the redundant `vibe-`
                                  stripped (e.g. /tb, /mybooks). Mirrors LAN
                                  routing. Must be a single DNS label.
                                  A label other than vibe also names the
                                  admin tools when no --host-tag is set:
                                  SUB-cockpit, SUB-portainer, SUB-backup.
  --email  EMAIL                  ACME contact email for --mode domain.
  --tailscale                     Also install Tailscale (any mode).
  --tailscale-authkey KEY         Pre-shared authkey for unattended Tailscale up.
  --cloudflare-api-token TOKEN    [Advanced/opt-in] Cloudflare API token with
                                  Zone:DNS:Edit. ONLY used by the opt-in DNS-01
                                  wildcard cert path (caddy/Dockerfile.cloudflare).
                                  The default install uses HTTP-01 per-subdomain
                                  certs and ignores this. Persisted to
                                  /opt/vibe/env/shared.env. Also reads
                                  CLOUDFLARE_API_TOKEN from the environment.
  --reset-env                     Regenerate /opt/vibe/env/*.env from templates
                                  (data preserved; secrets rotated).
  --force                         Continue past WARN-level pre-flight findings.
                                  Does NOT skip pre-flight checks.
  --no-cockpit                    Skip the host Cockpit install (default is to
                                  install). Useful on hosts that already have
                                  their own admin tooling.
  --no-firewall                   Do not turn the UFW firewall on. By default
                                  setup turns it on once: SSH allowed first
                                  (every port sshd uses, and yours), then 80
                                  and 443, then the appliance's rules. Use this
                                  behind a cloud firewall you manage yourself.
                                  Remembered; it never turns UFW off (that is
                                  `sudo ufw disable`).
  --firewall                      Turn UFW on now, even if it was turned off
                                  after an earlier setup or --no-firewall was
                                  chosen (installs ufw if missing).
  --with-claude-code              [Phase 8.5] Install Claude Code on the host
                                  for operator-driven troubleshooting (opt-in;
                                  reachable only via SSH or Cockpit Terminal).
                                  Pulls Node 24 (LTS) from NodeSource and installs
                                  @anthropic-ai/claude-code via npm.
  --anthropic-api-key KEY         API key persisted to /opt/vibe/env/appliance.env.
                                  Used by Claude Code (with --with-claude-code)
                                  and by per-app AI features that opt into the
                                  shared key via manifest ui blocks. Reads
                                  ANTHROPIC_API_KEY from the environment too.
  --lan-only-cookies              Allow session cookies to drop the `Secure`
                                  flag so the plain-HTTP emergency ports
                                  (5171-5198) are usable for sign-in, not just
                                  liveness checks. Typing this flag IS the
                                  agreement to the trade-off. It only takes
                                  effect while those ports are verifiably
                                  firewalled to RFC1918 + Tailscale CGNAT; if
                                  that check fails, bootstrap refuses and says
                                  why. Re-verified on every app enable and by
                                  doctor.sh, so it cannot outlive the
                                  restriction that justifies it.
  --secure-cookies                Revoke the above and restore `Secure`
                                  cookies everywhere.
  --channel {release,git}         Where appliance code comes from. Default:
                                  release (verified tarballs from GitHub
                                  Releases; no git on the box). git is for
                                  developer boxes with access to the source
                                  repo. Persisted.
  -h | --help                     Show this help.

ENVIRONMENT
  VIBE_APPLIANCE_VERSION          Release to install (e.g. 0.5.0). Default: latest.
  VIBE_APPLIANCE_RELEASE_BASE     Release channel URL (a mirror). Persisted,
                                  so updates use it too. Default:
                                  https://github.com/KisaesDevLab/vibe-appliance-releases/releases

DOCS
  See docs/INSTALL.md and docs/TROUBLESHOOTING.md under /opt/vibe/appliance.
EOF
}

parse_flags() {
  while (( $# > 0 )); do
    case "$1" in
      --mode)            CONFIG_MODE="${2:?--mode requires a value}"; CONFIG_MODE_EXPLICIT="true"; shift 2 ;;
      --mode=*)          CONFIG_MODE="${1#*=}"; CONFIG_MODE_EXPLICIT="true"; shift ;;
      --domain)          CONFIG_DOMAIN="${2:?--domain requires a value}"; CONFIG_DOMAIN_EXPLICIT="true"; shift 2 ;;
      --domain=*)        CONFIG_DOMAIN="${1#*=}"; CONFIG_DOMAIN_EXPLICIT="true"; shift ;;
      --tunnel-subdomain)   CONFIG_TUNNEL_SUBDOMAIN="${2:?--tunnel-subdomain requires a value}"; CONFIG_TUNNEL_SUBDOMAIN_EXPLICIT="true"; shift 2 ;;
      --tunnel-subdomain=*) CONFIG_TUNNEL_SUBDOMAIN="${1#*=}"; CONFIG_TUNNEL_SUBDOMAIN_EXPLICIT="true"; shift ;;
      --host-tag)        CONFIG_HOST_TAG="${2?--host-tag requires a value (use --host-tag '' to clear it)}"; CONFIG_HOST_TAG_EXPLICIT="true"; shift 2 ;;
      --host-tag=*)      CONFIG_HOST_TAG="${1#*=}"; CONFIG_HOST_TAG_EXPLICIT="true"; shift ;;
      --no-apex)         CONFIG_APEX_OWNED="false"; shift ;;
      --apex)            CONFIG_APEX_OWNED="true"; shift ;;
      --email)           CONFIG_EMAIL="${2:?--email requires a value}"; CONFIG_EMAIL_EXPLICIT="true"; shift 2 ;;
      --email=*)         CONFIG_EMAIL="${1#*=}"; CONFIG_EMAIL_EXPLICIT="true"; shift ;;
      --tailscale)       CONFIG_TAILSCALE="true"; CONFIG_TAILSCALE_EXPLICIT="true"; shift ;;
      --tailscale-authkey)        CONFIG_TAILSCALE_AUTHKEY="${2:?--tailscale-authkey requires a value}"; CONFIG_TAILSCALE="true"; CONFIG_TAILSCALE_EXPLICIT="true"; shift 2 ;;
      --tailscale-authkey=*)      CONFIG_TAILSCALE_AUTHKEY="${1#*=}"; CONFIG_TAILSCALE="true"; CONFIG_TAILSCALE_EXPLICIT="true"; shift ;;
      --cloudflare-api-token)     CONFIG_CLOUDFLARE_API_TOKEN="${2:?--cloudflare-api-token requires a value}"; shift 2 ;;
      --cloudflare-api-token=*)   CONFIG_CLOUDFLARE_API_TOKEN="${1#*=}"; shift ;;
      --reset-env)       CONFIG_RESET_ENV="true"; shift ;;
      --force)           CONFIG_FORCE="true"; shift ;;
      --no-cockpit)      CONFIG_COCKPIT="false"; shift ;;
      --no-firewall)     CONFIG_FIREWALL="off"; shift ;;
      --firewall)        CONFIG_FIREWALL="on"; shift ;;
      --with-claude-code) CONFIG_CLAUDE_CODE="true"; shift ;;
      --lan-only-cookies) CONFIG_LAN_ONLY_COOKIES="true"; shift ;;
      --secure-cookies)   CONFIG_LAN_ONLY_COOKIES="false"; shift ;;
      --anthropic-api-key)        CONFIG_ANTHROPIC_API_KEY="${2:?--anthropic-api-key requires a value}"; shift 2 ;;
      --anthropic-api-key=*)      CONFIG_ANTHROPIC_API_KEY="${1#*=}"; shift ;;
      --channel)         CONFIG_CHANNEL="${2:?--channel requires a value}"; shift 2 ;;
      --channel=*)       CONFIG_CHANNEL="${1#*=}"; shift ;;
      -h|--help)         usage; exit 0 ;;
      *)
        _pre_log "Unknown flag: $1"
        usage >&2
        exit 2
        ;;
    esac
  done

  case "$CONFIG_MODE" in
    domain|lan|tailscale) ;;
    *) _pre_die "--mode must be one of: domain, lan, tailscale (got '$CONFIG_MODE')" ;;
  esac
  case "$CONFIG_CHANNEL" in
    ""|release|git) ;;
    *) _pre_die "--channel must be release or git (got '$CONFIG_CHANNEL')" ;;
  esac
  # lib/release-channel.sh reads this; an explicit choice beats state.json.
  if [[ -n "$CONFIG_CHANNEL" ]]; then export VIBE_APPLIANCE_CHANNEL="$CONFIG_CHANNEL"; fi

  # --mode domain needs a domain AND an ACME email, but they may come
  # from a previous run's state.json rather than this command line —
  # lib/exit-domain-mode.sh, for one, prints a re-entry command with no
  # --email. The effective-config validation in main(), which runs after
  # state adoption and before any phase, enforces the requirement.

  # Validate the tunnel subdomain label. RFC 1035: 1-63 chars, [a-z0-9],
  # may contain '-' but not at the ends. Reject dots so the operator
  # can't accidentally pass an FQDN here and end up with
  # "sub.example.com.example.com".
  if [[ -z "$CONFIG_TUNNEL_SUBDOMAIN" ]]; then
    _pre_die "--tunnel-subdomain must be a non-empty DNS label (got empty)"
  fi
  if ! [[ "$CONFIG_TUNNEL_SUBDOMAIN" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; then
    _pre_die "--tunnel-subdomain must be a single DNS label (a-z, 0-9, '-' allowed; no dots, no underscores; got '$CONFIG_TUNNEL_SUBDOMAIN')"
  fi

  # Validate the hostname tag early (the repo may not be cloned yet, so
  # this is a plain regex; lib/vibe_hosts.py re-checks the full naming
  # once it is available). Empty is valid: it clears the tag.
  if [[ -n "$CONFIG_HOST_TAG" ]] && ! [[ "$CONFIG_HOST_TAG" =~ ^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$ ]]; then
    _pre_die "--host-tag must be 1-32 characters of a-z, 0-9 and '-', not starting or ending with '-' (got '$CONFIG_HOST_TAG'). Example: --host-tag office2"
  fi
}

# ----------------------------------------------------------------------
# Self-clone fallback for `curl | bash` invocation
# ----------------------------------------------------------------------
# When the script is piped from curl, BASH_SOURCE[0] is empty, /dev/stdin,
# or "main", and lib/* files aren't accessible. Detect that, install git,
# clone the repo to /opt/vibe/appliance, and re-exec from disk.

_running_from_pipe() {
  local src="${BASH_SOURCE[0]:-}"
  [[ -z "$src" ]] && return 0
  case "$src" in
    main|bash|-|/dev/stdin|/dev/fd/*|/proc/self/fd/*) return 0 ;;
  esac
  [[ -f "$src" ]] || return 0
  return 1
}

_self_clone_and_exec() {
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    _pre_die "must run as root. Pipe through sudo: curl -fsSL ... | sudo bash"
  fi

  # Move to a directory that's guaranteed to exist after we mutate
  # /opt/vibe/appliance below. If the operator was *inside* that
  # directory when running curl|bash, the mv-aside on line ~213
  # deletes their shell's CWD; subsequent git/exec calls then die
  # with "Unable to read current working directory" before we even
  # reach phase 1. Cheap, safe, no observable side effect when the
  # operator is already somewhere else.
  cd / || _pre_die "cannot cd to / (filesystem in unusable state)"

  # No --channel this run: a developer box that recorded --channel=git
  # (and is still a checkout) stays on git rather than being converted.
  if [[ -z "${VIBE_APPLIANCE_CHANNEL:-}" && -d "${VIBE_APPLIANCE_DIR_DEFAULT}/.git" ]]; then
    if [[ "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("config",{}).get("appliance_channel","") or "")' \
          "$VIBE_STATE_FILE" 2>/dev/null || true)" == "git" ]]; then
      export VIBE_APPLIANCE_CHANNEL=git
    fi
  fi

  if [[ "${VIBE_APPLIANCE_CHANNEL:-}" != "git" ]]; then
    _self_install_release "$@"
  fi

  _pre_log "running via 'curl | bash' on the git channel — installing git and cloning repo to ${VIBE_APPLIANCE_DIR_DEFAULT}"

  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends git ca-certificates curl >/dev/null

  mkdir -p "$(dirname "$VIBE_APPLIANCE_DIR_DEFAULT")"

  # Surface git failures with an actionable hint instead of letting the
  # next phase die confusingly on a missing lib/ file. The repo's required
  # for every subsequent phase — a partial / empty clone is unrecoverable
  # without an explicit re-fetch.
  if [[ -d "${VIBE_APPLIANCE_DIR_DEFAULT}/.git" ]]; then
    _pre_log "existing checkout found at ${VIBE_APPLIANCE_DIR_DEFAULT}; updating"
    git -C "$VIBE_APPLIANCE_DIR_DEFAULT" fetch --quiet origin "$VIBE_APPLIANCE_BRANCH" \
      || _pre_die "git fetch failed for ${VIBE_APPLIANCE_REPO} (branch ${VIBE_APPLIANCE_BRANCH}).
        cause: transient network failure, or the branch was renamed/removed upstream.
        diagnose: sudo -i git -C ${VIBE_APPLIANCE_DIR_DEFAULT} fetch -v origin ${VIBE_APPLIANCE_BRANCH}
        fix: re-run the curl|bash one-liner once network connectivity is restored."
    git -C "$VIBE_APPLIANCE_DIR_DEFAULT" checkout --quiet "$VIBE_APPLIANCE_BRANCH" \
      || _pre_die "git checkout ${VIBE_APPLIANCE_BRANCH} failed inside ${VIBE_APPLIANCE_DIR_DEFAULT}.
        fix: rm -rf ${VIBE_APPLIANCE_DIR_DEFAULT} && re-run the installer."
    git -C "$VIBE_APPLIANCE_DIR_DEFAULT" reset --hard --quiet "origin/${VIBE_APPLIANCE_BRANCH}" \
      || _pre_die "git reset --hard failed inside ${VIBE_APPLIANCE_DIR_DEFAULT}."
  else
    if [[ -e "$VIBE_APPLIANCE_DIR_DEFAULT" ]]; then
      mv "$VIBE_APPLIANCE_DIR_DEFAULT" "${VIBE_APPLIANCE_DIR_DEFAULT}.bak.$(date -u +%Y%m%d%H%M%S)"
    fi
    git clone --quiet --depth 1 --branch "$VIBE_APPLIANCE_BRANCH" "$VIBE_APPLIANCE_REPO" "$VIBE_APPLIANCE_DIR_DEFAULT" \
      || _pre_die "git clone failed for ${VIBE_APPLIANCE_REPO} (branch ${VIBE_APPLIANCE_BRANCH}).
        cause: transient network failure, GitHub outage, or DNS misconfiguration.
        diagnose: sudo -i git clone --depth 1 --branch ${VIBE_APPLIANCE_BRANCH} ${VIBE_APPLIANCE_REPO} /tmp/vibe-test
        fix: re-run the curl|bash one-liner once network connectivity is restored."
  fi

  _pre_log "re-executing $VIBE_APPLIANCE_DIR_DEFAULT/bootstrap.sh"
  export VIBE_APPLIANCE_REEXECED=1
  exec "${VIBE_APPLIANCE_DIR_DEFAULT}/bootstrap.sh" "$@"
}

# The release-channel half of `curl | bash`. lib/ isn't on disk yet, so
# this does the minimum inline: resolve release.json once (pinning
# "latest" to one version), download that version's tarball, check its
# sha256, unpack it to appliance.next.tmp. Then it hands over to the
# unpacked lib/release-channel.sh, which checks every file, carries
# .env and override files from any existing install, swaps the tree into
# place (converting a git checkout, keeping it as a backup) and re-execs
# bootstrap from /opt/vibe/appliance. No git is installed.
_self_install_release() {
  local base="${VIBE_APPLIANCE_RELEASE_BASE:-}" want="$VIBE_APPLIANCE_VERSION"
  # Re-running the one-liner on a box installed from a mirror keeps it.
  if [[ -z "$base" ]]; then
    base="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("config",{}).get("appliance_release_base","") or "")' "$VIBE_STATE_FILE" 2>/dev/null || true)"
  fi
  base="${base:-$VIBE_APPLIANCE_RELEASE_BASE_DEFAULT}"
  local live="$VIBE_APPLIANCE_DIR_DEFAULT"
  local tmp="${live}.next.tmp" dl="${live}.next.tar.gz" url meta parsed ver sha
  local curl_opts=(-fsSL --retry 3 --retry-delay 2 --connect-timeout 15 --max-time 900)

  _pre_log "running via 'curl | bash' — installing appliance release '${want}' from ${base}"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  apt-get install -y -qq --no-install-recommends ca-certificates curl tar python3 >/dev/null \
    || _pre_die "could not install curl/tar/python3 with apt.
        cause: apt is locked by another process (unattended-upgrades on a fresh droplet), or no network.
        diagnose: sudo apt-get update
        fix: wait a minute and re-run the one-liner."

  if [[ "$want" == "latest" ]]; then
    url="${base}/latest/download/release.json"
  else
    [[ "$want" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]] || _pre_die "VIBE_APPLIANCE_VERSION must look like 0.5.0 (got '${want}')."
    url="${base}/download/v${want#v}/release.json"
  fi
  meta="$(curl "${curl_opts[@]}" "$url")" \
    || _pre_die "could not fetch ${url}.
        cause: no internet or DNS on this box, GitHub unreachable, or (for a pinned version) that version was never published.
        diagnose: curl -fsSIL ${url}
        fix: restore connectivity (or pick a published version) and re-run the one-liner."
  parsed="$(printf '%s' "$meta" | python3 -c '
import json, re, sys
r = json.load(sys.stdin)
v, s = str(r.get("version", "")), str(r.get("sha256", ""))
assert re.fullmatch(r"\d+\.\d+\.\d+", v) and re.fullmatch(r"[0-9a-f]{64}", s)
print(v, s)' 2>/dev/null)" \
    || _pre_die "release.json at ${url} is malformed.
        cause: a release that is still being published.
        fix: wait a few minutes and re-run the one-liner."
  read -r ver sha <<<"$parsed"

  mkdir -p "$(dirname "$live")"
  rm -rf "$tmp" "$dl"
  curl "${curl_opts[@]}" -o "$dl" "${base}/download/v${ver}/vibe-appliance.tar.gz" \
    || { rm -f "$dl"; _pre_die "could not download release ${ver}.
        diagnose: curl -fsSIL ${base}/download/v${ver}/vibe-appliance.tar.gz
        fix: re-run the one-liner once the network is back."; }
  [[ "$(sha256sum "$dl" | cut -d' ' -f1)" == "$sha" ]] \
    || { rm -f "$dl"; _pre_die "release ${ver} does not match its published checksum.
        cause: a corrupted or intercepted download.
        fix: re-run the one-liner; if it repeats, do not install and report it."; }
  mkdir -p "$tmp"
  tar -xzf "$dl" -C "$tmp" \
    || { rm -rf "$tmp" "$dl"; _pre_die "could not unpack release ${ver}.
        diagnose: df -h $(dirname "$live")
        fix: free some disk space and re-run the one-liner."; }
  rm -f "$dl"
  [[ -f "${tmp}/lib/release-channel.sh" ]] \
    || { rm -rf "$tmp"; _pre_die "release ${ver} is incomplete (no lib/release-channel.sh); report it."; }

  _pre_log "release ${ver} downloaded and verified; installing to ${live}"
  # RC_LIVE pins the helper to the tree staged above, whatever VIBE_DIR says.
  exec env RC_LIVE="$live" bash "${tmp}/lib/release-channel.sh" adopt-staged --version "$ver" -- "$@"
}

# On-disk conversion: bootstrap running from a git checkout at
# /opt/vibe/appliance on the release channel replaces that checkout with
# the release (carrying .env and override files; the checkout is parked
# at appliance.git-backup.<ts>) and re-execs. This is how boxes installed
# from git before the source repo went private move over: their next
# bootstrap — from the self-update button, a standby sync or by hand —
# converts them. A no-op on release installs and on --channel=git.
_maybe_convert_git_checkout() {
  [[ -d "${APPLIANCE_DIR}/.git" && ! -f "${APPLIANCE_DIR}/RELEASE" ]] || return 0
  [[ -f "${APPLIANCE_DIR}/lib/release-channel.sh" ]] || return 0
  # Only the installed tree; a developer's clone elsewhere is left alone.
  [[ "$APPLIANCE_DIR" == "$(readlink -f "$VIBE_APPLIANCE_DIR_DEFAULT" 2>/dev/null)" ]] || return 0
  # shellcheck source=lib/release-channel.sh
  . "${APPLIANCE_DIR}/lib/release-channel.sh"
  [[ "$(rc_channel)" == "release" ]] || return 0
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    _pre_die "must run as root to switch this appliance to the release channel: sudo bash ${APPLIANCE_DIR}/bootstrap.sh"
  fi

  # Take self-update's lock so a manual bootstrap can't clean up (rc_recover)
  # or overwrite (rc_fetch) a download an Update-button run is making. When
  # self-update itself started this bootstrap, it holds the lock on fd 9,
  # which we inherited; flock on that same descriptor succeeds.
  local lock="${VIBE_DIR:-/opt/vibe}/logs/self-update.lock" lockfd=8
  if command -v flock >/dev/null 2>&1; then
    if [[ "$(readlink /proc/$$/fd/9 2>/dev/null)" == "$lock" ]]; then
      lockfd=9
    else
      mkdir -p "$(dirname "$lock")" 2>/dev/null || true
      exec 8>"$lock" || lockfd=""
    fi
    if [[ -n "$lockfd" ]] && ! flock -n "$lockfd"; then
      _pre_log "WARNING: an appliance update is running right now; not switching to the release channel this time."
      _pre_log "  fix: wait for it to finish (Settings → Appliance update), then re-run: sudo bash ${APPLIANCE_DIR}/bootstrap.sh"
      [[ "$lockfd" == 8 ]] && exec 8>&-
      return 0
    fi
  fi

  # Hand edits to tracked files would drop out of the running tree (they
  # survive only in the parked git backup). Self-update and standby sync
  # refuse such a tree; so does this. The one-liner converts it anyway.
  local _edits
  if ! _edits="$(git -c safe.directory="$APPLIANCE_DIR" -C "$APPLIANCE_DIR" status --porcelain --untracked-files=no 2>/dev/null)" \
     || [[ -n "$_edits" ]]; then
    _pre_log "WARNING: not switching to the release channel: this git checkout has local changes to shipped files${_edits:+:}"
    [[ -n "$_edits" ]] && printf '%s\n' "$_edits" | head -10 | sed 's/^/    /' >&2
    _pre_log "  diagnose: cd ${APPLIANCE_DIR} && sudo git status"
    _pre_log "  fix: move host-specific changes into override files (docs/LOCAL_OVERRIDES.md) and re-run bootstrap; or, to discard them, re-run the install one-liner from docs/INSTALL.md (the checkout is kept as a backup)."
    _pre_log "  Continuing on the git checkout; nothing was changed."
    [[ "$lockfd" == 8 ]] && exec 8>&-
    return 0
  fi

  _pre_log "this appliance is a git checkout; switching it to the release channel (release '${VIBE_APPLIANCE_VERSION}')"
  _pre_log "  (a developer box can stay on git: sudo bash ${APPLIANCE_DIR}/bootstrap.sh --channel=git)"
  rc_recover
  # A failed download changes nothing, and the git checkout still works,
  # so it must not take down the bootstrap the operator is running for
  # some other reason. Warn, carry on with the code on disk; the next
  # bootstrap tries again.
  if ! rc_fetch "$VIBE_APPLIANCE_VERSION"; then
    _pre_log "WARNING: could not switch to the release channel: ${RC_ERROR}."
    _pre_log "  fix: ${RC_HINT:-re-run bootstrap later}. Continuing on the git checkout; nothing was changed."
    [[ "$lockfd" == 8 ]] && exec 8>&-
    return 0
  fi
  rc_install_next \
    || _pre_die "could not switch to the release channel: ${RC_ERROR}.
        fix: ${RC_HINT:-sudo bash ${APPLIANCE_DIR}/lib/release-channel.sh recover, then re-run bootstrap}"
  [[ "$lockfd" == 8 ]] && exec 8>&-
  export VIBE_APPLIANCE_REEXECED=1
  exec "${RC_LIVE}/bootstrap.sh" "$@"
}

# ----------------------------------------------------------------------
# Phase implementations
# ----------------------------------------------------------------------

phase_preflight() {
  log_phase_banner 1 "Pre-flight checks" "preflight"
  state_set_phase preflight running

  set +e
  preflight_run_all
  local errors=$?
  set -e

  if (( errors > 0 )); then
    state_set_phase preflight failed "${errors} check(s) failed"
    die "Pre-flight failed with ${errors} error(s). Fix the items above and re-run bootstrap."
  fi

  state_set_phase preflight ok
  log_ok "pre-flight passed"
}

phase_docker() {
  log_phase_banner 2 "Install Docker" "docker"

  # Idempotent path: if a working Docker ≥ 24 is already installed, do
  # nothing beyond marking the phase ok. This protects re-runs from
  # touching apt at all.
  if _docker_installed_and_recent; then
    log_ok "Docker already installed: $(docker --version)"
    state_set_phase docker ok
    return 0
  fi

  # Hard fail if snap-Docker is in the picture. The snap version of
  # Docker can't see /opt mounts cleanly and makes compose plugins flaky.
  # Telling the user up-front is cheaper than diagnosing it on phase 5.
  if command -v snap >/dev/null 2>&1 && snap list docker >/dev/null 2>&1; then
    log_check_fail "Docker is the snap version" \
      "Snap-installed Docker doesn't work reliably with this appliance." \
      "cause:Ubuntu Server installer or a previous setup picked the snap." \
      "diagnose:snap list docker" \
      "fix:sudo snap remove docker" \
      "fix:Then re-run bootstrap; this script will install Docker CE from docker.com."
    state_set_phase docker failed "snap docker installed"
    die "Remove snap docker and re-run bootstrap."
  fi

  state_set_phase docker running

  log_step "installing Docker CE from docker.com"
  if ! _install_docker_ce; then
    state_set_phase docker failed "apt install failed"
    die "Docker install failed. See ${VIBE_LOG_FILE} for details, then re-run bootstrap."
  fi

  log_step "enabling and starting docker.service"
  systemctl enable --now docker >/dev/null 2>&1 || {
    state_set_phase docker failed "systemctl enable --now docker failed"
    die "Failed to start docker.service. Check 'systemctl status docker' and re-run."
  }

  # Health check: the daemon answers and compose plugin is present.
  if ! docker version >/dev/null 2>&1; then
    state_set_phase docker failed "daemon not responding after install"
    die "Docker daemon not responding. Try 'sudo systemctl status docker' and re-run."
  fi
  if ! docker compose version >/dev/null 2>&1; then
    state_set_phase docker failed "compose plugin not present after install"
    die "docker compose plugin is missing. Re-run bootstrap."
  fi

  log_ok "Docker installed: $(docker --version)"
  log_ok "Compose plugin: $(docker compose version)"
  state_set_phase docker ok
}

# Docker presence + version check. Returns 0 if Docker is installed and
# at major version 24+, 1 otherwise.
_docker_installed_and_recent() {
  command -v docker >/dev/null 2>&1 || return 1
  local ver
  ver="$(docker --version 2>/dev/null | awk '{print $3}' | tr -d ',')"
  [[ -n "$ver" ]] || return 1
  local major="${ver%%.*}"
  [[ "$major" =~ ^[0-9]+$ ]] || return 1
  (( major >= 24 ))
}

# Install Docker CE per Docker's official Ubuntu instructions. Returns 0
# on success, 1 on failure. Output captured to $VIBE_LOG_FILE.
_install_docker_ce() {
  export DEBIAN_FRONTEND=noninteractive

  {
    apt-get update -qq
    apt-get install -y -qq --no-install-recommends ca-certificates curl gnupg

    install -m 0755 -d /etc/apt/keyrings
    if [[ ! -s /etc/apt/keyrings/docker.asc ]]; then
      curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
        -o /etc/apt/keyrings/docker.asc
      chmod a+r /etc/apt/keyrings/docker.asc
    fi

    local arch codename
    arch="$(dpkg --print-architecture)"
    # shellcheck disable=SC1091
    codename="$(. /etc/os-release && printf '%s' "${VERSION_CODENAME:-noble}")"

    cat >/etc/apt/sources.list.d/docker.list <<EOF
deb [arch=${arch} signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${codename} stable
EOF

    apt-get update -qq
    apt-get install -y -qq --no-install-recommends \
      docker-ce \
      docker-ce-cli \
      containerd.io \
      docker-buildx-plugin \
      docker-compose-plugin
  } >>"$VIBE_LOG_FILE" 2>&1
}

# Phases still pending implementation print a "not yet implemented" line
# and record 'skipped'. Bootstrap exits cleanly after them.
_phase_stub() {
  local n="$1" title="$2" slug="$3" notes="$4"
  log_phase_banner "$n" "$title" "$slug"
  log_warn "${title} — not yet implemented (will land in Phase ${notes})"
  state_set_phase "$slug" skipped "phase implementation pending"
}

# --- Phase 3 — mode-specific host infrastructure ----------------------
# Tailscale install + bring-up for tailscale mode (or for the
# domain-with-tailscale combo). Avahi advertise for LAN mode.
# Domain-only mode: skipped (Caddy + Cloudflare DNS-01 handle it).
phase_tailscale() {
  log_phase_banner 3 "Mode-specific infrastructure" "tailscale"

  local needs_tailscale="false" needs_avahi="false"

  if [[ "$CONFIG_MODE" == "tailscale" || "$CONFIG_TAILSCALE" == "true" ]]; then
    needs_tailscale="true"
  fi
  if [[ "$CONFIG_MODE" == "lan" ]]; then
    needs_avahi="true"
  fi

  if [[ "$needs_tailscale" == "false" && "$needs_avahi" == "false" ]]; then
    log_info "mode=$CONFIG_MODE tailscale=$CONFIG_TAILSCALE — no host infra needed"
    state_set_phase tailscale skipped "not required for this mode"
    return 0
  fi

  state_set_phase tailscale running

  if [[ "$needs_avahi" == "true" ]]; then
    log_step "running infra/avahi-up.sh"
    if ! ( cd "$APPLIANCE_DIR" && /bin/bash infra/avahi-up.sh ); then
      # avahi-up.sh's `apt install` failure is the only thing that can
      # actually return non-zero now — the runtime startup case warns
      # and exits 0. So this branch means apt is broken; that warrants
      # a hard fail because it'll surface elsewhere too.
      log_warn "avahi-up.sh exited non-zero — continuing (operator can rerun the script standalone later)"
    fi
  fi

  if [[ "$needs_tailscale" == "true" ]]; then
    log_step "running infra/tailscale-up.sh"
    export CONFIG_TAILSCALE_AUTHKEY
    if ! ( cd "$APPLIANCE_DIR" && /bin/bash infra/tailscale-up.sh ); then
      state_set_phase tailscale failed "tailscale-up failed"
      die "tailscale install/up failed. See $VIBE_LOG_FILE."
    fi

    # Cache the tailnet hostname so the console can render Tailscale
    # mode URLs (Cockpit at <host>.<tailnet>.ts.net:9090, etc.) without
    # placeholders. Best-effort — Tailscale state may not be readable
    # immediately after `tailscale up`. (Phase 8.5 Workstream A.)
    local _ts_host
    _ts_host="$(tailscale status --json 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    print(d["Self"]["DNSName"].rstrip("."))
except Exception:
    pass' 2>/dev/null || true)"
    if [[ -n "${_ts_host:-}" ]]; then
      state_set_config_kv tailscale_hostname "$_ts_host"
    fi
  fi

  state_set_phase tailscale ok
}

# --- Phase 4 — generate / preserve secrets in /opt/vibe/env/shared.env ---
phase_secrets() {
  log_phase_banner 4 "Generate secrets" "secrets"
  state_set_phase secrets running

  # --reset-env vs. the initialized database: postgres reads
  # POSTGRES_PASSWORD from env only at INITIAL cluster creation, so an
  # initialized data volume keeps the password it was created with —
  # rotating it in shared.env (running OR stopped cluster, either way)
  # locks the whole stack out of its own data. Earlier versions refused
  # --reset-env outright here, which made the rotation documented in
  # CREDENTIALS.txt a dead end on every real install. Instead: preserve
  # POSTGRES_PASSWORD across the reset and rotate everything else.
  # That is safe because per-app DB role passwords are realigned by
  # db-bootstrap's ALTER ROLE on this same run, and app-level secrets
  # (JWT_SECRET etc.) take effect at the next enable.
  # ENCRYPTION_KEY is preserved on the same grounds, and more so: apps
  # derive their data-at-rest keys from it (Vibe-MyBooks'
  # PLAID_ENCRYPTION_KEY, Vibe-Payroll's SECRETS_ENCRYPTION_KEY,
  # Vibe-Tax-Research's MASTER_KEY, Vibe-Calculators' KMS key), and
  # phase_apps re-renders every enabled app's env from the shared value —
  # rotating it makes every previously encrypted row undecryptable, with
  # no ALTER-ROLE-style realignment possible. Rotating it is deliberate
  # manual surgery, never a side effect of --reset-env.
  # SETTINGS_ENCRYPTION_KEY (Duplicati's settings DB — its own template
  # comment says "if lost, the settings DB is unrecoverable") and
  # DUPLICATI_PASSPHRASE (decrypts every existing backup archive) bind to
  # persistent data the same way, so they ride the same preserve.
  _pg_preserve=""
  _enc_preserve=""
  _dup_settings_preserve=""
  _dup_pass_preserve=""
  if [[ "$CONFIG_RESET_ENV" == "true" && -f "$VIBE_ENV_SHARED" ]]; then
    _enc_preserve="$(grep -m1 '^ENCRYPTION_KEY=' "$VIBE_ENV_SHARED" 2>/dev/null | cut -d= -f2- || true)"
    _dup_settings_preserve="$(grep -m1 '^SETTINGS_ENCRYPTION_KEY=' "$VIBE_ENV_SHARED" 2>/dev/null | cut -d= -f2- || true)"
    _dup_pass_preserve="$(grep -m1 '^DUPLICATI_PASSPHRASE=' "$VIBE_ENV_SHARED" 2>/dev/null | cut -d= -f2- || true)"
  fi
  if [[ "$CONFIG_RESET_ENV" == "true" && -f "${VIBE_DIR}/data/postgres/PG_VERSION" ]]; then
    _pg_preserve="$(grep -m1 '^POSTGRES_PASSWORD=' "$VIBE_ENV_SHARED" 2>/dev/null | cut -d= -f2- || true)"
    if [[ -z "$_pg_preserve" ]]; then
      state_set_phase secrets failed "reset-env blocked: current POSTGRES_PASSWORD unreadable"
      die "$(cat <<HELP
--reset-env was passed, an initialized database exists at
${VIBE_DIR}/data/postgres, but the CURRENT password could not be read
from ${VIBE_ENV_SHARED} — so the reset cannot preserve it, and rotating
blind would lock the stack out of its own data.

Pick one:

  A. Keep the data — restore a readable shared.env first (a backup was
     archived as ${VIBE_ENV_SHARED}.bak.<timestamp> on previous resets):
       ls -l ${VIBE_ENV_SHARED}*
     then re-run:  sudo /opt/vibe/appliance/bootstrap.sh --reset-env

     Or set a known password on the running cluster without typing it
     into a command line (psql prompts; nothing lands in history/logs):
       sudo docker compose -f /opt/vibe/appliance/docker-compose.yml up -d postgres
       sudo docker exec -it vibe-postgres psql -U postgres
         \password postgres
         \q
       sudo nano ${VIBE_ENV_SHARED}   # set POSTGRES_PASSWORD to the same value
     then re-run:  sudo /opt/vibe/appliance/bootstrap.sh --reset-env

  B. DESTROY the data and start clean (loses every app's data):
       sudo docker compose -f /opt/vibe/appliance/docker-compose.yml stop postgres
       sudo rm -rf ${VIBE_DIR}/data/postgres
       sudo /opt/vibe/appliance/bootstrap.sh --reset-env
HELP
)"
    fi
    log_warn "--reset-env: preserving the data-bound secrets (POSTGRES_PASSWORD, ENCRYPTION_KEY, SETTINGS_ENCRYPTION_KEY, DUPLICATI_PASSPHRASE) — the database, encrypted app data, Duplicati's settings DB and existing backup archives all keep the keys they were created with. Every other secret is rotated; per-app DB roles are realigned automatically this run."
  fi

  if ! secrets_render \
        "${APPLIANCE_DIR}/env-templates/shared.env.tmpl" \
        "$CONFIG_RESET_ENV"; then
    state_set_phase secrets failed "render failed"
    die "Could not render shared.env. See $VIBE_LOG_FILE."
  fi

  # Vibe Standby's control token lives in its own root-only file, not in
  # shared.env (every container loads that). Also moves it out of the
  # shared.env of an older install, or of a primary's copy just placed
  # here by a promote.
  secrets_standby_token_ensure

  # Put the preserved secrets back — secrets_render archived the old file
  # and regenerated every placeholder, these included. Values travel via
  # the environment (never argv, so nothing lands in `ps`), and the write
  # is temp-file + os.replace: a torn in-place write here would truncate
  # the file holding every core secret, during the one operation whose
  # audience is recovery.
  if [[ -n "${_pg_preserve:-}" || -n "${_enc_preserve:-}" || -n "${_dup_settings_preserve:-}" || -n "${_dup_pass_preserve:-}" ]]; then
    if ! _PG_PRESERVE="${_pg_preserve:-}" _ENC_PRESERVE="${_enc_preserve:-}" \
         _DUP_SETTINGS_PRESERVE="${_dup_settings_preserve:-}" _DUP_PASS_PRESERVE="${_dup_pass_preserve:-}" \
         python3 - "$VIBE_ENV_SHARED" <<'PYEOF'
import os, sys
path = sys.argv[1]
keep = {}
if os.environ.get("_PG_PRESERVE"):
    keep["POSTGRES_PASSWORD"] = os.environ["_PG_PRESERVE"]
if os.environ.get("_ENC_PRESERVE"):
    keep["ENCRYPTION_KEY"] = os.environ["_ENC_PRESERVE"]
if os.environ.get("_DUP_SETTINGS_PRESERVE"):
    keep["SETTINGS_ENCRYPTION_KEY"] = os.environ["_DUP_SETTINGS_PRESERVE"]
if os.environ.get("_DUP_PASS_PRESERVE"):
    keep["DUPLICATI_PASSPHRASE"] = os.environ["_DUP_PASS_PRESERVE"]
lines = open(path).read().splitlines()
out = []
hit = set()
for l in lines:
    key = l.split("=", 1)[0] if "=" in l else None
    if key in keep:
        out.append(key + "=" + keep[key])
        hit.add(key)
    else:
        out.append(l)
for key, val in keep.items():
    if key not in hit:
        out.append(key + "=" + val)
tmp = path + ".tmp." + str(os.getpid())
with open(tmp, "w") as f:
    f.write("\n".join(out) + "\n")
os.chmod(tmp, 0o600)
os.replace(tmp, path)
PYEOF
    then
      state_set_phase secrets failed "could not restore preserved secrets"
      die "Could not write the preserved POSTGRES_PASSWORD/ENCRYPTION_KEY back into $VIBE_ENV_SHARED." "The pre-reset file was archived as ${VIBE_ENV_SHARED}.bak.<timestamp> — restore it and re-run bootstrap."
    fi
    log_info "preserved secrets restored into shared.env" \
      keys="${_pg_preserve:+POSTGRES_PASSWORD,}${_enc_preserve:+ENCRYPTION_KEY,}${_dup_settings_preserve:+SETTINGS_ENCRYPTION_KEY,}${_dup_pass_preserve:+DUPLICATI_PASSPHRASE,}"
  fi

  # Render appliance.env — Tier 1 inline-editable settings (Phase 8.5
  # admin config surface). Operator-set values from previous runs are
  # preserved; only newly-added template keys take a default. Failure
  # here is non-fatal: the substrate file just won't exist yet, and the
  # Settings page will create it on first save.
  if ! secrets_render_appliance \
        "${APPLIANCE_DIR}/env-templates/appliance.env.tmpl" \
        "$CONFIG_RESET_ENV"; then
    log_warn "could not render appliance.env; continuing without it"
  fi

  # Hostname tag / apex ownership (--host-tag, --no-apex, --apex). Only
  # written when the flag was passed; otherwise appliance.env keeps what
  # a previous run or the console's Network settings put there. The
  # hostnames then follow in this same run: phase_caddy renders the main
  # and infra hosts, and phase_apps re-enables every enabled app — on a
  # naming change INCLUDING those whose last attempt failed (NAMING_CHANGED
  # below), since their recorded labels would otherwise keep the old names
  # claimed in Caddy and the tunnel.
  local _naming_changed="false"
  if [[ "$CONFIG_HOST_TAG_EXPLICIT" == "true" ]]; then
    if [[ "$(secrets_get_appliance HOST_TAG 2>/dev/null || true)" != "$CONFIG_HOST_TAG" ]]; then
      _naming_changed="true"
    fi
    secrets_set_kv_appliance HOST_TAG "$CONFIG_HOST_TAG"
    log_info "hostname tag persisted to appliance.env" host_tag="${CONFIG_HOST_TAG:-<none>}"
  fi
  if [[ -n "$CONFIG_APEX_OWNED" ]]; then
    secrets_set_kv_appliance APEX_DOMAIN_OWNED "$CONFIG_APEX_OWNED"
    log_info "apex ownership persisted to appliance.env" apex_domain_owned="$CONFIG_APEX_OWNED"
  fi
  NAMING_CHANGED="$_naming_changed"

  if [[ "$_naming_changed" == "true" && "$(secrets_get_appliance CLOUDFLARE_TUNNEL_ENABLED 2>/dev/null || true)" == "true" ]]; then
    log_warn "the hostname tag changed while the Cloudflare Tunnel is on — the tunnel still routes the old names until it is re-provisioned" \
      "fix:after this run finishes: sudo bash ${APPLIANCE_DIR}/infra/cloudflared-up.sh"
  fi
  # Two appliances with Namecheap DDNS would both keep updating the apex.
  if [[ -n "$(secrets_get_appliance HOST_TAG 2>/dev/null || true)" \
        && "$(secrets_get_appliance APEX_DOMAIN_OWNED 2>/dev/null || true)" != "false" \
        && "$CONFIG_MODE" == "domain" ]]; then
    log_warn "a hostname tag is set but this appliance still claims the bare domain and www — if another appliance under ${CONFIG_DOMAIN} also does, they will fight over those names" \
      "fix:on every appliance after the first: sudo bash ${APPLIANCE_DIR}/bootstrap.sh --no-apex"
  fi

  # Persist CLOUDFLARE_API_TOKEN if provided. Caddy reads it from
  # /opt/vibe/env/shared.env at runtime via env_file.
  if [[ -n "${CONFIG_CLOUDFLARE_API_TOKEN:-}" ]]; then
    secrets_set_kv CLOUDFLARE_API_TOKEN "$CONFIG_CLOUDFLARE_API_TOKEN"
    log_info "cloudflare API token persisted to shared.env"
    state_set_config_kv cloudflare_token_present "true"
  else
    state_set_config_kv cloudflare_token_present "false"
  fi

  # Persist ANTHROPIC_API_KEY into appliance.env if provided via
  # --anthropic-api-key flag. Read by Claude Code (host support tooling)
  # and by per-app AI features whose manifest declares
  # ui.appliance: "shared" on this key.
  if [[ -n "${CONFIG_ANTHROPIC_API_KEY:-}" ]]; then
    secrets_set_kv_appliance ANTHROPIC_API_KEY "$CONFIG_ANTHROPIC_API_KEY"
    log_info "anthropic API key persisted to appliance.env"
    state_set_config_kv anthropic_key_present "true"
  fi

  # Pre-seed Portainer's bcrypt-hashed admin password file. Runs after
  # secrets_render so PORTAINER_ADMIN_PASSWORD is in shared.env. Pulls
  # httpd:2.4-alpine on demand for htpasswd; idempotent across re-runs.
  # The hash file is read by Portainer at startup via
  # --admin-password-file (set in docker-compose.yml).
  secrets_seed_portainer_password "$CONFIG_RESET_ENV"

  state_set_phase secrets ok
  log_ok "shared.env populated at $VIBE_ENV_SHARED"
}

# --- Cookie policy (--lan-only-cookies / --secure-cookies) ------------
#
# Grants or revokes the operator's opt-in to non-Secure session cookies.
# Granting is refused unless the compensating control — emergency ports
# firewalled to RFC1918 + Tailscale CGNAT — is verifiably in place, so the
# flag cannot be used to wave away a check it does not actually satisfy.
#
# Revoking is never refused. Turning a weakening OFF must work from any
# state, including one where verification itself is broken.
_apply_cookie_policy() {
  local want="$1"

  if [[ "$want" != "true" ]]; then
    lan_only_cookies_record false "cli:--secure-cookies"
    log_ok "session cookies restored to Secure everywhere (--secure-cookies)"
    return 0
  fi

  local reasons
  if ! reasons="$(lan_only_cookies_verify --explain)"; then
    log_error "refusing --lan-only-cookies: the emergency ports are not verifiably restricted"
    local r
    while IFS= read -r r; do [[ -n "$r" ]] && log_error "  - $r"; done <<<"$reasons"
    log_error "  fix: sudo bash ${APPLIANCE_DIR}/lib/ufw-rules.sh, then re-run with --lan-only-cookies"
    log_error "  why: without that firewall the plain-HTTP surface is public, and dropping the Secure flag would expose session cookies to the internet"
    die "--lan-only-cookies pre-flight failed. Nothing was changed."
  fi

  lan_only_cookies_record true "cli:--lan-only-cookies"
  log_warn "session cookies will render WITHOUT the Secure flag (operator opt-in via --lan-only-cookies)" \
           scope="apps using @SESSION_SECURE@" verified="ufw + DOCKER-USER restrict ${_LOC_EMERGENCY_RANGE} to RFC1918/CGNAT"
  log_info "revoke at any time with: sudo vibe cookies --secure"
}

# --- Phase 5 — pull registry images and build local images -----------
# Two distinct sets:
#   - REGISTRY_SERVICES: pulled from upstream registries (caddy, postgres,
#                        redis, duplicati, portainer). Caddy uses the
#                        official `caddy:2-alpine` — no custom build.
#                        Operators who want DNS-01 wildcard certs opt
#                        into caddy/Dockerfile.cloudflare manually
#                        (out-of-band; not part of bootstrap).
#   - BUILD_SERVICES:    built locally from Dockerfiles in this repo
#                        (console, and vibe-standby — Node 24 + better-sqlite3).
phase_pull() {
  log_phase_banner 5 "Pull and build images" "pull"
  state_set_phase pull running

  local out
  out="$(mktemp)"

  log_step "pulling registry images (caddy, postgres, redis, duplicati, portainer, emergency-proxy)"
  if ! ( cd "$APPLIANCE_DIR" && \
         docker compose pull caddy postgres redis duplicati portainer emergency-proxy ) >"$out" 2>&1; then
    cat "$out" >>"$VIBE_LOG_FILE"
    state_set_phase pull failed "registry pull failed"
    log_error "Docker said:"
    tail -n 12 "$out" | sed 's/^/    /' >&2
    rm -f "$out"
    die "Pulling the core images failed. Nothing is half-installed; re-running is safe.
  Common causes: no internet or DNS on this server; a registry rate limit or outage (ghcr.io, docker.io); the disk is full.
  Diagnose:      df -h / && curl -sSI https://ghcr.io/v2/ | head -1
  Fix:           wait a minute, then re-run the same install command
  Full log:      $VIBE_LOG_FILE"
  fi
  cat "$out" >>"$VIBE_LOG_FILE"

  # Both images are built on this server. The first build takes a few
  # minutes on a small server (later runs reuse the cached layers), so say
  # so instead of leaving the screen silent.
  log_step "building the console and Vibe Standby images (first time: several minutes on a small server)"
  if ! ( cd "$APPLIANCE_DIR" && \
         docker compose build console standby ) >"$out" 2>&1; then
    cat "$out" >>"$VIBE_LOG_FILE"
    state_set_phase pull failed "image build failed"
    log_error "Docker said:"
    tail -n 12 "$out" | sed 's/^/    /' >&2
    rm -f "$out"
    die "Building the console or Vibe Standby image failed. Re-running is safe.
  Common causes: no internet (the build downloads packages); the disk is full; too little memory on a 1 GB server.
  Diagnose:      df -h / && free -m
  Fix:           free disk space or memory, then re-run the same install command
  Full log:      $VIBE_LOG_FILE"
  fi
  cat "$out" >>"$VIBE_LOG_FILE"
  rm -f "$out"

  state_set_phase pull ok
  log_ok "core images ready"
}

# --- Phase 6 — render Caddyfile from template + mode snippet ----------
# Also renders the emergency-proxy haproxy.cfg (Phase 8.5 Workstream D)
# and applies UFW rules. Both are non-fatal here: the HAProxy config is
# regenerated on every app enable/disable anyway, and UFW is optional —
# absence of either should not block bringing up the core stack.
phase_caddy() {
  log_phase_banner 6 "Render Caddyfile" "caddy"
  state_set_phase caddy running
  if ! render_caddyfile; then
    state_set_phase caddy failed "render failed"
    die "Caddyfile render failed. See $VIBE_LOG_FILE."
  fi

  # Emergency-proxy haproxy.cfg + 503.http (Phase 8.5 Workstream D).
  # Idempotent; renders a stats-only config when no apps are enabled.
  if ! render_haproxy; then
    log_warn "haproxy.cfg render failed; emergency proxy will not be configured. See $VIBE_LOG_FILE."
  fi

  # UFW: turned on once by default (SSH allowed first), then the rules for
  # emergency-access ports, the standby peer port and Cockpit :9090.
  # --no-firewall opts out; --firewall forces it on. Never fatal.
  case "$CONFIG_FIREWALL" in
    off) state_set_config_kv firewall "off" || true ;;
    on)  state_set_config_kv firewall "" || true ;;
  esac
  local ufw_enable="auto"
  [[ "$CONFIG_FIREWALL" == "on" ]] && ufw_enable="force"
  VIBE_UFW_ENABLE="$ufw_enable" apply_ufw_rules || log_warn "ufw rule application returned non-zero; check $VIBE_LOG_FILE"

  # Host bind address for Caddy's :80 / :443. Domain + LAN modes bind
  # all interfaces (0.0.0.0) — domain needs :80 reachable from the
  # public internet for HTTP-01 ACME challenges, LAN needs it for
  # office-network access. Tailscale mode pins to 127.0.0.1 because
  # `tailscale serve` on the host already proxies tailnet HTTPS into
  # localhost; exposing :80 on the droplet's public IP serves the
  # appliance to anyone who scans the IP, which contradicts the
  # privacy posture operators expect from tailscale mode.
  _write_compose_env_file
  state_set_phase caddy ok
}

# Write /opt/vibe/appliance/.env so docker compose's variable
# substitution in docker-compose.yml's ports directive resolves to the
# right host bind address for the current mode. Auto-loaded by every
# `docker compose ...` invocation against that compose file (the
# console's enable-app.sh, update.sh, and this script's own
# phase_core_up all benefit).
#
# Behaviour:
#   tailscale → 127.0.0.1  (loopback only; tailscaled proxies in)
#   lan       → 0.0.0.0    (LAN reachable)
#   domain    → 0.0.0.0    (HTTP-01 needs public :80)
#
# Backward compat: an existing install whose .env is missing keeps the
# 0.0.0.0 default from docker-compose.yml's `${HOST_BIND_HTTP:-0.0.0.0}`
# fallback. Operators who switch modes via the console settings page
# trigger the same write through console/server.js's
# network-mode-switch handler.
_write_compose_env_file() {
  local bind="0.0.0.0"
  if [[ "$CONFIG_MODE" == "tailscale" ]]; then
    bind="127.0.0.1"
  fi
  local env_path="${APPLIANCE_DIR}/.env"
  log_step "writing compose .env" host_bind="$bind" mode="$CONFIG_MODE"
  cat >"$env_path" <<EOF
# Generated by lib/bootstrap.sh phase_caddy. Do not hand-edit; rerun
# bootstrap or trigger a mode switch from the admin Settings page.
HOST_BIND_HTTP=${bind}
HOST_BIND_HTTPS=${bind}
EOF
  chmod 644 "$env_path"
}

# --- Phase 7 — docker compose up + health-check console ---------------
phase_core_up() {
  log_phase_banner 7 "Bring up core stack" "core"
  state_set_phase core running

  # `--build` forces a console rebuild when its source changed. phase_pull
  # already built once, but two paths can skip it:
  #   - operator runs bootstrap.sh after a `git pull` and the console
  #     image they have locally is stale relative to console/Dockerfile's
  #     COPY layer inputs (console/server.js, console/ui/*, etc.)
  #   - bootstrap is re-invoked from a state where phase_pull is marked
  #     "ok" and is skipped
  # Without --build here, a `git pull && bootstrap.sh` cycle would leave
  # the console serving the previously-baked source — the bug the
  # operator hit before this fix landed, where /admin showed the old
  # card layout no matter how many times they restarted.
  log_step "docker compose up -d (rebuilds console if source changed)"
  if ! ( cd "$APPLIANCE_DIR" && \
         docker compose up -d --build ) >>"$VIBE_LOG_FILE" 2>&1; then
    state_set_phase core failed "compose up failed"
    log_step "dumping recent compose logs"
    ( cd "$APPLIANCE_DIR" && docker compose logs --tail=50 ) 2>&1 \
      | tee -a "$VIBE_LOG_FILE" >&2 || true
    die "Failed to bring up core stack. Inspect logs above and re-run."
  fi

  # `compose up` starts every core service, Redis included. A standby
  # must not run Redis (queued jobs would run against copied data) or the
  # tunnel. Stopped here, before the health wait, so that a console that
  # is slow to come up does not leave them running; `unless-stopped`
  # then keeps them down.
  if state_standby_mode; then
    docker stop -t 10 vibe-redis >>"$VIBE_LOG_FILE" 2>&1 || true
    docker stop -t 5 vibe-cloudflared >>"$VIBE_LOG_FILE" 2>&1 || true
    log_info "standby mode: Redis and the tunnel are kept stopped"
  fi

  log_step "waiting for console healthcheck (timeout 90s)"
  local deadline=$(( $(date +%s) + 90 ))
  while (( $(date +%s) < deadline )); do
    local health
    health="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{end}}' \
      vibe-console 2>/dev/null || true)"
    if [[ "$health" == "healthy" ]]; then
      log_ok "console healthy"
      _check_core_image_drift
      state_set_phase core ok
      return 0
    fi
    sleep 2
  done

  state_set_phase core failed "console health timeout"
  log_error "console did not become healthy within 90s"
  log_step "last 50 lines of console logs"
  ( cd "$APPLIANCE_DIR" && docker compose logs --tail=50 console ) 2>&1 \
    | tee -a "$VIBE_LOG_FILE" >&2 || true
  die "Console health-check timed out. Inspect logs above and re-run."
}

# Verify each core service's running container is on the same image
# the compose file currently declares. Catches the upgrade scenario
# where docker-compose.yml's image: line changed (e.g. postgres bumped
# from `postgres:16-alpine` to `paradedb/paradedb:0.23.2-pg16`) but
# `docker compose up -d` decided not to recreate the container —
# leaving the host on stale infrastructure under what looks like a
# fresh bootstrap. We saw exactly this scenario during the ParadeDB
# rollout: the compose file changed on disk, postgres stayed alpine,
# vibe-tax-research's CREATE EXTENSION crashloop'd despite "everything
# pulled." Surfaced as WARN (not fail) with the recovery command —
# apps that don't depend on the new image keep working, the operator
# decides whether to force-recreate.
_check_core_image_drift() {
  log_step "verifying core container images match docker-compose.yml"

  # Note: don't use `python3 - <<EOF` here. The heredoc would clobber
  # python's stdin (replacing the pipe from `docker compose config`),
  # python would read the heredoc as its script, and json.load(stdin)
  # would crash on empty input — leaking a Python traceback to the
  # operator's terminal. Pass the script via -c instead so stdin stays
  # connected to the JSON pipe.
  local config_json triples
  config_json="$(cd "$APPLIANCE_DIR" && docker compose config --format json 2>/dev/null || true)"
  if [[ -z "$config_json" ]]; then
    log_warn "could not read docker-compose.yml services; skipping image-drift check"
    return 0
  fi

  triples="$(printf '%s' "$config_json" | python3 -c '
import json, sys
cfg = json.load(sys.stdin)
for name, svc in cfg.get("services", {}).items():
    img = svc.get("image") or ""
    cname = svc.get("container_name") or ""
    if img and cname:
        print(f"{name}\t{img}\t{cname}")
' 2>/dev/null || true)"

  if [[ -z "$triples" ]]; then
    log_warn "could not parse docker-compose.yml services; skipping image-drift check"
    return 0
  fi

  local drift=0
  while IFS=$'\t' read -r svc declared_image container_name; do
    [[ -z "$svc" ]] && continue
    local running_image
    running_image="$(docker inspect "$container_name" --format '{{.Config.Image}}' 2>/dev/null || true)"
    # Container not running yet → not drift, just race during first
    # boot; phase_core_up will re-pole until console is healthy and
    # will catch any actual failures via that path.
    [[ -z "$running_image" ]] && continue
    if [[ "$running_image" != "$declared_image" ]]; then
      log_warn "image drift: $container_name is running '$running_image' but compose declares '$declared_image'"
      log_warn "             fix: sudo docker compose -f $APPLIANCE_DIR/docker-compose.yml up -d --force-recreate $svc"
      ((drift++)) || true
    fi
  done <<<"$triples"

  if (( drift == 0 )); then
    log_ok "core container images match docker-compose.yml"
  fi
}

# --- Phase 7+ — install host-side infra (Cockpit) --------------------
# Duplicati and Portainer come up as part of the core compose stack in
# phase_core_up. Cockpit is a host install (not a container — see
# PLAN.md §11) and is wired here. Failures don't abort: the credentials
# banner still prints so the operator can investigate.
phase_infra() {
  log_set_phase "infra"

  # Automatic security patches for the host OS. Deliberately BEFORE the
  # cockpit gate: --no-cockpit opts out of a host admin UI, not out of
  # security updates. Non-fatal, like everything in this phase.
  log_step "enabling automatic security updates (unattended-upgrades)"
  if ! ( cd "$APPLIANCE_DIR" && /bin/bash infra/unattended-upgrades-setup.sh ); then
    log_warn "unattended-upgrades setup failed; automatic security patches are OFF" \
      "fix:sudo bash /opt/vibe/appliance/infra/unattended-upgrades-setup.sh"
  fi

  # Host-action runner: the bridge that lets console buttons run
  # allowlisted host-side scripts (Sentinel module enable/disable and
  # the unattended first install). Also before the cockpit gate — it is
  # core UX, not admin tooling.
  log_step "installing the host-action runner"
  if ! ( cd "$APPLIANCE_DIR" && /bin/bash infra/host-runner-install.sh ); then
    log_warn "host-runner install failed; Sentinel actions from the console will queue but never run" \
      "fix:sudo bash /opt/vibe/appliance/infra/host-runner-install.sh"
  fi

  # Vibe Standby boot hold: keeps a paired primary's apps stopped across
  # a reboot until the role record has been read. Does nothing on a box
  # that is not a paired primary.
  log_step "installing the Vibe Standby boot-hold units"
  if ! ( cd "$APPLIANCE_DIR" && /bin/bash infra/standby-boot-hold-install.sh ); then
    log_warn "Vibe Standby boot-hold install failed; a replaced primary would start its apps at boot until the Standby service stops them" \
      "fix:sudo bash /opt/vibe/appliance/infra/standby-boot-hold-install.sh"
  fi

  if [[ "$CONFIG_COCKPIT" != "true" ]]; then
    log_info "skipping cockpit install (--no-cockpit)"
    return 0
  fi

  log_step "installing cockpit on host"
  export COCKPIT_DOMAIN="$CONFIG_DOMAIN"
  # LAN-mode operators reach Cockpit at https://<host_ip>:9090; pass
  # the cached IP through so cockpit_configure adds it to Origins
  # (without it, Cockpit's WebSocket upgrade is rejected after TLS
  # handshake completes — operator gets a blank page).
  export COCKPIT_HOST_IP="${_host_ip:-}"
  # Cockpit's public hostname — cockpit.<domain> unless the operator set
  # a HOST_TAG, INFRA_SUBDOMAIN_COCKPIT or a main host label of their own
  # (<label>-cockpit). Empty outside domain mode.
  COCKPIT_HOST="$(python3 "$APPLIANCE_DIR/lib/vibe_hosts.py" get cockpit-host 2>/dev/null || true)"
  export COCKPIT_HOST
  if ! ( cd "$APPLIANCE_DIR" && /bin/bash infra/cockpit-install.sh ); then
    log_warn "cockpit install failed; continuing without it"
    return 0
  fi
  log_ok "cockpit installed"
}

# --- Phase 7+ — install Claude Code on the host (opt-in) -------------
# Phase 8.5 Workstream B. Adds Node 24 (LTS) + @anthropic-ai/claude-code for
# operator-driven troubleshooting via SSH / Cockpit Terminal. Skipped
# unless the operator passes --with-claude-code. Failure here is
# non-fatal — the appliance core works without it.
phase_claude_code() {
  log_set_phase "claude-code"

  if [[ "$CONFIG_CLAUDE_CODE" != "true" ]]; then
    log_info "skipping claude-code install (use --with-claude-code to enable)"
    state_set_config_kv claude_code "false"
    return 0
  fi

  log_step "installing claude-code on host"
  if ! ( cd "$APPLIANCE_DIR" && /bin/bash infra/claude-code-install.sh ); then
    log_warn "claude-code install failed; continuing without it. Re-run: sudo bash infra/claude-code-install.sh"
    state_set_config_kv claude_code "failed"
    return 0
  fi
  state_set_config_kv claude_code "true"
  log_ok "claude-code installed"
}

# --- Phase 7+ — re-enable apps from state.json -----------------------
# Runs after the core stack is healthy. On a fresh install this is a
# no-op (no apps marked enabled yet). On a re-run after reboot, or when
# the operator has toggled apps via the console between bootstraps, it
# brings every state.apps.<slug>.enabled=true app back online.
#
# Failures here do NOT abort bootstrap — the core stack and console
# admin URL still need to come up so the operator can investigate.
# Re-enable apps side by side, one dependency level at a time (a promote:
# the firm is down, and one app's health wait must not hold up the next).
# Each app still runs in its own subshell with the same failure handling
# as the one-at-a-time loop. Input: "<level> TAB <slug>" lines, level order.
_enable_apps_by_level() {
  # At most this many at once: every app starting together on a small box
  # can push one past its health timeout, which marks it failed.
  local lines="$1" lvl slug cur="" pids=() names=() max="${VIBE_PARALLEL_APPS_MAX:-3}"
  _finish_oldest() {
    if wait "${pids[0]}"; then
      log_ok "app re-enabled" slug="${names[0]}"
    else
      _state_app_set "${names[0]}" status failed
      log_warn "app re-enable failed; marked status=failed in state — see ${VIBE_LOG_DIR}/bootstrap.log" slug="${names[0]}"
    fi
    pids=("${pids[@]:1}"); names=("${names[@]:1}")
  }
  _finish_level() { while (( ${#pids[@]} )); do _finish_oldest; done; }
  while IFS=$'\t' read -r lvl slug; do
    [[ -n "$slug" ]] || continue
    if [[ -n "$cur" && "$lvl" != "$cur" ]]; then _finish_level; fi
    while (( ${#pids[@]} >= max )); do _finish_oldest; done
    cur="$lvl"
    ( enable_app "$slug" </dev/null ) &
    pids+=("$!"); names+=("$slug")
  done <<<"$lines"
  _finish_level
}

# _retire_removed_apps
#   An app listed in lib/retired-apps.txt whose manifest is gone, but which
#   state.json still marks enabled, is marked disabled (enabled=false,
#   status=stopped, retired=<note>), and its slug is dropped from
#   CLOUDFLARE_TUNNEL_PUBLISH. Without this, every bootstrap, doctor run and
#   Standby drill/promote keeps trying to run an app the appliance no longer
#   ships, and a tunnel re-provision fails on the unknown slug. Its Vibe Auth
#   registration is dropped later, once Vibe Auth is up
#   (_retire_unregister_identity). Data, env file and database are kept.
#   Idempotent: a second run finds nothing enabled to retire.
#   Reverse: the self-update rollback command (lib/self-update.sh,
#   rollback_cmd) re-enables every app carrying a "retired" note after the
#   older release's bootstrap, since that older bootstrap does not have this
#   step. And if a later release ships the app again, this step re-enables
#   it (a "retired" note whose manifest exists again). Its tunnel publishing
#   is not restored: tick it again in the Cloudflare Tunnel wizard.
_retire_removed_apps() {
  local list="${APPLIANCE_DIR}/lib/retired-apps.txt"
  [[ -f "$list" && -f "$VIBE_STATE_FILE" ]] || return 0
  local out
  out="$(python3 - "$VIBE_STATE_FILE" "$list" "${APPLIANCE_DIR}/console/manifests" "${VIBE_ENV_APPLIANCE:-${VIBE_DIR:-/opt/vibe}/env/appliance.env}" <<'PYEOF'
import json, sys, os, datetime, fcntl
path, list_path, manifests_dir, appliance_env = sys.argv[1:5]
def shipped(slug):
    return os.path.exists(os.path.join(manifests_dir, slug + ".json"))
notes = {}
with open(list_path) as f:
    for line in f:
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        parts = line.split(None, 1)   # slug, then any whitespace, then the note
        notes[parts[0]] = (parts[1].strip() if len(parts) > 1 else "") or "removed from the appliance"
_lk = open(path + ".lock", "w")
fcntl.flock(_lk.fileno(), fcntl.LOCK_EX)
try:
    with open(path) as f:
        s = json.load(f)
except ValueError as e:
    print("state.json is MALFORMED (%s) - not retiring removed apps this run." % e, file=sys.stderr)
    sys.exit(0)
apps = s.get("apps") or {}
now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
changed = False
for slug, note in notes.items():
    e = apps.get(slug)
    if not isinstance(e, dict) or not e.get("enabled") or shipped(slug):
        continue  # never retire an app that still has a manifest
    e.update(enabled=False, status="stopped", retired=note, updatedAt=now)
    print("retired\x1f" + slug)
    changed = True
# Rolled back to a release that ships it again: undo the retire.
for slug, e in apps.items():
    if isinstance(e, dict) and e.get("retired") and shipped(slug):
        e.pop("retired", None)
        e.update(enabled=True, status="stopped", updatedAt=now)
        print("restored\x1f" + slug)
        changed = True
if changed:
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(s, f, indent=2, sort_keys=True)
        f.write("\n")
    os.replace(tmp, path)
# The tunnel's publish list must not name an app that is gone.
try:
    with open(appliance_env) as f:
        for line in f:
            if line.startswith("CLOUDFLARE_TUNNEL_PUBLISH="):
                cur = line.split("=", 1)[1].strip().strip("'\"")
                items = [x.strip() for x in cur.split(",") if x.strip()]
                keep = [x for x in items if not (x in notes and not shipped(x))]
                if keep != items:
                    print("publish\x1f" + ",".join(keep) + "\x1f" + ",".join(x for x in items if x not in keep))
except OSError:
    pass
PYEOF
)" || return 0
  local kind slug rest
  # Fields are split on the ASCII unit separator, not TAB: bash merges
  # consecutive TABs (whitespace IFS), so an empty "keep" list would shift
  # the removed slugs into `slug`. Same fix as lib/host-runner.sh.
  while IFS=$'\x1f' read -r kind slug rest; do
    case "$kind" in
      retired)
        RETIRED_SLUGS+=("$slug")
        log_warn "app $slug is no longer part of the appliance — marked disabled and its containers removed; its data, settings and database are kept" \
          slug="$slug" \
          hint="Nothing was deleted: its data in ${VIBE_DIR:-/opt/vibe}/data/apps/${slug}, its settings in ${VIBE_DIR:-/opt/vibe}/env/${slug}.env and its database are kept. Export anything you need from them, or ask your support contact before removing them."
        ;;
      restored)
        log_info "app $slug is shipped again (rollback?) — re-enabling it" slug="$slug"
        ;;
      publish)
        # slug holds the new list here, rest the slugs taken out.
        secrets_set_kv_appliance CLOUDFLARE_TUNNEL_PUBLISH "$slug" \
          && log_warn "the Cloudflare Tunnel no longer publishes ${rest} (no longer part of the appliance)" \
               hint="If no app is left to publish, the next tunnel re-provision stops and asks you to pick apps: Configuration → Network → Cloudflare Tunnel." \
          || log_warn "could not take ${rest} out of CLOUDFLARE_TUNNEL_PUBLISH; edit ${VIBE_ENV_APPLIANCE:-/opt/vibe/env/appliance.env} by hand"
        ;;
    esac
  done <<<"$out"
}

# _retire_unregister_identity
#   Drops the Vibe Auth registration of every app retired this run. Runs
#   after the re-enable, when Vibe Auth (if enabled) is up. Never fatal.
_retire_unregister_identity() {
  local slug
  [[ -f "${APPLIANCE_DIR}/lib/identity.sh" ]] || return 0
  for slug in "${RETIRED_SLUGS[@]}"; do
    bash "${APPLIANCE_DIR}/lib/identity.sh" unregister "$slug" >/dev/null 2>&1 \
      || log_warn "could not drop the Vibe Auth registration of retired app $slug; it is harmless, or remove it with: sudo vibe identity unregister $slug"
  done
}

phase_apps() {
  log_set_phase "apps"

  # A box in standby mode (Vibe Standby) holds a copy of the firm's data
  # and must not run apps against it. Its state.json may still list apps
  # as enabled (a former primary that rejoined), so skip the re-enable
  # entirely rather than trusting that list. Promote clears the mode
  # before it runs bootstrap.
  if state_standby_mode; then
    log_info "this box is a standby — apps are not re-enabled (promote from the Standby panel to make it live)"
    return 0
  fi

  # Apps the appliance no longer ships (lib/retired-apps.txt) stop being
  # "enabled" before the re-enable below, which would otherwise warn about
  # their missing manifest on every run.
  RETIRED_SLUGS=()
  _retire_removed_apps

  # Re-enable apps the operator marked enabled. Skip ones with
  # status=failed: those failed before, would fail again on the same
  # bug, and would just waste 2 minutes of health-check timeout per
  # bootstrap. Operator must click Enable in admin (or run
  # `vibe enable <slug>`) to retry — that path resets status to
  # `enabling` and runs a fresh attempt with up-to-date manifests.
  # Order matters: state.json's writers sort keys alphabetically, and
  # iterating that order re-enables 'vibe-1040' before its requiredApps
  # dependency 'vibe-ai-router' — 1040's preflight then probes a router
  # that hasn't come back yet and dies. Emit dependency-ordered slugs
  # instead (requiredApps within the enabled set first; alphabetical
  # tiebreak; a manifest cycle falls back to alphabetical rather than
  # hanging).
  local slugs
  # A promote (VIBE_PARALLEL_APPS=1, set by the standby's place step) gets
  # "<level> TAB <slug>" lines instead: apps on one level have no dependency
  # on each other and are re-enabled side by side.
  slugs="$(python3 - "$VIBE_STATE_FILE" "${APPLIANCE_DIR}/console/manifests" "${NAMING_CHANGED:-false}" "${VIBE_PARALLEL_APPS:-0}" <<'PYEOF' || true
import json, os, sys
state_path, manifests_dir, naming_changed = sys.argv[1:4]
with_levels = len(sys.argv) > 4 and sys.argv[4] == "1"
try:
    with open(state_path) as f:
        s = json.load(f)
except Exception:
    sys.exit(0)
enabled = []
for slug, e in (s.get("apps", {}) or {}).items():
    if not e.get("enabled"):
        continue
    # Skip apps whose last attempt failed — operator decides when to retry.
    # EXCEPT when this run changed the hostname tag or apex ownership: a
    # failed app is still enabled, so Caddy and the tunnel still serve it
    # at the labels recorded in state, and only a re-enable re-renders
    # those. Skipping it would leave the OLD names claimed — the very
    # collision --host-tag was passed to end.
    if e.get("status") == "failed" and naming_changed != "true":
        continue
    enabled.append(slug)
# Units another orchestrator installs share the state.apps namespace
# (lib/sentinel-module.sh writes there) but are NOT ours to enable —
# enable_app refuses them by design, and marking them failed here would
# paint a red badge on a module that is healthy under its own installer.
own = []
deps = {}
for slug in enabled:
    try:
        with open(os.path.join(manifests_dir, slug + ".json")) as f:
            m = json.load(f)
    except Exception as e:
        # Fail CLOSED: defaulting an unreadable manifest to "appliance"
        # would feed a Sentinel module to enable_app (which refuses) and
        # stamp a healthy installer-managed module failed. Skip it this
        # run and say so; the next bootstrap retries.
        print("bootstrap: cannot read manifest for enabled app %s (%s) - skipping its re-enable this run" % (slug, e), file=sys.stderr)
        continue
    if (m.get("runtime") or "appliance") != "appliance":
        continue
    own.append(slug)
# Capability edges (Vibe Auth): an app that `requires: ["identity"]` boots
# after every enabled app that `provides: ["identity"]`. Soft — the
# consumer still boots when no provider is enabled (D11).
providers = {}
manifests = {}
for slug in own:
    try:
        with open(os.path.join(manifests_dir, slug + ".json")) as f:
            manifests[slug] = json.load(f)
    except Exception:
        manifests[slug] = {}
    for cap in (manifests[slug].get("provides") or []):
        providers.setdefault(cap, []).append(slug)
for slug in own:
    m = manifests.get(slug) or {}
    hard = [d for d in (m.get("requiredApps") or []) if d in own]
    soft = [p for cap in (m.get("requires") or []) for p in providers.get(cap, []) if p != slug]
    deps[slug] = sorted(set(hard + soft))
enabled = own
emitted, remaining = [], sorted(enabled)
while remaining:
    progressed = False
    for slug in list(remaining):
        if all(d in emitted for d in deps[slug]):
            emitted.append(slug)
            remaining.remove(slug)
            progressed = True
    if not progressed:
        emitted.extend(remaining)  # dependency cycle: alphabetical fallback
        break
level = {}
for slug in emitted:
    # A dependency not yet placed (a cycle) puts this app one level after
    # everything placed so far: such apps run one at a time, as before.
    if all(d in level for d in deps[slug]):
        level[slug] = 1 + max([level[d] for d in deps[slug]] or [-1])
    else:
        level[slug] = 1 + max(list(level.values()) or [-1])
for slug in emitted:
    print("%d\t%s" % (level[slug], slug) if with_levels else slug)
PYEOF
)"

  if [[ -z "$slugs" ]]; then
    log_info "no apps marked enabled — skipping app re-enable step"
    # A just-retired app was the last one enabled: its containers still need
    # the sweep that normally runs after the re-enable below.
    if (( ${#RETIRED_SLUGS[@]} )); then
      _retire_unregister_identity
      prune_orphans || log_warn "orphan sweep failed; run: sudo vibe prune-orphans --dry-run"
    fi
    return 0
  fi

  log_step "re-enabling apps from state.json"

  local slug
  if [[ "${VIBE_PARALLEL_APPS:-0}" == "1" ]]; then
    _enable_apps_by_level "$slugs"
  else
  while IFS= read -r slug; do
    [[ -z "$slug" ]] && continue
    # Subshell isolation: `enable_app` calls `die` (which `exit 1`s the
    # process) on every error path. Without this subshell, a failed
    # re-enable would terminate the bootstrap entirely rather than
    # falling through to the warn-and-continue branch below.
    # </dev/null: enable_app's db-bootstrap runs `docker exec -i`, which
    # drains inherited stdin — the rest of this loop's slug list.
    if ( enable_app "$slug" </dev/null ); then
      log_ok "app re-enabled" slug="$slug"
    else
      # Preflight failures die before enable_app's own _state_app_set
      # runs, leaving stale enabled=true / status=running from before the
      # reboot — a green badge on an app that is actually down. Set only
      # the status: enable_app's later failure paths record a SPECIFIC
      # error ("db bootstrap failed", "health check timeout") that a
      # generic message here would clobber.
      _state_app_set "$slug" status failed
      log_warn "app re-enable failed; marked status=failed in state — see ${VIBE_LOG_DIR}/bootstrap.log" slug="$slug"
    fi
  done <<<"$slugs"
  fi

  # Every app is up: now the leftovers are knowable. Each per-app compose call
  # above saw the other apps as "orphan containers" (all apps share the project
  # `vibe`) and said so; that warning is noise. This sweep compares the whole
  # project against core + EVERY enabled app, so what it removes is a real
  # leftover: a disabled app whose containers survived, or a service an update
  # renamed or dropped. Never fatal.
  (( ${#RETIRED_SLUGS[@]} )) && _retire_unregister_identity
  log_step "removing orphan containers left by earlier installs"
  prune_orphans || log_warn "orphan sweep failed; run: sudo vibe prune-orphans --dry-run"
}

# --- Phase 8 — write CREDENTIALS.txt and print the success banner ----
phase_credentials() {
  log_phase_banner 8 "Print credentials" "credentials"
  state_set_phase credentials running

  local server_url
  server_url="$(_resolve_server_url)"

  if ! secrets_write_credentials "$server_url"; then
    state_set_phase credentials failed "credentials write failed"
    die "Could not write $VIBE_CREDS_FILE. See $VIBE_LOG_FILE."
  fi

  state_set_phase credentials ok

  printf '\n%s================================================================%s\n' \
    "$_C_GREEN" "$_C_RESET" >&2
  printf '%s Vibe Appliance is up.%s\n' "${_C_BOLD}${_C_GREEN}" "$_C_RESET" >&2
  printf '%s================================================================%s\n' \
    "$_C_GREEN" "$_C_RESET" >&2
  if [[ -r "$VIBE_CREDS_FILE" ]]; then
    cat "$VIBE_CREDS_FILE" >&2
  else
    printf '\n  %s exists but is mode 600 root-owned; cat it with sudo to view.\n' \
      "$VIBE_CREDS_FILE" >&2
  fi
}

# Reconcile state.apps entries stuck at `status=enabling` from a
# previous interrupted bootstrap. Anything older than 5 minutes is
# treated as abandoned (a real in-flight enable would have updated
# the `at` timestamp by now). Demoted to status=failed so the admin
# badge stops showing in-progress work that isn't running.
_state_reconcile_abandoned() {
  python3 - "$VIBE_STATE_FILE" <<'PYEOF'
import json, sys, os, datetime, fcntl
path = sys.argv[1]
if not os.path.exists(path):
    sys.exit(0)
_lk = open(path + ".lock", "w")
fcntl.flock(_lk.fileno(), fcntl.LOCK_EX)
try:
    with open(path) as f:
        s = json.load(f)
except (FileNotFoundError, ValueError):
    sys.exit(0)
now = datetime.datetime.now(datetime.timezone.utc)
threshold = datetime.timedelta(minutes=5)
changed = False
demoted = []
for slug, entry in (s.get("apps", {}) or {}).items():
    if entry.get("status") not in ("enabling", "stopping", "updating"):
        continue
    at = entry.get("at")
    if not at:
        continue
    try:
        at_dt = datetime.datetime.fromisoformat(at.replace("Z", "+00:00"))
    except Exception:
        continue
    if (now - at_dt) > threshold:
        prior = entry.get("status")
        entry["status"] = "failed"
        entry["error"] = f"abandoned (interrupted {prior!r} from prior run)"
        entry["at"] = now.strftime("%Y-%m-%dT%H:%M:%SZ")
        demoted.append(slug)
        changed = True
if changed:
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(s, f, indent=2, sort_keys=True)
        f.write("\n")
    os.replace(tmp, path)
    print(f"reconciled {len(demoted)} abandoned app(s): {', '.join(demoted)}", file=sys.stderr)
PYEOF
}

# Install /usr/local/bin/vibe → APPLIANCE_DIR/bin/vibe. Idempotent.
_install_vibe_cli() {
  local target="${APPLIANCE_DIR}/bin/vibe"
  local link="/usr/local/bin/vibe"

  [[ -x "$target" ]] || { log_warn "bin/vibe not executable; skipping CLI install"; return 0; }

  if [[ -L "$link" ]]; then
    local current
    current="$(readlink "$link" 2>/dev/null || true)"
    if [[ "$current" == "$target" ]]; then
      return 0
    fi
    rm -f "$link"
  elif [[ -e "$link" ]]; then
    log_warn "$link exists and is not a symlink; refusing to overwrite"
    return 0
  fi

  ln -s "$target" "$link"
  log_info "installed CLI shim" link="$link" target="$target"
}

# Best-effort public-URL detection. Used only for the printed banner;
# nothing in the appliance itself depends on the result.
_resolve_server_url() {
  if [[ "$CONFIG_MODE" == "domain" && -n "$CONFIG_DOMAIN" ]]; then
    # The main host as lib/vibe_hosts.py resolves it (HOST_TAG applied).
    local main_url=""
    main_url="$(python3 "$APPLIANCE_DIR/lib/vibe_hosts.py" get main-url 2>/dev/null || true)"
    if [[ -n "$main_url" ]]; then
      printf '%s' "$main_url"
    else
      printf 'https://%s.%s' "${CONFIG_TUNNEL_SUBDOMAIN:-vibe}" "$CONFIG_DOMAIN"
    fi
    return 0
  fi

  local ip=""

  # Try cloud metadata services (best-effort, 2s timeout each).
  ip="$(curl -fsS --max-time 2 \
        http://169.254.169.254/metadata/v1/interfaces/public/0/ipv4/address \
        2>/dev/null || true)"               # DigitalOcean
  if [[ -z "$ip" ]]; then
    ip="$(curl -fsS --max-time 2 \
          http://169.254.169.254/latest/meta-data/public-ipv4 \
          2>/dev/null || true)"             # AWS
  fi

  # Fallback: first non-loopback, non-docker-bridge IPv4 the kernel knows
  # about. _host_lan_ip filters out 172.x.x.x docker bridges that
  # `hostname -I` is happy to return first when Docker's interfaces come
  # up before the physical NIC.
  if [[ -z "$ip" ]]; then
    ip="$(_host_lan_ip)"
  fi

  if [[ -n "$ip" && "$ip" =~ ^[0-9.]+$ ]]; then
    printf 'http://%s' "$ip"
  else
    printf 'http://<your-server-ip>'
  fi
}

# ----------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------

main() {
  parse_flags "$@"

  # If we're running via curl|bash, bootstrap git, clone, and re-exec.
  # The re-exec sets VIBE_APPLIANCE_REEXECED=1 so we don't loop.
  if _running_from_pipe; then
    [[ "${VIBE_APPLIANCE_REEXECED:-}" == "1" ]] && \
      _pre_die "self-clone fallback re-entered after re-exec — refusing to loop"
    _self_clone_and_exec "$@"
  fi

  # python3 is a hard dependency for state.sh. It ships in the
  # python3-minimal essential package on Ubuntu Server, so a missing
  # python3 means something unusual is going on (custom image, manually
  # purged, etc.). Catch it before state writes silently fail.
  if ! command -v python3 >/dev/null 2>&1; then
    _pre_die "python3 is not installed. This is unusual on Ubuntu — install with: sudo apt-get install -y python3"
  fi

  # Resolve APPLIANCE_DIR from the running script's location.
  local script_path
  script_path="$(readlink -f "${BASH_SOURCE[0]}")"
  APPLIANCE_DIR="$(dirname "$script_path")"
  export APPLIANCE_DIR

  # A git checkout on the release channel becomes a release install here
  # (and re-execs). Interrupted swaps are converged by the updaters that
  # own them (self-update, standby follow-version, `release-channel.sh
  # recover`), under their own locks — not here, where a concurrent
  # update's half-downloaded tree would look abandoned.
  _maybe_convert_git_checkout "$@"

  # Source library files. These live alongside this script.
  local lib="${APPLIANCE_DIR}/lib"
  for f in log.sh compose-files.sh state.sh lan-only-cookies.sh preflight.sh secrets.sh render-caddyfile.sh \
           render-haproxy.sh ufw-rules.sh \
           health-probe.sh db-bootstrap.sh enable-app.sh disable-app.sh prune-orphans.sh; do
    if [[ ! -f "${lib}/${f}" ]]; then
      _pre_die "missing ${lib}/${f}. Is this a complete clone of the Vibe-Appliance repo?"
    fi
    # shellcheck source=/dev/null
    . "${lib}/${f}"
  done
  # Python helpers the sourced scripts call (not sourced themselves). A
  # partial checkout without them fails deep inside phase_caddy with a
  # hint about manifests and state.json — the wrong trail entirely.
  for f in vibe_hosts.py cf_guard.py ghcr_access.py; do
    if [[ ! -f "${lib}/${f}" ]]; then
      _pre_die "missing ${lib}/${f}. Is this a complete clone of the Vibe-Appliance repo?"
    fi
  done

  # Set up log + state. Initialise both before phase 1 so even pre-flight
  # failures land in the JSONL log.
  log_init
  state_init

  # Persist an explicit --channel so the detached self-update and standby
  # sync (which never see this command line) follow the same channel.
  if [[ -n "$CONFIG_CHANNEL" ]]; then
    state_set_config_kv appliance_channel "$CONFIG_CHANNEL" \
      || die "could not record the appliance channel in state.json" "sudo python3 -m json.tool ${VIBE_STATE_FILE}"
  fi
  # Likewise an explicit release mirror. To go back to GitHub, re-run with
  # VIBE_APPLIANCE_RELEASE_BASE set to the default URL (see --help).
  if [[ -n "$CONFIG_RELEASE_BASE" ]]; then
    state_set_config_kv appliance_release_base "$CONFIG_RELEASE_BASE" \
      || die "could not record the release channel URL in state.json" "sudo python3 -m json.tool ${VIBE_STATE_FILE}"
  fi

  # Cookie policy, if the operator passed a flag this run. Deliberately
  # after state_init (consent is recorded in state.json) and before
  # phase_apps re-renders every enabled app's env file.
  if [[ -n "$CONFIG_LAN_ONLY_COOKIES" ]]; then
    _apply_cookie_policy "$CONFIG_LAN_ONLY_COOKIES"
  fi

  # Reconcile abandoned 'enabling' state from a prior interrupted run.
  # If the operator hit Ctrl-C during phase_apps mid-enable, the state
  # entry is stuck at status=enabling with a stale `at` timestamp.
  # Demote it to status=failed so the admin badge stops lying about
  # in-progress work.
  _state_reconcile_abandoned

  # Install the `vibe` CLI shim into /usr/local/bin (idempotent). Doing
  # this every bootstrap run keeps the symlink fresh if APPLIANCE_DIR
  # ever moves, and it's cheap.
  _install_vibe_cli

  # A bare re-run inherits the persisted network identity. Every error
  # message in this repo says "re-run bootstrap"; if that re-run reset
  # mode/domain/email to defaults, the documented recovery path would
  # silently convert a domain-mode HTTPS install into a broken LAN one
  # (LAN Caddyfile, http origins in every app env). CLI flags win; state
  # fills in whatever the operator didn't re-type this invocation.
  _prev=""
  if [[ "$CONFIG_MODE_EXPLICIT" != "true" ]]; then
    _prev="$(state_get_config_kv mode)"
    [[ -n "$_prev" ]] && CONFIG_MODE="$_prev"
  fi
  if [[ "$CONFIG_DOMAIN_EXPLICIT" != "true" ]]; then
    _prev="$(state_get_config_kv domain)"
    [[ -n "$_prev" ]] && CONFIG_DOMAIN="$_prev"
  fi
  if [[ "$CONFIG_EMAIL_EXPLICIT" != "true" ]]; then
    _prev="$(state_get_config_kv email)"
    [[ -n "$_prev" ]] && CONFIG_EMAIL="$_prev"
  fi
  # A main host label that is being chosen or changed now also names the
  # admin tools (<label>-cockpit ...; lib/vibe_hosts.py). An appliance
  # that already had this label keeps the names it has, so re-running
  # bootstrap with the same --tunnel-subdomain renames nothing.
  local _label_changed="false"
  if [[ "$CONFIG_TUNNEL_SUBDOMAIN_EXPLICIT" == "true" \
        && "$(state_get_config_kv tunnel_subdomain)" != "$CONFIG_TUNNEL_SUBDOMAIN" ]]; then
    _label_changed="true"
  fi
  if [[ "$CONFIG_TUNNEL_SUBDOMAIN_EXPLICIT" != "true" ]]; then
    _prev="$(state_get_config_kv tunnel_subdomain)"
    [[ -n "$_prev" ]] && CONFIG_TUNNEL_SUBDOMAIN="$_prev"
  fi
  # Validate the EFFECTIVE config — explicit flags and adopted state
  # values alike. Values from a hand-edited state.json get the same
  # checks parse_flags applies to flags; nothing unvalidated flows into
  # state_set_config_kv or the Caddy/env renders.
  case "$CONFIG_MODE" in
    domain|lan|tailscale) ;;
    *) die "effective mode '$CONFIG_MODE' is not one of: domain, lan, tailscale." "Fix state.json's config.mode, or pass --mode explicitly." ;;
  esac
  if [[ "$CONFIG_MODE" == "domain" && ( -z "$CONFIG_DOMAIN" || -z "$CONFIG_EMAIL" ) ]]; then
    die "mode is 'domain' but domain or ACME email is missing (from both flags and state.json)." "Re-run with the full identity: sudo bash bootstrap.sh --mode domain --domain YOUR.DOMAIN --email YOU@EXAMPLE.COM"
  fi
  # DNS names are case-insensitive and every registrar API returns them
  # lowercased; the resolver, the Cloudflare guards and the CNAME
  # comparisons all expect one spelling.
  CONFIG_DOMAIN="${CONFIG_DOMAIN,,}"
  if ! [[ "$CONFIG_TUNNEL_SUBDOMAIN" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; then
    die "effective tunnel subdomain '$CONFIG_TUNNEL_SUBDOMAIN' is not a valid DNS label." "Fix state.json's config.tunnel_subdomain, or pass --tunnel-subdomain."
  fi

  # Pre-flight the hostnames this run would produce, BEFORE anything is
  # written: state.json below, and HOST_TAG / APEX_DOMAIN_OWNED in
  # phase_secrets. A label that is malformed, reserved, too long once
  # tagged, or shared by two hosts would otherwise be persisted first and
  # rejected afterwards, leaving the bad value on disk for the next
  # enable-app or settings save to render from. The candidate values are
  # passed with --set; nothing on disk is touched until this passes.
  local -a _naming_sets=(--set "mode=${CONFIG_MODE}" --set "tunnel_subdomain=${CONFIG_TUNNEL_SUBDOMAIN}")
  if [[ "$CONFIG_HOST_TAG_EXPLICIT" == "true" ]]; then
    _naming_sets+=(--set "HOST_TAG=${CONFIG_HOST_TAG}")
  fi
  if [[ -n "$CONFIG_APEX_OWNED" ]]; then
    _naming_sets+=(--set "APEX_DOMAIN_OWNED=${CONFIG_APEX_OWNED}")
  fi
  local _naming_errors="" _naming_rc=0
  _naming_errors="$(python3 "${APPLIANCE_DIR}/lib/vibe_hosts.py" validate "${_naming_sets[@]}" 2>&1)" || _naming_rc=$?
  if (( _naming_rc == 1 )); then
    die "the appliance's hostnames would not be valid:
${_naming_errors}

  Common causes: a --host-tag or --tunnel-subdomain that makes two hosts share a name, or a per-app Subdomain setting that collides with another host.
  Diagnose: python3 ${APPLIANCE_DIR}/lib/vibe_hosts.py list caddy
  Fix: change the setting named above (flags: --host-tag, --tunnel-subdomain; per-host labels: Configuration → Network, or /opt/vibe/env/appliance.env and /opt/vibe/env/<slug>.env)." \
      "Then re-run: sudo bash ${APPLIANCE_DIR}/bootstrap.sh. Nothing has been changed."
  elif (( _naming_rc != 0 )); then
    # The checker itself could not run (exit 70 = internal error). That
    # must not block an install: the Caddy renderer still refuses two site
    # blocks for one hostname.
    log_warn "could not pre-flight the hostnames (lib/vibe_hosts.py exited ${_naming_rc}); continuing" \
      "diagnose:python3 ${APPLIANCE_DIR}/lib/vibe_hosts.py validate"
  fi

  # Persist user-supplied config so phase 2 (Phase 2 of build) can read it.
  state_set_config_kv mode               "$CONFIG_MODE"
  state_set_config_kv domain             "$CONFIG_DOMAIN"
  state_set_config_kv tunnel_subdomain   "$CONFIG_TUNNEL_SUBDOMAIN"
  if [[ "$_label_changed" == "true" ]]; then
    state_set_config_kv infra_follow_main_label "true"
  fi
  state_set_config_kv email              "$CONFIG_EMAIL"
  # Only persist the Tailscale flag when the operator explicitly
  # passed --tailscale or --tailscale-authkey this run. A bare
  # `sudo bash bootstrap.sh` re-run otherwise clobbers
  # state.config.tailscale="true" (set by the admin panel's Connect
  # button) back to "false", which makes the admin status banner
  # show "Tailscale not configured" even while the daemon is up.
  if [[ "$CONFIG_TAILSCALE_EXPLICIT" == "true" ]]; then
    state_set_config_kv tailscale        "$CONFIG_TAILSCALE"
  fi
  state_set_config_kv reset_env          "$CONFIG_RESET_ENV"
  state_set_config_kv appliance_dir      "$APPLIANCE_DIR"
  state_set_config_kv repo_url           "$VIBE_APPLIANCE_REPO"
  state_set_config_kv repo_branch        "$VIBE_APPLIANCE_BRANCH"
  # Tailscale authkey is a secret — never persist it. Only the *flag* is
  # recorded; the key is passed through the environment when phase 3 lands.

  # Cache the host's primary LAN IPv4 so the console can render LAN-mode
  # Cockpit and emergency-access URLs as concrete clickable links rather
  # than placeholders. _host_lan_ip skips docker bridges so we don't
  # cache a 172.x address that nothing on the actual LAN can reach.
  # Best-effort — empty result silently leaves host_ip unset, the
  # console renders a "(not detected)" hint and the operator can edit
  # state.json. (Phase 8.5 Workstream A.)
  _host_ip="$(_host_lan_ip)"
  if [[ -n "${_host_ip:-}" ]]; then
    state_set_config_kv host_ip "$_host_ip"
  fi

  log_info "bootstrap starting" mode="$CONFIG_MODE" appliance_dir="$APPLIANCE_DIR"

  phase_preflight
  phase_docker
  phase_tailscale
  phase_secrets
  phase_pull
  phase_caddy
  phase_core_up
  phase_infra          # cockpit on host (duplicati/portainer already up via core)
  phase_claude_code    # opt-in: claude-code on host for support (Phase 8.5 W-B)
  phase_apps           # re-enable any apps marked enabled in state.json
  phase_credentials

  printf '\n  state:  %s\n'      "$VIBE_STATE_FILE" >&2
  printf '  log:    %s\n'        "$VIBE_LOG_FILE"   >&2
  printf '  config: mode=%s domain=%s tunnel_subdomain=%s tailscale=%s\n' \
    "$CONFIG_MODE" "${CONFIG_DOMAIN:-<unset>}" "${CONFIG_TUNNEL_SUBDOMAIN:-vibe}" "$CONFIG_TAILSCALE" >&2
}

main "$@"
