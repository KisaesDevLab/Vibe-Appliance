# lib/settings-save.sh — atomic save of admin Settings UI changes.
#
# Phase 8.5 Workstream C — substrate. The full save flow per
# docs/addenda/admin-config-surface.md §6.1 is:
#
#   1. Read current env values into a rollback snapshot.
#   2. Snapshot /opt/vibe/env to /opt/vibe/data/env-history/<ts>/.
#   3. Write proposed values to .tmp files.
#   4. `docker compose config` to validate the resulting compose state.
#   5. Atomic-rename .tmp → real env files.
#   6. Identify dependent apps via manifest scan.
#   7. `docker compose up -d --force-recreate --no-deps <services>` for
#      each dependent app. Recreate, not restart: compose bakes env_file
#      values in at container-create time, so `restart` would keep the
#      old config (see _settings_restart_app).
#   8. Poll /health for each restarted app, default 90s, manifest override.
#   9. On any failure: restore env from snapshot, restart with old config,
#      poll again, audit-log rollback.
#  10. On rollback-of-rollback failure: enter DEGRADED state, surface
#      top-level alert; doctor picks up the flag.
#
# This file lands the SUBSTRATE — atomic write, snapshot-and-restore,
# audit-log writer — so the console's POST /api/v1/settings/save can wire
# in next session without re-deriving the primitives. The "identify
# dependent apps + restart + poll health" loop and the special-case
# postSaveJob flows (corpus-sync, Tailscale, password change) are
# stubbed with TODO markers; future work fills them in.
#
# Idempotency: every helper here is safe to call repeatedly. The
# snapshot writes are timestamped; no race-conditioned overwrite.
# Reverse: each save creates a snapshot under /opt/vibe/data/env-history;
# the operator can manually restore by `cp -p .../*.env /opt/vibe/env/`.

# shellcheck shell=bash
# Depends on: log_info, log_step, log_warn, die (lib/log.sh)
#             secrets_get_appliance, secrets_set_kv_appliance,
#             secrets_get, secrets_set_kv (lib/secrets.sh)

# Sourced from bootstrap.sh and from the console's settings-save path;
# only the former guarantees compose-files.sh is already loaded.
if ! declare -F compose_files >/dev/null 2>&1; then
  # shellcheck source=/dev/null
  . "${APPLIANCE_DIR:-/opt/vibe/appliance}/lib/compose-files.sh"
fi

VIBE_DIR="${VIBE_DIR:-/opt/vibe}"
VIBE_ENV_DIR="${VIBE_ENV_DIR:-${VIBE_DIR}/env}"
VIBE_ENV_HISTORY_DIR="${VIBE_ENV_HISTORY_DIR:-${VIBE_DIR}/data/env-history}"
VIBE_AUDIT_DB="${VIBE_AUDIT_DB:-${VIBE_DIR}/data/console/console.sqlite}"

# settings_snapshot_env — write a timestamped copy of /opt/vibe/env into
# /opt/vibe/data/env-history/<ISO-timestamp>/. Returns the snapshot
# directory path on stdout. Pruned to 90 days by the retention cron
# (which the future UI will also install — for now operator runs it
# manually if needed).
settings_snapshot_env() {
  local ts
  ts="$(date -u +%Y%m%dT%H%M%SZ)"
  local dest="${VIBE_ENV_HISTORY_DIR}/${ts}"

  mkdir -p "$dest"
  if [[ -d "$VIBE_ENV_DIR" ]]; then
    # cp -a preserves mode (env files are 600). Failure here is fatal —
    # without a snapshot we have no rollback path.
    cp -a "${VIBE_ENV_DIR}/." "$dest/" 2>/dev/null || \
      die "settings_snapshot_env failed to snapshot ${VIBE_ENV_DIR} → ${dest}"
  fi

  log_info "env snapshot written" path="$dest"
  printf '%s\n' "$dest"
}

# settings_restore_env <snapshot_dir>
# Atomic restore: write each file from the snapshot back to /opt/vibe/env.
# Used by the rollback path when a save's health-check fails.
settings_restore_env() {
  local snap="$1"
  [[ -d "$snap" ]] || die "settings_restore_env: snapshot dir missing: $snap"
  log_step "restoring env files from $snap"
  cp -a "${snap}/." "${VIBE_ENV_DIR}/" || \
    die "settings_restore_env failed to restore from $snap"
  log_ok "env restored from $snap"
}

# _settings_rollback_env <snapshot_dir>
# Rollback INSIDE one save: restore the snapshot, then remove the env files
# THIS save created (_SETTINGS_CREATED, one path per line, set by
# _settings_apply_changes: a per-app file for an app that has never been
# enabled, so its settings can be entered before the first Enable).
# settings_restore_env alone would leave such a file behind. Only the
# recorded paths go: a file another writer created meanwhile (a `vibe
# enable` over SSH is outside the console's locks) is left alone. Known
# gap: if such an enable REPLACES a file this save created, within the same
# few seconds, and the save then rolls back, that render is removed too.
# The next Enable renders it again; nothing else is lost. Not used by
# `settings-save.sh restore <snap>`.
_SETTINGS_CREATED=""
_settings_rollback_env() {
  local snap="$1" f
  settings_restore_env "$snap"
  while IFS= read -r f; do
    [[ -n "$f" && -e "$f" ]] || continue
    rm -f -- "$f"
    log_info "removed $(basename "$f"): this save created it" path="$f"
  done <<<"$_SETTINGS_CREATED"
  _SETTINGS_CREATED=""
}

# settings_audit_log <user> <category> <setting> <old> <new> <result> [details_json]
# Append a row to console.sqlite's settings_audit table. Secrets MUST
# already be redacted by the caller — this function does not know which
# settings are sensitive.
#
# Values are passed to python3 as positional argv to side-step shell-vs-
# python quoting hazards (operator names with apostrophes, JSON details
# blobs, etc.). The python script reads sys.argv[2..] with no further
# parsing.
settings_audit_log() {
  local user="$1" category="$2" setting="$3"
  local old="${4:-}" new="${5:-}"
  local result="$6" details="${7:-}"

  if [[ ! -f "$VIBE_AUDIT_DB" ]]; then
    log_warn "audit DB missing at $VIBE_AUDIT_DB — skipping audit log entry"
    return 0
  fi

  python3 - "$VIBE_AUDIT_DB" "$user" "$category" "$setting" \
                             "$old" "$new" "$result" "$details" <<'PYEOF'
import sqlite3, sys, datetime
(db_path, user, category, setting, old_v, new_v, result, details) = sys.argv[1:9]
db = sqlite3.connect(db_path)
db.execute(
  "INSERT INTO settings_audit (ts, user, category, setting, old_value, new_value, result, details) "
  "VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
  (datetime.datetime.utcnow().isoformat() + "Z",
   user, category, setting, old_v, new_v, result, details)
)
db.commit()
db.close()
PYEOF
}

# settings_redact_for_audit <name> <value> → echo the value to log, with
# secret env vars redacted to "(set)" / "(empty)". The console's manifest
# pre-aggregation should pass `is_secret=true|false` to remove the
# guesswork; for the substrate, fall back to a known-prefix list.
settings_redact_for_audit() {
  local name="$1" val="$2"
  case "$name" in
    *_API_KEY|*_TOKEN|*_SECRET|*_PASSWORD|*_PASSPHRASE|RESEND_*|POSTMARK_*|SMTP_PASSWORD)
      [[ -n "$val" ]] && printf '(set)\n' || printf '(empty)\n'
      ;;
    *)
      printf '%s\n' "$val"
      ;;
  esac
}

# settings_save_apply <payload_json_path>
#   Heart of Phase 8.5 Workstream C. Atomic env-file save with restart-
#   and-rollback per docs/addenda/admin-config-surface.md §6.1.
#
# Payload shape (JSON file path passed as $1):
#   {
#     "user": "admin",
#     "changes": [
#       { "scope": "appliance",          "key": "EMAIL_PROVIDER", "value": "resend",
#         "category": "Email & SMS", "secret": false },
#       { "scope": "per-app:vibe-mybooks", "key": "LICENSE_MODE", "value": "online",
#         "category": "Application", "secret": false }
#     ]
#   }
#
# Output (stdout, JSON, one line):
#   { "result": "saved" | "rolled-back" | "degraded",
#     "reason": "<short reason>",
#     "snapshot": "/opt/vibe/data/env-history/<ts>",
#     "affected_apps": ["vibe-...", ...] }
#
# Exit code: 0 on saved, 1 on rolled-back or degraded. Caller (the
# /api/v1/settings/save endpoint) parses stdout JSON either way.
settings_save_apply() {
  local payload_file="${1:?settings_save_apply: payload file required}"
  [[ -f "$payload_file" ]] || die "settings_save_apply: payload file missing: $payload_file"

  # Serialize concurrent saves. Two simultaneous POST /api/v1/settings/save
  # requests would otherwise race on /opt/vibe/env/* writes — second
  # snapshot, partial overlap, rollback path restores the wrong baseline.
  # `flock --nonblock` returns immediately if held, so a concurrent save
  # gets a clear error rather than a silent stall. The lock fd is closed
  # automatically when the function returns (subshell exits).
  local lock_file="${VIBE_DIR}/data/.settings-save.lock"
  mkdir -p "$(dirname "$lock_file")"
  exec {_save_lock_fd}>>"$lock_file"
  if ! flock --nonblock "$_save_lock_fd"; then
    _settings_emit_result "rolled-back" "another-save-in-progress" "" ""
    exec {_save_lock_fd}>&-
    return 1
  fi

  log_info "settings save begin" payload="$payload_file" lock="$lock_file"

  # Trap closes the lock fd on every exit path — function returns AND
  # uncaught failures (set -e). Without this, a function called from a
  # long-lived sourced shell would leak fds across saves and eventually
  # exhaust the per-process limit. The trap fires on RETURN even from
  # inside `if !` chains. Cleared on function exit so it doesn't fire
  # for unrelated returns higher up the stack.
  trap "exec {_save_lock_fd}>&-; trap - RETURN" RETURN

  # 1. Snapshot env first — without it there's no rollback path.
  local snap_dir
  snap_dir="$(settings_snapshot_env)"

  # 2. Apply each change to the right env file. Returns non-zero if any
  # write fails. _settings_apply_changes does NOT touch the audit log;
  # that's done at the end based on success/failure.
  # Its stdout is the list of env files it created (see _settings_rollback_env);
  # captured on failure too, since a file may be created before a later
  # file's write fails.
  if ! _SETTINGS_CREATED="$(_settings_apply_changes "$payload_file")"; then
    _settings_rollback_env "$snap_dir"
    _settings_emit_result "rolled-back" "apply-changes-failed" "$snap_dir" ""
    return 1
  fi

  # 3. Validate the resulting compose state. Catches missing-required-
  # var errors before we try to restart any container.
  if ! _settings_validate_compose; then
    _settings_rollback_env "$snap_dir"
    _settings_emit_result "rolled-back" "compose-validation-failed" "$snap_dir" ""
    return 1
  fi

  # 3b. Pre-flight switches whose effect lives outside the env files.
  # LANDING_REQUIRE_VIBE_AUTH=true registers the client portal with Vibe
  # Auth before Caddy is told to gate it; a refusal (Vibe Auth not enabled
  # or healthy, Tailscale mode, another gated product on the portal's
  # host) restores the env and changes nothing.
  local gate_detail=""
  if ! gate_detail="$(_settings_landing_gate_preflight "$payload_file")"; then
    _settings_rollback_env "$snap_dir"
    _settings_emit_result "rolled-back" "client-portal-sign-in-refused" "$snap_dir" "" "$gate_detail"
    return 1
  fi

  # 4. Identify dependent apps — those that declare interest in any
  # changed key AND are currently enabled. Empty list means no restart
  # needed (e.g. a setting consumed only by Claude Code on the host).
  local affected_slugs
  affected_slugs="$(_settings_dependent_apps "$payload_file")"

  if [[ -z "$affected_slugs" ]]; then
    log_info "no dependent apps to restart"
    # Still run post-save jobs. Some are driven by APPLIANCE-scoped keys
    # that no app manifest declares (DOMAIN_ROUTING_MODE →
    # routing-reconcile, DNS_PROVIDER → dns-provider-switch), so
    # affected_slugs is legitimately empty yet there's real downstream
    # work to do. Best-effort — failures are logged, not rolled back.
    _settings_run_post_save_jobs "$payload_file" || \
      log_warn "post-save jobs reported failures; settings persisted but downstream actions may need manual completion"
    _settings_emit_result "saved" "" "$snap_dir" ""
    return 0
  fi

  # 5. Restart each, wait for health. On any failure → rollback.
  local rollback=false fail_slug="" fail_reason=""
  local slug
  while IFS= read -r slug; do
    [[ -z "$slug" ]] && continue
    log_step "restarting $slug for settings save"
    if ! _settings_restart_app "$slug"; then
      rollback=true; fail_slug="$slug"; fail_reason="restart-failed"
      break
    fi
    if ! _settings_wait_health "$slug"; then
      rollback=true; fail_slug="$slug"; fail_reason="health-check-timeout"
      break
    fi
  done <<<"$affected_slugs"

  if [[ "$rollback" == "true" ]]; then
    log_warn "rolling back settings save" failed_on="$fail_slug" reason="$fail_reason"
    _settings_rollback_env "$snap_dir"

    # Re-restart with old config. If THIS also fails health, the
    # appliance is in a degraded state — surface it to the operator
    # rather than silently leave broken services running.
    local degraded=false
    while IFS= read -r slug; do
      [[ -z "$slug" ]] && continue
      _settings_restart_app "$slug" || { degraded=true; break; }
      _settings_wait_health  "$slug" || { degraded=true; break; }
    done <<<"$affected_slugs"

    if [[ "$degraded" == "true" ]]; then
      _settings_emit_result "degraded" "rollback-restart-failed-on-${slug}" "$snap_dir" "$affected_slugs"
      return 1
    fi
    _settings_emit_result "rolled-back" "${fail_reason}-on-${fail_slug}" "$snap_dir" "$affected_slugs"
    return 1
  fi

  # Phase 8.5 v1.2 — post-save dispatcher. Runs special-case handlers
  # for changes that need more than just env-write + restart (Tailscale
  # up/down, Caddy plugin gate for DNS provider switch, etc.). Best-
  # effort: failures are logged but don't trigger a rollback. Operator
  # can re-run from Settings or by running the handler's script (infra/tailscale-up.sh).
  _settings_run_post_save_jobs "$payload_file" || \
    log_warn "post-save jobs reported failures; settings persisted but downstream actions may need manual completion"

  log_ok "settings saved successfully" affected_apps="$affected_slugs"
  _settings_emit_result "saved" "" "$snap_dir" "$affected_slugs"
  return 0
}

# Internal: identify which post-save jobs the payload triggers, then
# dispatch each. Today: dns-provider-switch (DNS_PROVIDER changed),
# corpus-sync (Tax-Research ENABLED_STATES changed). TAILSCALE_* used
# to dispatch a tailscale-toggle job; the form now filters those keys
# out (the Tailscale panel owns Install/Connect/Disconnect), so no
# post-save handling is needed.
_settings_run_post_save_jobs() {
  local payload_file="$1"
  local jobs
  jobs="$(_settings_job_scan "$payload_file" jobs)" || return 1

  local rc=0
  local job
  while IFS= read -r job; do
    [[ -z "$job" ]] && continue
    log_step "post-save dispatch" job="$job"
    case "$job" in
      dns-provider-switch)
        _post_save_dns_provider_switch || rc=1
        ;;
      corpus-sync)
        _post_save_corpus_sync || rc=1
        ;;
      routing-reconcile)
        _post_save_routing_reconcile "$payload_file" || rc=1
        ;;
      landing-gate)
        _post_save_landing_gate "$payload_file" || rc=1
        ;;
      *)
        log_warn "unknown post-save job (skipping)" job="$job"
        ;;
    esac
  done <<<"$jobs"
  return "$rc"
}

# Internal: read the payload's changes against the manifests.
#   _settings_job_scan <payload> jobs            -> post-save jobs, one per line
#   _settings_job_scan <payload> routing-scopes  -> the scope of each change
#       whose manifest field declares postSaveJob "routing-reconcile"
# One scan, so "which keys move hostnames" is answered in a single place.
_settings_job_scan() {
  local payload_file="$1" what="${2:-jobs}"
  python3 - "$payload_file" "${APPLIANCE_DIR}/console/manifests" "$what" <<'PYEOF'
import json, os, sys
with open(sys.argv[1]) as f:
    p = json.load(f)
manifests_dir = sys.argv[2]
what = sys.argv[3] if len(sys.argv) > 3 else "jobs"
changes = p.get("changes", [])
keys = {c.get("key") for c in changes}
out = []


def declared_ui(change):
    """The `ui` block the owning manifest declares for this key:
    _appliance.json for appliance scope, <slug>.json for per-app scope."""
    scope = change.get("scope", "")
    if scope == "appliance":
        name = "_appliance.json"
    elif scope.startswith("per-app:"):
        name = scope[len("per-app:"):] + ".json"
    else:
        return {}
    try:
        with open(os.path.join(manifests_dir, name)) as f:
            data = json.load(f)
    except (OSError, ValueError):
        return {}
    # App manifests list fields under env.required/optional; the
    # appliance-level manifest lists them under settings.
    env = data.get("env") or {}
    fields = ((data.get("settings") or [])
              + (env.get("required") or []) + (env.get("optional") or []))
    for field in fields:
        if isinstance(field, dict) and field.get("name") == change.get("key"):
            return field.get("ui") or {}
    return {}


def declared_job(change):
    return declared_ui(change).get("postSaveJob")


if what == "routing-scopes":
    # One line per routing change:
    #   appliance                  an appliance-wide change that reaches
    #                              every app's env (HOST_TAG, the routing
    #                              layout) -> every enabled app re-enables
    #   appliance-hosts:<KEY>      an appliance-wide change that moves only
    #                              hosts no app owns (apex ownership, an
    #                              infra host label; the manifest says so
    #                              with ui.routingAffects "hosts") -> Caddy
    #                              re-render + tunnel re-provision only
    #   per-app:<slug>             that app re-enables
    for c in changes:
        ui = declared_ui(c)
        if ui.get("postSaveJob") != "routing-reconcile":
            continue
        scope = c.get("scope", "")
        if scope == "appliance" and ui.get("routingAffects") == "hosts":
            print("appliance-hosts:%s" % c.get("key", ""))
        else:
            print(scope)
    sys.exit(0)

if "DNS_PROVIDER" in keys:
    out.append("dns-provider-switch")
for c in changes:
    if c.get("key") == "ENABLED_STATES" \
       and c.get("scope", "").endswith("vibe-tax-research"):
        out.append("corpus-sync")
        break
# Routing changes — the app routing layout (DOMAIN_ROUTING_MODE), the
# appliance host tag and apex ownership (HOST_TAG, APEX_DOMAIN_OWNED), an
# infra host label (INFRA_SUBDOMAIN_*) or a per-app host label
# (VIBE_APP_SUBDOMAIN, VIBE_APP_SUBDOMAIN_<NAME>) — need env re-render +
# force-recreate + Caddy re-render + tunnel re-provision, more than the
# generic `docker compose restart`. Which keys those are is declared by
# the manifests (`ui.postSaveJob: "routing-reconcile"`), not listed here:
# a new host setting, or an app adding an extra surface, needs no change
# to this script.
if any(declared_job(c) == "routing-reconcile" for c in changes):
    out.append("routing-reconcile")
# The client portal's Vibe Auth switch (LANDING_REQUIRE_VIBE_AUTH): Caddy
# re-render + reload, and the broker registration dropped when it goes off.
if any(declared_job(c) == "landing-gate" for c in changes):
    out.append("landing-gate")
# De-dupe, preserve order.
seen = set(); deduped = []
for j in out:
    if j not in seen:
        seen.add(j); deduped.append(j)
print("\n".join(deduped))
PYEOF
}

# DNS provider switch per addendum §11.4. The standard flow already
# wrote DNS_PROVIDER to appliance.env; here we verify the running Caddy
# image actually supports the chosen provider's plugin. If not, the
# operator gets a clear instruction rather than a confusing cert-
# issuance failure later.
_post_save_dns_provider_switch() {
  local provider
  provider="$(secrets_get_appliance DNS_PROVIDER)"
  if [[ "$provider" == "cloudflare" ]]; then
    if ! docker exec vibe-caddy caddy list-modules 2>/dev/null \
         | grep -q '^dns\.providers\.cloudflare$'; then
      log_warn "DNS_PROVIDER=cloudflare but the running Caddy lacks the dns.providers.cloudflare plugin" \
        "fix:Switch to the custom Caddy build: cd /opt/vibe/appliance && head -30 caddy/Dockerfile.cloudflare   (its header lists the steps to build and use a Caddy with the plugin)" \
        "fix:Or revert DNS_PROVIDER to http-01 in Settings → Network."
      return 1
    fi
    log_ok "Caddy supports DNS_PROVIDER=cloudflare"
  else
    log_ok "DNS_PROVIDER=$provider needs no Caddy plugin"
  fi
}

# Corpus sync for Tax-Research-Chat per addendum §11.1. Stubbed — the
# upstream Vibe-Tax-Research-Chat repo doesn't expose a sync endpoint
# today. v1.3+ wires the real call when that endpoint lands. The save
# already completed and the app restarted; on next-start the app
# detects ENABLED_STATES and may re-index lazily.
_post_save_corpus_sync() {
  log_warn "Tax-Research-Chat corpus sync stub: app restarted with new ENABLED_STATES; full re-index endpoint pending v1.3 in upstream Vibe-Tax-Research-Chat" \
    "diagnose:sudo docker compose -f /opt/vibe/appliance/docker-compose.yml -f /opt/vibe/appliance/apps/vibe-tax-research.yml logs --tail 50"
  return 0
}

# Routing reconcile — a setting that moves a hostname changed: the app
# routing layout (DOMAIN_ROUTING_MODE), the appliance host tag or apex
# ownership (HOST_TAG, APEX_DOMAIN_OWNED), an infra host label
# (INFRA_SUBDOMAIN_*), or a per-app host label (VIBE_APP_SUBDOMAIN,
# VIBE_APP_SUBDOMAIN_<NAME>). The generic save path already wrote the new
# values to the env files, but a routing change needs MORE than a
# `docker compose restart`:
#   - each affected app's env must be re-rendered so ALLOWED_ORIGIN and
#     VITE_BASE_PATH match the new layout and host (root vs /prefix/),
#   - the container must be force-recreated so the new SPA base is baked
#     into the served bundle (`restart` keeps the old bundle — the
#     2026-05-14 blank-page bug),
#   - the Caddyfile must be re-rendered + reloaded, and
#   - if the Cloudflare Tunnel is active, its ingress + CNAMEs must be
#     re-provisioned to add/rename hostnames (and prune the old ones).
# Re-running enable-app.sh for each affected app does the first three
# (it renders env, records the labels it applied in state, force-
# recreates, re-renders + reloads Caddy, re-registers the app's SSO
# redirect URIs, and health-checks); cloudflared-up.sh does the last.
# Best-effort: failures are logged with a copy-paste fix and reported via
# rc, but the settings were already persisted so we never roll back here.
# Reverse: put the old value back and save — the same job runs again.
#
# Affected set:
#   - any appliance-scope routing key changed → every enabled app (the
#     layout, the tag or the main host changes for all of them).
#   - only per-app keys changed → just those apps.
# Identity providers (`provides: ["identity"]`) go first: every other
# app's SSO registration is made against the provider's new address.
_post_save_routing_reconcile() {
  local payload_file="$1"

  # Only the changes that move a hostname count. A save that also carries
  # an unrelated appliance setting (a DDNS interval, a time zone) must not
  # turn one app's rename into a restart of every enabled app. Nor must an
  # appliance-wide change that no app's env reads — apex ownership, an
  # infra host label (`appliance-hosts:<KEY>` lines) — those need only the
  # Caddy re-render and tunnel re-provision at the end.
  local routing_scopes appliance_changed="no" hosts_changed="no" cockpit_moved="no"
  routing_scopes="$(_settings_job_scan "$payload_file" routing-scopes)" || routing_scopes=""
  if grep -qx 'appliance' <<<"$routing_scopes"; then
    appliance_changed="yes"
    hosts_changed="yes"
    cockpit_moved="yes"   # the tag moves every default label, Cockpit's included
  fi
  if grep -q '^appliance-hosts:' <<<"$routing_scopes"; then
    hosts_changed="yes"
  fi
  if grep -qx 'appliance-hosts:INFRA_SUBDOMAIN_COCKPIT' <<<"$routing_scopes"; then
    cockpit_moved="yes"
  fi

  local slugs
  slugs="$(python3 - "$routing_scopes" "${VIBE_DIR}/state.json" "${APPLIANCE_DIR}/console/manifests" "$appliance_changed" <<'PYEOF'
import json, os, sys
routing_scopes, state_path, manifests_dir, appliance_changed = sys.argv[1:5]
try:
    s = json.load(open(state_path))
except Exception:
    s = {}
enabled = [slug for slug, e in (s.get("apps") or {}).items() if e.get("enabled")]
if appliance_changed == "yes":
    out = enabled
else:
    # Only apps that are enabled: renaming a disabled or never-enabled
    # app must not enable it. Its next Enable renders the new name.
    out = sorted({scope[len("per-app:"):]
                  for scope in routing_scopes.split("\n")
                  if scope.startswith("per-app:")} & set(enabled))


def is_identity(slug):
    try:
        with open(os.path.join(manifests_dir, slug + ".json")) as f:
            return "identity" in (json.load(f).get("provides") or [])
    except (OSError, ValueError):
        return False


out = [x for x in out if x]
print("\n".join(sorted(out, key=lambda slug: (not is_identity(slug), slug))))
PYEOF
)"

  local rc=0 slug _rr_manifest _rr_rt
  # A standby runs no apps and no tunnel (Vibe Standby): enable-app would
  # refuse each one and cloudflared-up refuses too. Only Caddy is
  # re-rendered below; the rest happens when this box is promoted.
  local _rr_standby="no"
  if ( . "${APPLIANCE_DIR}/lib/state.sh" >/dev/null 2>&1; state_standby_mode ); then
    _rr_standby="yes"
    slugs=""
    log_info "routing-reconcile: standby mode — apps and the tunnel are left stopped; they take the new names when this box is promoted"
  fi
  while IFS= read -r slug; do
    [[ -z "$slug" ]] && continue
    # Units another orchestrator installs share state.apps but have no
    # appliance routing to reconcile (render-caddyfile skips them), and
    # enable-app.sh refuses them by design — running it here produced a
    # permanent, un-clearable "routing may be stale" warning on every
    # routing-mode save. Fail closed on an unreadable manifest.
    _rr_manifest="${APPLIANCE_DIR}/console/manifests/${slug}.json"
    if [[ ! -f "$_rr_manifest" ]]; then
      log_warn "routing-reconcile: skipping $slug — manifest missing"
      continue
    fi
    _rr_rt="$(python3 -c "import json,sys;print(json.load(open(sys.argv[1])).get('runtime','appliance'))" "$_rr_manifest" 2>/dev/null || true)"
    if [[ -z "$_rr_rt" ]]; then
      log_warn "routing-reconcile: skipping $slug — manifest unreadable"
      continue
    fi
    if [[ "$_rr_rt" != "appliance" ]]; then
      continue
    fi
    log_step "routing-reconcile: re-enabling $slug (env re-render + force-recreate + Caddy)"
    # </dev/null: enable-app's db-bootstrap runs `docker exec -i`, which
    # drains inherited stdin — the rest of this loop's slug list — so
    # without it only the first app would ever be reconciled.
    if ! bash "${APPLIANCE_DIR}/lib/enable-app.sh" "$slug" >>"$VIBE_LOG_FILE" 2>&1 </dev/null; then
      log_warn "routing-reconcile: enable-app failed for $slug; its routing may be stale" \
        "diagnose:sudo tail -50 $VIBE_LOG_FILE" \
        "fix:sudo bash ${APPLIANCE_DIR}/lib/enable-app.sh $slug"
      rc=1
    fi
  done <<<"$slugs"

  # An appliance-wide change (tag, apex ownership, an infra host label)
  # moves hosts no app owns, and there may be no enabled app to carry the
  # Caddy re-render — so render + reload once here, after the apps.
  if [[ "$hosts_changed" == "yes" ]]; then
    log_step "routing-reconcile: re-rendering Caddyfile + reloading Caddy"
    if ! ( # shellcheck source=/dev/null
           . "${APPLIANCE_DIR}/lib/state.sh"
           # shellcheck source=/dev/null
           . "${APPLIANCE_DIR}/lib/render-caddyfile.sh"
           render_caddyfile && reload_caddyfile ) >>"$VIBE_LOG_FILE" 2>&1; then
      log_warn "routing-reconcile: Caddyfile re-render or reload failed; the previous routing is still being served" \
        "diagnose:sudo tail -50 $VIBE_LOG_FILE" \
        "fix:sudo bash ${APPLIANCE_DIR}/bootstrap.sh"
      rc=1
    fi
    # Cockpit's allowed Origins live in /etc/cockpit on the HOST, which
    # this job (run from the console container) cannot rewrite. Only when
    # a change actually moved Cockpit's name (the tag, or its own label):
    # a warning on every apex or Portainer save would be learned and
    # ignored by the time it mattered.
    if [[ "$cockpit_moved" == "yes" ]]; then
      log_warn "routing-reconcile: Cockpit's hostname changed, and its allowed origins live on the host where this job cannot reach — until they are refreshed Cockpit shows a blank page after login at its new name" \
        "fix:sudo bash ${APPLIANCE_DIR}/bootstrap.sh"
    fi
  fi

  # Re-provision the tunnel so ingress rules + CNAMEs match the new
  # routing. Only when it's actually on — cloudflared-up.sh would bail
  # anyway, but skipping the spawn keeps the log clean.
  local tunnel_enabled
  tunnel_enabled="$(secrets_get_appliance CLOUDFLARE_TUNNEL_ENABLED 2>/dev/null || true)"
  if [[ "$tunnel_enabled" == "true" && "$_rr_standby" != "yes" ]]; then
    log_step "routing-reconcile: re-provisioning Cloudflare Tunnel ingress + CNAMEs"
    if ! bash "${APPLIANCE_DIR}/infra/cloudflared-up.sh" >>"$VIBE_LOG_FILE" 2>&1; then
      log_warn "routing-reconcile: cloudflared-up failed; tunnel ingress/CNAMEs may be stale until re-run" \
        "diagnose:sudo tail -50 $VIBE_LOG_FILE" \
        "fix:sudo bash ${APPLIANCE_DIR}/infra/cloudflared-up.sh"
      rc=1
    fi
  fi

  return "$rc"
}

# Internal: the value a payload sets for <key> at <scope>, on stdout.
# Exit 1 when the payload does not touch that key. An appliance-scope
# revert counts as "" (see _settings_apply_changes).
_settings_payload_value() {
  python3 - "$1" "$2" "$3" <<'PYEOF'
import json, sys
path, scope, key = sys.argv[1:4]
with open(path) as f:
    changes = json.load(f).get("changes", [])
for c in changes:
    if c.get("scope") == scope and c.get("key") == key:
        print("" if c.get("op") == "revert" else str(c.get("value", "")).strip().lower())
        sys.exit(0)
sys.exit(1)
PYEOF
}

# ---------------------------------------------------------------- client portal sign-in
#
# LANDING_REQUIRE_VIBE_AUTH (Settings → Landing page). Turning it on:
#   1. pre-flight + broker registration (`identity.sh portal-gate on`) —
#      before anything is restarted, and a refusal rolls the save back;
#   2. post-save job `landing-gate`: Caddy re-render + reload, which puts
#      forward_auth in front of /, /api/v1/public/* and /tools/*.
# Turning it off: the re-render drops the gate first, then the broker
# registration is removed. Reverse of on is off; both are idempotent.

# Exit 0: nothing to do, or the portal is registered. Exit 1: refused, with
# the reason on stdout for the Settings page (the full output goes to the
# log and to stderr, which the console returns with the save result).
_settings_landing_gate_preflight() {
  local payload_file="$1" want out rc=0 why
  want="$(_settings_payload_value "$payload_file" appliance LANDING_REQUIRE_VIBE_AUTH)" || return 0
  [[ "$want" == "true" ]] || return 0
  log_step "client portal: registering the Vibe Auth sign-in gate"
  out="$(bash "${APPLIANCE_DIR}/lib/identity.sh" portal-gate on 2>&1 </dev/null)" || rc=$?
  printf '%s\n' "$out" >&2
  [[ $rc -eq 0 ]] && return 0
  # The pretty log's failure lines: "<ts> [fail] <message>".
  why="$(sed -n 's/^.*\[fail\] //p' <<<"$out" | tr '\n' ' ')"
  log_warn "client portal: Vibe Auth sign-in refused; the setting was not saved" \
    "diagnose:sudo vibe identity portal-gate status"
  printf '%s' "${why:-identity.sh portal-gate on failed (exit ${rc}). Diagnose: sudo vibe identity portal-gate status}"
  return 1
}

_post_save_landing_gate() {
  local payload_file="$1" want rc=0
  want="$(_settings_payload_value "$payload_file" appliance LANDING_REQUIRE_VIBE_AUTH)" || want=""
  log_step "client portal: re-rendering Caddyfile + reloading Caddy"
  if ! ( # shellcheck source=/dev/null
         . "${APPLIANCE_DIR}/lib/state.sh"
         # shellcheck source=/dev/null
         . "${APPLIANCE_DIR}/lib/render-caddyfile.sh"
         render_caddyfile && reload_caddyfile ) >>"$VIBE_LOG_FILE" 2>&1; then
    # On: the console refuses the portal routes itself until Caddy gates
    # them (the portal is closed, not open). Off: the old gate stays, so
    # signed-in visitors still get through.
    log_warn "client portal: Caddyfile re-render or reload failed; the previous routing is still being served" \
      "diagnose:sudo tail -50 $VIBE_LOG_FILE" \
      "fix:sudo bash ${APPLIANCE_DIR}/bootstrap.sh"
    rc=1
  fi
  if [[ "$want" != "true" ]]; then
    if ! bash "${APPLIANCE_DIR}/lib/identity.sh" portal-gate off >>"$VIBE_LOG_FILE" 2>&1 </dev/null; then
      log_warn "client portal: could not drop its Vibe Auth registration (harmless while the gate is off)" \
        "fix:sudo vibe identity portal-gate off"
      rc=1
    fi
  fi
  return "$rc"
}

# Internal: apply the payload's `changes` array to the right env files.
# Atomic per-file: read, modify, .tmp + rename. Mode 600 enforced.
_settings_apply_changes() {
  local payload_file="$1"
  python3 - "$payload_file" "$VIBE_ENV_DIR" "${APPLIANCE_DIR}/console/manifests" <<'PYEOF'
import json, os, sys
payload_path, env_dir, manifests_dir = sys.argv[1:4]
with open(payload_path) as f:
    payload = json.load(f)

# Group changes by target file, tracking per-key op ('set' or 'revert').
# Phase 8.5 v1.2 — 'revert' deletes the key from the per-app env file
# so the merged compose env falls back to appliance.env (inheritance
# restored). Only meaningful for per-app scope; appliance-scope revert
# is treated as 'set value=""' for now.
changes_by_file = {}
for c in payload.get("changes", []):
    scope = c.get("scope", "")
    op = c.get("op", "set")
    if scope == "appliance":
        target = os.path.join(env_dir, "appliance.env")
    elif scope.startswith("per-app:"):
        slug = scope[len("per-app:"):]
        if not slug:
            print(f"_settings_apply_changes: empty per-app slug in scope={scope!r}", file=sys.stderr)
            sys.exit(2)
        target = os.path.join(env_dir, slug + ".env")
    else:
        print(f"_settings_apply_changes: unknown scope {scope!r}", file=sys.stderr)
        sys.exit(2)
    # One line per key: a value with a line break would split into env
    # lines compose cannot parse. The console route refuses these too;
    # this is the script-level guard for any other caller.
    if any(ch in str(c.get("value", "")) for ch in "\r\n"):
        print(f"_settings_apply_changes: {c['key']}: value contains a line break; nothing was written. "
              "Env files hold one line per key. Fix: put the value on one line (JSON can be minified) and save again.",
              file=sys.stderr)
        sys.exit(2)
    # Docker Compose expands $NAME and cuts at " #" when it reads env files,
    # so the app would get a different value than the one saved here.
    v = str(c.get("value", ""))
    # (LANDING_FIRM_NAME is read by the console only; same exception as
    # console/lib/settings-validate.js.)
    if op == "set" and c["key"] != "LANDING_FIRM_NAME" and ("$" in v or " #" in v or "\t#" in v):
        print(f"_settings_apply_changes: {c['key']}: value contains a dollar sign, or a # after a space; nothing was written. "
              "The app would receive a changed value. Fix: use a value (for a password: set a new one) without those characters.",
              file=sys.stderr)
        sys.exit(2)
    changes_by_file.setdefault(target, {})[c["key"]] = {
        "value": c.get("value", ""),
        "op":    op,
    }

for target, kv_map in changes_by_file.items():
    if not os.path.exists(target):
        if target.endswith("/appliance.env"):
            # Auto-create with mode 600.
            open(target, "w").close()
            os.chmod(target, 0o600)
        else:
            # Per-app env missing AND we're only doing reverts for it:
            # nothing to delete, treat as no-op.
            if all(v["op"] == "revert" for v in kv_map.values()):
                continue
            # An app that has never been enabled has no env file yet. Its
            # Settings fields must still be savable BEFORE the first Enable
            # (an app that refuses to start without email needs its SMTP
            # settings first). Start the file with just these keys:
            # enable-app's render merges them in and keeps them
            # (_merge_env_render: operator-owned keys keep a saved value).
            # Only for an installable app with a manifest; anything else
            # is still an error.
            slug = os.path.basename(target)[:-len(".env")]
            manifest = os.path.join(manifests_dir, slug + ".json")
            try:
                runtime = json.load(open(manifest)).get("runtime", "appliance")
            except (OSError, ValueError):
                runtime = None
            if runtime != "appliance":
                print(f"per-app env missing: {target} (and {slug} has no appliance manifest to start one from)", file=sys.stderr)
                sys.exit(2)
            fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "w") as f:
                f.write(f"# {slug}.env: started by a Settings save before the app's first Enable.\n"
                        "# Enable renders the rest from the template and keeps these values.\n")
            print(f"created {target} (the app has not been enabled yet)", file=sys.stderr)
            print(target, flush=True)

    with open(target) as f:
        existing = f.read().splitlines()

    # Walk the file; for each existing key in kv_map: replace the line
    # (op=set) or skip the line entirely (op=revert). Keys in kv_map
    # not in the file get appended as set; reverts on missing keys are
    # already a no-op.
    new_lines = []
    handled = set()
    for line in existing:
        s = line.rstrip("\r\n")
        if "=" in s and not s.lstrip().startswith("#"):
            k = s.split("=", 1)[0]
            if k in kv_map:
                handled.add(k)
                op = kv_map[k]["op"]
                if op == "revert":
                    # Drop the line entirely. Inheritance restored.
                    continue
                new_lines.append(f"{k}={kv_map[k]['value']}")
                continue
        new_lines.append(s)
    for k, v in kv_map.items():
        if k in handled:
            continue
        if v["op"] == "revert":
            continue   # nothing to delete
        new_lines.append(f"{k}={v['value']}")

    tmp = target + ".tmp"
    with open(tmp, "w") as f:
        f.write("\n".join(new_lines) + "\n")
    os.chmod(tmp, 0o600)
    os.replace(tmp, target)
PYEOF
}

# Internal: docker compose config validates the resulting compose state.
# Catches references to undefined env vars and basic syntax issues
# before any container is touched.
_settings_validate_compose() {
  ( cd "${APPLIANCE_DIR}" && docker compose config >/dev/null 2>&1 )
}

# Internal: which enabled apps declare any of the changed keys?
# One slug per line on stdout.
_settings_dependent_apps() {
  local payload_file="$1"
  python3 - "$payload_file" "${APPLIANCE_DIR}/console/manifests" "${VIBE_DIR}/state.json" <<'PYEOF'
import json, os, sys
payload_path, manifests_dir, state_path = sys.argv[1:4]
with open(payload_path) as f:
    payload = json.load(f)
keys = {c["key"] for c in payload.get("changes", [])}
try:
    with open(state_path) as f:
        state = json.load(f)
except Exception:
    state = {}
enabled = {slug for slug, e in (state.get("apps", {}) or {}).items()
           if e.get("enabled") and e.get("status") != "failed"}

for fname in sorted(os.listdir(manifests_dir)):
    if not fname.endswith(".json"):
        continue
    try:
        with open(os.path.join(manifests_dir, fname)) as f:
            m = json.load(f)
    except Exception:
        continue
    slug = m.get("slug", "")
    if slug not in enabled:
        continue
    declared = set()
    for sec in ("required", "optional"):
        for entry in (m.get("env", {}) or {}).get(sec, []) or []:
            declared.add(entry.get("name", ""))
    if declared & keys:
        print(slug)
PYEOF
}

# Internal: every service the overlay contributes — the merged service
# set minus the core set. Same technique as
# lib/disable-app.sh::_overlay_services, duplicated for the same reason:
# each script has to stand alone on the console's exec path.
#
# Needed because a bare `docker compose ... restart` (no service args)
# restarts EVERY service in the merged project — caddy, postgres, redis,
# duplicati, portainer, emergency-proxy AND the console itself. Since
# settings-save.sh runs as a child of the console process inside
# vibe-console, restarting the console kills this script mid-flight: the
# HTTP response never returns, _settings_wait_health never runs, and the
# rollback path never fires. lib/disable-app.sh carries the identical
# warning about bare `compose stop`.
_settings_app_services() {
  local slug="$1"
  local core_compose="${APPLIANCE_DIR}/docker-compose.yml"
  local overlay="${APPLIANCE_DIR}/apps/${slug}.yml"
  local all_svc core_svc
  # App services = (core + overlay + overrides) minus (core + core override).
  # Both sides must agree on the core file list or the subtraction leaks a
  # core service into the app's list and `disable` stops shared Postgres.
  local -a _all_f _core_f
  compose_files "$slug"; _all_f=( "${COMPOSE_FILES[@]}" )
  compose_files;         _core_f=( "${COMPOSE_FILES[@]}" )
  all_svc="$(docker compose "${_all_f[@]}" config --services 2>/dev/null | sort -u)"
  core_svc="$(docker compose "${_core_f[@]}" config --services 2>/dev/null | sort -u)"
  # An empty core list (docker briefly not answering) would make the
  # subtraction return Postgres, Caddy and the console as this app's own.
  [[ -n "$all_svc" && -n "$core_svc" ]] || return 0
  comm -23 <(printf '%s\n' "$all_svc") <(printf '%s\n' "$core_svc") | tr '\n' ' '
}

# Internal: recreate one app's containers so they pick up the new env.
#
# `docker compose restart` is NOT usable here. Compose resolves env_file
# into the container's environment at CREATE time; `restart` only stops
# and starts the existing container, so it keeps the OLD values. Docker
# documents this, and it meant every Settings save reported success
# while the app carried on running the previous config.
# `up -d --force-recreate` re-reads the env files and rebuilds the
# container — the same reason lib/enable-app.sh always force-recreates.
#
# --no-deps keeps postgres/redis (depends_on targets) from being
# recreated alongside the app.
#
# APP_TAG must be exported before the compose call: the overlays declare
# `image: ...:${APP_TAG:-latest}`, so without it a version-pinned app
# would be silently recreated on :latest.
_settings_restart_app() {
  local slug="$1"
  # A standby's apps stay stopped (Vibe Standby). The setting is saved;
  # the app picks it up when this box is promoted.
  if ( . "${APPLIANCE_DIR}/lib/state.sh" >/dev/null 2>&1; state_standby_mode ); then
    log_info "standby mode: $slug is not restarted; the saved setting applies when this box is promoted" slug="$slug"
    return 0
  fi
  local overlay="${APPLIANCE_DIR}/apps/${slug}.yml"
  [[ -f "$overlay" ]] || { log_warn "no overlay for $slug; skipping restart"; return 0; }

  local services
  services="$(_settings_app_services "$slug")"
  if [[ -z "$services" ]]; then
    log_warn "could not derive service names for $slug; refusing to recreate" \
      "diagnose:sudo docker compose -f ${APPLIANCE_DIR}/docker-compose.yml -f ${overlay} config --services"
    return 1
  fi

  local manifest="${APPLIANCE_DIR}/console/manifests/${slug}.json"
  local tag=""
  if [[ -f "$manifest" ]]; then
    tag="$(python3 - "$manifest" <<'PYEOF' 2>/dev/null
import json, sys
print((json.load(open(sys.argv[1])).get("image") or {}).get("defaultTag", "") or "")
PYEOF
)"
  fi
  tag="$(app_image_tag "$slug" "${tag:-latest}")"
  export APP_TAG="$tag"

  log_step "recreating $slug services for settings save" services="$services" tag="$APP_TAG"
  # shellcheck disable=SC2086
  ( cd "${APPLIANCE_DIR}" && \
    compose_files "$slug" && docker compose "${COMPOSE_FILES[@]}" \
      up -d --force-recreate --no-deps $services \
    >>"$VIBE_LOG_FILE" 2>&1 )
}

# Internal: poll the app's /health endpoint via the console container's
# curl (always available — see lib/enable-app.sh::_wait_for_app_health
# for the same pattern). Default 90s timeout; manifest may override via
# `ui.healthCheckTimeout` on any of the changed fields, otherwise via
# top-level `health_timeout_s`.
_settings_wait_health() {
  local slug="$1"
  local manifest="${APPLIANCE_DIR}/console/manifests/${slug}.json"
  [[ -f "$manifest" ]] || { log_warn "no manifest for $slug"; return 1; }

  # Pass manifest path as argv (not interpolated into the python source)
  # so a path with quotes/special chars can't break the script. Slugs
  # are constrained by the manifest schema regex but defensive is cheap.
  local upstream health timeout_s
  upstream="$(python3 - "$manifest" <<'PYEOF' 2>/dev/null
import json, sys
m = json.load(open(sys.argv[1]))
ms = m.get('routing', {}).get('matchers') or []
print(ms[0]['upstream'] if ms else m['routing']['default_upstream'])
PYEOF
)"
  health="$(python3 - "$manifest" <<'PYEOF' 2>/dev/null
import json, sys
print(json.load(open(sys.argv[1]))['health'])
PYEOF
)"
  # Default matches lib/enable-app.sh and update.sh (120s): a lower one
  # here rolled back settings saves for apps that legitimately take
  # 90-120s to come back — apps that enable and update fine.
  timeout_s="$(python3 - "$manifest" <<'PYEOF' 2>/dev/null
import json, sys
print(json.load(open(sys.argv[1])).get('health_timeout_s', 120))
PYEOF
)"
  timeout_s="${timeout_s:-120}"

  # Empty upstream/health means manifest fields were missing or the
  # python parse failed silently. Probing http:/// would just stall
  # the loop for the full timeout, then trigger a spurious rollback.
  # Bail loudly instead.
  if [[ -z "$upstream" || -z "$health" ]]; then
    log_warn "$slug manifest missing routing.default_upstream or health" \
      "diagnose:python3 -c \"import json; print(json.load(open('${manifest}')))\""
    return 1
  fi

  log_step "waiting for $slug health" upstream="$upstream" path="$health" timeout_s="$timeout_s"

  local deadline=$(( $(date +%s) + timeout_s ))
  while (( $(date +%s) < deadline )); do
    # 200-only via the shared probe (lib/health-probe.sh) — -f alone
    # passed 3xx, declaring a redirecting app healthy right before the
    # save was committed on that basis.
    if probe_health_200 "http://${upstream}${health}"; then
      log_ok "$slug healthy"
      return 0
    fi
    sleep 3
  done
  log_warn "$slug did not respond healthy within ${timeout_s}s"
  return 1
}

# Internal: emit the final result as one line of JSON on stdout. The
# console parses this and surfaces to the operator. Snapshot path is
# included so the operator can manually restore from a known-good
# point if the rollback itself failed (DEGRADED state).
_settings_emit_result() {
  local result="$1" reason="$2" snapshot="$3" affected="$4" detail="${5:-}"
  # affected is newline-separated from the bash here-string. Split on
  # newlines explicitly (not whitespace) so multi-word entries — though
  # slug regex prevents them today — would survive intact.
  # detail (optional): an operator-facing sentence the Settings page shows
  # under the result (what failed and how to fix it).
  python3 - "$result" "$reason" "$snapshot" "$affected" "$detail" <<'PYEOF'
import json, sys
result, reason, snapshot, affected, detail = sys.argv[1:6]
slugs = [s for s in (affected.split('\n') if affected else []) if s]
out = {
  'result':        result,
  'reason':        reason,
  'snapshot':      snapshot,
  'affected_apps': slugs,
}
if detail.strip():
  out['detail'] = detail.strip()
print(json.dumps(out))
PYEOF
}

# Phase 8.5 W-C — provider test endpoints land in console/server.js
# (not here). Session 3 implements: anthropic, email (Resend, Postmark),
# sms (Twilio), llm. Stubbed (501): smtp, textlink. Rate-limited
# 10 req/min/endpoint via in-process Map. See addendum §5 for the spec.

# Special-case save flows (addendum §11) — deferred to v1.2 in this
# substrate. The standard save path (write env, restart, health-check,
# rollback) handles the COMMON case for all four; what's owed is the
# manifest-declared `postSaveJob` dispatcher and the bespoke handlers:
#
#   - ENABLED_STATES on Tax-Research-Chat → trigger corpus-sync
#     background job. Today the standard restart re-indexes the corpus
#     IF the app supports auto-detection. v1.2 wires an explicit
#     postSaveJob: "corpus-sync" dispatcher that calls a long-running
#     job endpoint and surfaces progress in the Settings tab.
#   - Tailscale enable/disable → currently operator runs
#     `bootstrap.sh --tailscale-authkey ...`. Settings-page-driven
#     enable/disable is v1.2 (no Tailscale manifest ui block today).
#   - Console admin password change → password lives in SHARED.env's
#     CONSOLE_ADMIN_PASSWORD. NOT exposed via Settings UI today —
#     operator runs `bootstrap.sh --reset-env` (rotates everything) or
#     hand-edits shared.env + restarts the console.
#   - DNS provider switch → tied to Caddy build (Cloudflare plugin or
#     not). v1.2 surfaces a refusal banner when the operator selects
#     a provider whose plugin isn't in the running Caddy image.

# Standalone? Source siblings.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  set -euo pipefail
  _self_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  APPLIANCE_DIR="${APPLIANCE_DIR:-$(cd "${_self_dir}/.." && pwd)}"
  export APPLIANCE_DIR
  # shellcheck source=/dev/null
  . "${APPLIANCE_DIR}/lib/log.sh"
  # shellcheck source=/dev/null
  . "${APPLIANCE_DIR}/lib/secrets.sh"
  # shellcheck source=/dev/null
  . "${APPLIANCE_DIR}/lib/health-probe.sh"
  log_init
  log_set_phase "settings-save"

  case "${1:-}" in
    snapshot) settings_snapshot_env ;;
    restore)  settings_restore_env "${2:?usage: settings-save.sh restore <snap_dir>}" ;;
    apply)
      # Console-driven save. The /api/v1/settings/save handler spawns
      # us with a temp JSON payload and parses the single JSON line
      # written by _settings_emit_result on stdout. settings_save_apply
      # exits 0 on saved, 1 on rolled-back/degraded — propagate that.
      settings_save_apply "${2:?usage: settings-save.sh apply <payload.json>}"
      ;;
    *)
      cat <<EOF >&2
Usage: $0 <command> [args]
  snapshot                  Write a timestamped env snapshot, print the path.
  restore <snap_dir>        Restore env files from a prior snapshot.
  apply <payload.json>      Apply a settings-save payload (console-driven).
EOF
      exit 1
      ;;
  esac
fi
