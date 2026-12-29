#!/usr/bin/env bash
# lib/enable-app.sh — bring one app online.
#
# Idempotency: re-runnable on a healthy app (no-op-ish — env file
#   preserved, DB already exists, compose `up -d` keeps running
#   containers) AND on a partially-failed enable (resume from wherever
#   we got to).
# Reverse: lib/disable-app.sh.
#
# Single entry point: enable_app SLUG.
#
# Sequence per docs/PLAN.md §3:
#   1. Read manifest, validate.
#   2. Render /opt/vibe/env/<slug>.env from env-templates/per-app/<slug>.env.tmpl,
#      preserving any existing per-app secrets.
#   3. Pull the per-app images.
#   4. Create/align the per-app Postgres database & role (db-bootstrap.sh).
#   5. docker compose ... up -d for the app's services.
#   6. Poll the app's manifest.health endpoint until 200, with a 90s timeout.
#   7. Re-render and reload Caddyfile so the app's vhost is live.
#   8. Update state.apps.<slug>.

# shellcheck shell=bash
# Depends on:
#   lib/log.sh         — logging
#   lib/state.sh       — state file IO
#   lib/secrets.sh     — secrets_get
#   lib/db-bootstrap.sh — db_bootstrap_for_app
#   lib/render-caddyfile.sh — render_caddyfile, reload_caddyfile

VIBE_DIR="${VIBE_DIR:-/opt/vibe}"
VIBE_ENV_DIR="${VIBE_ENV_DIR:-${VIBE_DIR}/env}"

# When invoked as a script (rather than sourced from bootstrap.sh),
# pull our siblings in so the function bodies have what they need. The
# console's POST /api/v1/enable/:slug exercises this path.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  set -euo pipefail
  _self_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  APPLIANCE_DIR="${APPLIANCE_DIR:-$(cd "${_self_dir}/.." && pwd)}"
  export APPLIANCE_DIR
  # Own log file, so an app's failure is not buried in bootstrap.log. Only a
  # default: a caller that exports VIBE_LOG_FILE (bootstrap.sh) keeps its own.
  # Not exported, so scripts started from here still use their own logs.
  VIBE_LOG_FILE="${VIBE_LOG_FILE:-${VIBE_LOG_DIR:-${VIBE_DIR}/logs}/enable-app.log}"
  VIBE_LOG_PHASE="${VIBE_LOG_PHASE:-enable-app}"
  # shellcheck source=/dev/null
  for _f in log.sh compose-files.sh state.sh secrets.sh health-probe.sh identity-check.sh db-bootstrap.sh render-caddyfile.sh render-haproxy.sh lan-only-cookies.sh; do
    . "${_self_dir}/${_f}"
  done
  log_init
fi

# The one definition of an operator-owned env key (see the file header).
if ! declare -F operator_owned_keys >/dev/null 2>&1; then
  # shellcheck source=/dev/null
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/operator-keys.sh"
fi

# The compose pull for an app's services, as one command pull_watched can
# run and stop. It runs in a background subshell, so the cd does not leak.
_enable_pull() {
  local slug="$1"; shift
  cd "$APPLIANCE_DIR" && compose_files "$slug" && \
    docker compose "${COMPOSE_FILES[@]}" pull --include-deps ${_ENABLE_PULL_POLICY:-} "$@"
}

# enable_app <slug>
enable_app() {
  local slug="${1:-}"
  [[ -n "$slug" ]] || die "enable_app: slug required"
  [[ -n "${APPLIANCE_DIR:-}" ]] || die "enable_app: APPLIANCE_DIR not set"
  # A standby must not run apps: enabling one here would start a second
  # live copy of the firm's data. This is the host-side gate; the console
  # refuses too, but bootstrap, update.sh and `vibe enable` all land here.
  if state_standby_mode; then
    log_error "refusing to enable $slug: this box is a standby" slug="$slug"
    printf 'ERROR: %s cannot be enabled on a standby.\n  cause: this box is in standby mode (Vibe Standby), so its apps stay stopped.\n  fix: enable the app on the primary; it follows at the next sync.\n  fix: to make this box live, open the console, choose Standby, then Promote.\n' "$slug" >&2
    return 1
  fi
  # Private app images: use the stored GitHub token for every pull and
  # `docker run` below, not only the compose ones.
  registry_auth_env

  local manifest="${APPLIANCE_DIR}/console/manifests/${slug}.json"
  local env_tmpl="${APPLIANCE_DIR}/env-templates/per-app/${slug}.env.tmpl"
  local overlay="${APPLIANCE_DIR}/apps/${slug}.yml"
  local env_out="${VIBE_ENV_DIR}/${slug}.env"

  [[ -f "$manifest" ]] || die "manifest not found: $manifest"
  # Refuse a unit this appliance does not install. A Sentinel module lives in
  # a different compose project on a different network with its own Postgres,
  # Redis and ingress; running it through this path would render an env file
  # from a template that does not exist and then `compose up` a service name
  # that is not in our project. Say which installer owns it instead.
  local _runtime
  _runtime="$(python3 -c "
import json
print((json.load(open('${manifest}')).get('runtime') or 'appliance'))
" 2>/dev/null || echo appliance)"
  if [[ "$_runtime" != "appliance" ]]; then
    log_error "$slug is a '${_runtime}' unit - this appliance does not install it"
    log_error "         Its installer owns its lifecycle, images, ingress and upgrade gate."
    log_error "         Fix: use the Security & Compliance section of the admin Apps tab,"
    log_error "              or run the ${_runtime} installer directly on this host."
    die "refusing to enable a ${_runtime} unit from the appliance path"
  fi

  [[ -f "$env_tmpl" ]] || die "env template not found: $env_tmpl"
  [[ -f "$overlay" ]]  || die "compose overlay not found: $overlay"

  # Source shared.env BEFORE pre-flight so POSTGRES_USER /
  # POSTGRES_PASSWORD / REDIS_PASSWORD / ENCRYPTION_KEY / JWT_SECRET
  # are available to the env renderer dry-run check.
  # shellcheck source=/dev/null
  set -a; . "${VIBE_ENV_DIR}/shared.env"; set +a

  # Pre-flight every check we can do without mutating state. If
  # anything fails — manifest invalid, core container down, postgres
  # unreachable, env template would render with unfilled @MARKER@'s,
  # required app-specific env not satisfied — REFUSE to proceed.
  # Pre-flight runs before any _state_app_set call so a failed check
  # leaves state untouched and the operator can fix the underlying
  # cause and retry.
  log_step "pre-flight check for $slug"
  if ! _preflight_enable "$slug" "$manifest" "$env_tmpl" "$overlay"; then
    die "pre-flight failed for $slug. Fix the errors above and re-run; state was NOT modified."
  fi
  log_ok "pre-flight passed"

  # --dry-run short-circuits here — caller wanted to know "would this
  # work?" not "make it so." No state mutation, no containers touched.
  if [[ "${ENABLE_DRY_RUN:-0}" == "1" ]]; then
    log_ok "dry-run: would proceed to enable. No changes made to state, env files, or containers."
    return 0
  fi

  log_step "enabling app" slug="$slug"
  _state_app_set "$slug" enabled true status enabling

  # Compute the service names declared by this app's overlay so
  # `compose pull/up` only touches them — bare `compose up` would
  # touch every core service too, including duplicati/portainer
  # the operator may have intentionally stopped.
  local services
  services="$(_app_services "$manifest")"
  [[ -n "$services" ]] || die "could not derive service names from manifest routing for $slug"

  # Every service the overlay contributes, not just the proxied ones.
  # `compose up <proxied>` starts the rest via depends_on, so `$services`
  # is the right argument for pull/up — but it is the WRONG argument for
  # `compose logs` on failure. vibe-ai-router is the case that proved it:
  # its migrations run in the gateway container, which nothing proxies,
  # so a bad DATABASE_URL failed the enable with "dependency failed to
  # start" and the log dump (scoped to the console) printed nothing at
  # all, hiding the actual `password authentication failed` error.
  # Falls back to the routing-derived list if compose can't parse the
  # merged file — an empty log list would be worse than a partial one.
  local log_services
  log_services="$(_overlay_services "$slug")"
  [[ -n "$log_services" ]] || log_services="$services"

  # 1. Render per-app env file (idempotent, preserves existing secrets).
  log_step "rendering ${slug}.env"
  _render_app_env "$slug" "$manifest" "$env_tmpl" "$env_out" \
    || { _state_app_set "$slug" status failed error "env render failed"; \
         die "Could not render $env_out"; }

  # 2. Pull images for the overlay. --include-deps pulls services that
  # the named services depend on (e.g. vibe-connect-client depends_on
  # vibe-connect-server, so both get pulled). Without this, the chown
  # step at 4b can't read the server image's USER directive — docker
  # inspect on a not-yet-pulled image returns empty Config.User and
  # the helper falls back to root, leaving the bind mount with wrong
  # ownership when compose later auto-pulls the server.
  log_step "pulling images for $slug" services="$services"
  local default_tag
  default_tag="$(_manifest_field "$manifest" 'data["image"]["defaultTag"]')"
  # An app that was rolled back stays on its rollback image (app_image_tag).
  local run_tag
  run_tag="$(app_image_tag "$slug" "$default_tag")"
  export APP_TAG="$run_tag"
  # Output is captured as well as logged, so the failure can say WHY
  # (private image without a token, revoked token, missing image, rate
  # limit) instead of guessing.
  # VIBE_ENABLE_SKIP_PULL_IF_PRESENT=1 means "use the images on this box".
  # Bootstrap sets it: re-running setup or updating the appliance must not
  # move an app to a newer version. That is update.sh's job, which takes a
  # database backup first and can roll back.
  # A promote sets it too (the standby's place step): the standby pulled the primary's exact images by digest
  # at every sync and tagged them. When all of them are here, use them:
  # no registry round trip while the firm is down, and no newer "latest"
  # than the primary ran.
  # "Here" means the exact image the primary ran: when the copy's manifest
  # (VIBE_EXPECTED_IMAGES) names a digest for an image's repository, the
  # local image must carry that digest; a stale tag left by a failed pull
  # does not count.
  local _have_all=0 _imgs
  if [[ "${VIBE_ENABLE_SKIP_PULL_IF_PRESENT:-0}" == "1" || "$run_tag" != "$default_tag" ]]; then
    _imgs="$(cd "$APPLIANCE_DIR" && compose_files "$slug" && docker compose "${COMPOSE_FILES[@]}" config --images 2>/dev/null)" || _imgs=""
    # shellcheck disable=SC2086
    if [[ -n "$_imgs" ]] && python3 "${APPLIANCE_DIR}/lib/images_ready.py" "${VIBE_EXPECTED_IMAGES:-}" $_imgs
    then _have_all=1; fi
  fi
  if (( ! _have_all )) && [[ "$run_tag" != "$default_tag" ]]; then
    log_warn "$slug was rolled back, but its rollback image is no longer on this box; starting the current version instead" slug="$slug"
    run_tag="$default_tag"
    export APP_TAG="$run_tag"
  fi
  # Only some images are missing (a tier added by an appliance update, say):
  # fetch those and leave the ones here alone. Not for a promote, where an
  # image that is here but is not the primary's must be fetched again.
  local _ENABLE_PULL_POLICY=""
  if [[ "${VIBE_ENABLE_SKIP_PULL_IF_PRESENT:-0}" == "1" && -z "${VIBE_EXPECTED_IMAGES:-}" ]] \
     && docker compose pull --help 2>/dev/null | grep -q -- '--policy'; then
    _ENABLE_PULL_POLICY="--policy=missing"
  fi
  local _pull_out
  _pull_out="$(mktemp)"
  # shellcheck disable=SC2086  # $services is a list
  if (( _have_all )); then
    log_info "every image for $slug is already on this box; not contacting the registry" slug="$slug"
  # pull_watched (lib/compose-files.sh) stops and retries a stalled
  # download; an enable started from the console would otherwise hang.
  elif ! pull_watched "$_pull_out" _enable_pull "$slug" $services; then
    cat "$_pull_out" >>"$VIBE_LOG_FILE" 2>/dev/null || true
    local _hint
    _hint="$(pull_failure_hint "$_pull_out")"
    rm -f "$_pull_out"
    _state_app_set "$slug" status failed error "image pull failed: ${_hint}"
    die "Image pull failed for $slug: ${_hint}" \
        "Diagnose: sudo grep -iE 'denied|unauthorized|manifest|error' $VIBE_LOG_FILE | tail -20. Then retry the enable."
  fi
  cat "$_pull_out" >>"$VIBE_LOG_FILE" 2>/dev/null || true
  rm -f "$_pull_out"

  # 3. Database (only if the manifest declares one).
  local db_name db_user db_pass
  db_name="$(_manifest_field "$manifest" 'data.get("database",{}).get("name","")')"
  db_user="$(_manifest_field "$manifest" 'data.get("database",{}).get("user","")')"
  if [[ -n "$db_name" && -n "$db_user" ]]; then
    db_pass="$(_extract_db_password "$env_out")"
    [[ -n "$db_pass" ]] || die "could not extract per-app DB password from $env_out"
    # An app with a restricted second role gets a database without the
    # Postgres image's extras: those let every role create things.
    local app_db_user app_db_pass
    app_db_user="$(_manifest_field "$manifest" 'data.get("database",{}).get("appUser","")')"
    db_bootstrap_for_app "$slug" "$db_name" "$db_user" "$db_pass" ${app_db_user:+clean} \
      || { _state_app_set "$slug" status failed error "db bootstrap failed"; \
           die "DB bootstrap failed for $slug. See $VIBE_LOG_FILE."; }

    # Optional second role for the running app (manifest database.appUser).
    if [[ -n "$app_db_user" ]]; then
      app_db_pass="$(_extract_app_db_password "$env_out")"
      [[ -n "$app_db_pass" ]] || die "could not extract the restricted role's DB password from $env_out" \
        "The env template for $slug must carry APP_DATABASE_URL=@APP_DATABASE_URL@."
      db_bootstrap_app_role "$slug" "$db_name" "$db_user" "$app_db_user" "$app_db_pass" \
        || { _state_app_set "$slug" status failed error "restricted DB role failed"; \
             die "Could not create the restricted database role for $slug. See $VIBE_LOG_FILE."; }
    fi
  else
    log_info "no database section in manifest; skipping DB bootstrap" slug="$slug"
  fi

  # 4. (No explicit migration step on enable — the per-app env file
  # ships `MIGRATIONS_AUTO=true` so the app self-migrates on its
  # first boot. update.sh uses explicit migrations on the update path
  # because it has the rollback safety net of a pre-update DB dump;
  # enable doesn't have that, and a wrong manifest.migrations.command
  # would unrecoverably fail every first-enable.)

  # 4b. Pre-create + chown the per-app data directory so a non-root
  # container user (e.g. vibe-connect-server runs as uid 10001) can
  # write into the bind-mounted volume. Without this, Docker creates
  # the host path as root:root on first volume mount and the container
  # crashes with EACCES on first mkdir of a sub-directory.
  _seed_app_data_dirs "$slug" "$manifest" \
    || log_warn "could not pre-seed data dirs for $slug; container may hit EACCES" slug="$slug"

  # 5. Bring up the app's services (only theirs — bare `up -d` would
  # un-stop core services the operator may have manually stopped).
  log_step "starting containers for $slug" services="$services"
  # Tee compose output to BOTH the log file AND stderr so the runToggle
  # endpoint surfaces it in the app card. Previously this used a bare
  # pipeline followed by `if (( PIPESTATUS[0] != 0 ))`, but with
  # `errexit + pipefail` (set by bootstrap.sh and by enable-app.sh's
  # own standalone wrapper) a failed compose-up triggers errexit on
  # the pipeline and kills the (sub)shell BEFORE the if-check runs —
  # so the log-dump branch was never reached. Wrapping in `|| { ... }`
  # puts the pipeline in an OR-list, which suppresses errexit, and
  # routes failure into the same handler intentionally.
  #
  # --force-recreate: compose's env-file change-detection is unreliable
  # across versions — we hit this on 2026-05-14 when the URL-prefix
  # change re-rendered every per-app env (VITE_BASE_PATH=/vibe-tb/ →
  # /tb/) but the running containers kept the old bundle baked in.
  # Symptom: blank page, SPA fetching /vibe-<slug>/* paths that no
  # longer route. _render_app_env always writes a fresh env file
  # (either changed or byte-identical merge), so we may as well always
  # recreate — the cost is one container restart per app per bootstrap,
  # which is the price the addendum-promoted env reconciliation pays
  # anyway. Without this, recreate happens "sometimes" and operators
  # can't predict it.
  # shellcheck disable=SC2086
  {
    ( cd "$APPLIANCE_DIR" && \
        compose_files "$slug" && docker compose "${COMPOSE_FILES[@]}" up -d --force-recreate $services ) \
      2>&1 | tee -a "$VIBE_LOG_FILE" >&2
  } || {
    _state_app_set "$slug" status failed error "compose up failed"
    {
      printf '\n========================================\n'
      printf '== Container logs (last 50 lines)\n'
      printf '== from: docker compose -f %s -f apps/%s.yml logs --tail=50 %s\n' \
        "docker-compose.yml" "$slug" "$log_services"
      printf '========================================\n'
    } >&2
    # shellcheck disable=SC2086
    ( cd "$APPLIANCE_DIR" && compose_files "$slug" && docker compose "${COMPOSE_FILES[@]}" logs --tail=50 --no-color $log_services ) \
      2>&1 | tee -a "$VIBE_LOG_FILE" >&2 || true
    printf '========================================\n\n' >&2
    die "Could not bring up $slug. See compose output and container logs above."
  }

  # 6. Wait for the app's /health (manifest.health). We use Caddy's
  # internal address rather than the public URL so we don't depend on
  # DNS being healthy yet.
  if ! _wait_for_app_health "$slug" "$manifest"; then
    _state_app_set "$slug" status failed error "health check timeout"
    # Visible divider so the operator scanning the toggle output can
    # find the actual container logs amid the bash trace. The runToggle
    # endpoint captures stderr verbatim and surfaces it in the app card,
    # so this banner shows up in the UI too — not just enable-app.log.
    {
      printf '\n========================================\n'
      printf '== Container logs (last 50 lines)\n'
      printf '== from: docker compose -f %s -f apps/%s.yml logs --tail=50 %s\n' \
        "docker-compose.yml" "$slug" "$log_services"
      printf '========================================\n'
    } >&2
    # shellcheck disable=SC2086
    ( cd "$APPLIANCE_DIR" && compose_files "$slug" && docker compose "${COMPOSE_FILES[@]}" logs --tail=50 --no-color $log_services ) \
      2>&1 | tee -a "$VIBE_LOG_FILE" >&2 || true
    printf '========================================\n\n' >&2
    local _health_timeout
    _health_timeout="$(_manifest_field "$manifest" 'data.get("health_timeout_s", 120)')"
    _health_timeout="${_health_timeout:-120}"
    die "App $slug did not become healthy within ${_health_timeout}s. See container logs above."
  fi

  # 6a. Probe any manifest-declared extra health targets (tiers that
  # nothing reverse-proxies, so step 6 never touches them). Fatal for
  # the same reason step 6 is: the appliance does not report an app as
  # running until every surface it declares answers.
  if ! _wait_for_extra_health "$slug" "$manifest"; then
    _state_app_set "$slug" status failed error "extra health check timeout"
    {
      printf '\n========================================\n'
      printf '== Container logs (last 50 lines)\n'
      printf '== from: docker compose -f %s -f apps/%s.yml logs --tail=50 %s\n' \
        "docker-compose.yml" "$slug" "$log_services"
      printf '========================================\n'
    } >&2
    # shellcheck disable=SC2086
    ( cd "$APPLIANCE_DIR" && compose_files "$slug" && docker compose "${COMPOSE_FILES[@]}" logs --tail=50 --no-color $log_services ) \
      2>&1 | tee -a "$VIBE_LOG_FILE" >&2 || true
    printf '========================================\n\n' >&2
    die "App $slug came up but one of its declared health targets never answered. See container logs above."
  fi

  # 6b. Run the manifest's seed command (if any) once. Some upstream
  # apps ship migrations and admin-user seeds as separate invocations
  # — Vibe-TB does this: MIGRATIONS_AUTO=true runs migrations on
  # container start, but the admin-user seed (server/src/seed.ts) is
  # a separate `node dist/seed.js`. Without this step, the operator
  # sees admin/admin1234 in the First-login info card and gets
  # "invalid credentials" because the user row was never inserted.
  # State.apps.<slug>.seeded gates re-runs (true → skip).
  _run_app_seed_if_needed "$slug" "$manifest" \
    || log_warn "seed for $slug did not complete; check container logs and re-run manually if login fails" slug="$slug"

  # 6b. The app is up and healthy on the env file step 1 rendered: its
  # labels are now APPLIED. Record them so the Caddy render below, the
  # tunnel and the console serve exactly these names.
  _persist_applied_labels "$slug"

  # 7. Re-render Caddyfile and reload Caddy so the new vhost goes live.
  log_step "re-rendering Caddyfile to include $slug"
  render_caddyfile \
    || { _state_app_set "$slug" status failed error "caddy render failed"; \
         die "Could not re-render Caddyfile."; }
  reload_caddyfile \
    || { _state_app_set "$slug" status failed error "caddy reload failed"; \
         die "Could not reload Caddy."; }

  # 8. Phase 8.5 W-D — re-render emergency-proxy haproxy.cfg so the new
  # app's emergencyPort gets a frontend. Non-fatal: emergency access is
  # a fallback path, not a hard requirement for app enable.
  if declare -F render_haproxy >/dev/null; then
    log_step "re-rendering emergency-proxy haproxy.cfg"
    render_haproxy \
      || log_warn "haproxy.cfg re-render failed; emergency access for $slug not yet available. Run: sudo bash /opt/vibe/appliance/lib/render-haproxy.sh"
  fi

  # 8a. An identity provider (provides: ["identity"]) is only useful if
  # other products can reach it the way they will: Authentik at /auth/
  # and the broker at /vibe-auth/ through Caddy. Check the render just
  # reloaded and both health paths. Not fatal - the provider itself is
  # up - but loud, with the step to take, and recorded on the card.
  local identity_problems=""
  if declare -F identity_routes_problems >/dev/null && \
     [[ "$(_manifest_field "$manifest" '"identity" in (data.get("provides") or [])')" == "True" ]]; then
    log_step "checking $slug's /auth/ and /vibe-auth/ routes"
    identity_problems="$(identity_routes_problems "$manifest" "$VIBE_CADDYFILE")"
    if [[ -n "$identity_problems" ]]; then
      while IFS= read -r _p; do log_error "$slug: $_p"; done <<<"$identity_problems"
      log_error "Diagnose: sudo grep -n 'auth' /opt/vibe/data/caddy/Caddyfile; sudo docker logs --tail 40 $slug"
      log_error "Fix:      re-run sudo bash /opt/vibe/appliance/bootstrap.sh (re-renders Caddy); if the broker is down, Disable then Enable $slug"
    else
      log_ok "$slug answers at /auth/ and /vibe-auth/ through Caddy's routes"
    fi
  fi

  _state_app_set "$slug" enabled true status running image_tag "$run_tag"
  # Clear any stale failure messages from a prior enable attempt. Without
  # this the admin card renders a "compose up failed" banner alongside
  # the running badge after a successful retry, because _state_app_set
  # only merges keys — it never removes them.
  _state_app_clear_keys "$slug" error update_error swap_dirty db_dirty update_interrupted
  if [[ -n "$identity_problems" ]]; then
    _state_app_set "$slug" error "routes: $(head -1 <<<"$identity_problems")"
  fi

  # 8b. Vibe Auth (single sign-on). Two directions, both non-fatal — SSO
  # is additive and a product must come up on local sign-in regardless:
  #   - enabling vibe-auth itself → register every enabled sso.capable
  #     product (writes its VIBE_OIDC_* block, recreates it, provisions
  #     its break-glass admin; NEVER touches VIBE_AUTH_MODE — D11);
  #   - enabling an sso.capable product while vibe-auth is up → register
  #     just that product.
  # lib/identity.sh is the single owner of that logic; it is also what the
  # console's Identity panel spawns, so "enable" and "Fix" converge.
  if [[ -x "${APPLIANCE_DIR}/lib/identity.sh" || -f "${APPLIANCE_DIR}/lib/identity.sh" ]]; then
    local _va_state
    _va_state="$(python3 -c "import json;print('1' if (json.load(open('${VIBE_STATE_FILE}')).get('apps',{}).get('vibe-auth',{}).get('enabled')) else '0')" 2>/dev/null || echo 0)"
    local _sso_capable
    _sso_capable="$(_manifest_field "$manifest" 'str(bool((data.get("sso") or {}).get("capable"))).lower()' 2>/dev/null || echo false)"
    if [[ "$slug" == "vibe-auth" ]]; then
      log_step "registering enabled SSO-capable products with vibe-auth"
      bash "${APPLIANCE_DIR}/lib/identity.sh" register-all 2>&1 | tee -a "$VIBE_LOG_FILE" >&2 \
        || log_warn "some products could not be registered with vibe-auth; use the console Identity panel → Fix, or: sudo vibe identity register <slug>"
    elif [[ "$_va_state" == "1" ]] && { [[ "$_sso_capable" == "true" ]] || [[ -n "$(_extract_env_value "${VIBE_ENV_DIR}/${slug}.env" VIBE_OIDC_CLIENT_ID)" ]]; }; then
      # Declared in the manifest, OR registered before (client id still in
      # the env): disabling a product drops its broker registration and
      # keeps the env block, so a re-enable must re-register — also for an
      # app known only through runtime detection. Without this its panel
      # card said "registered" against a client the broker no longer had.
      log_step "registering $slug with vibe-auth"
      bash "${APPLIANCE_DIR}/lib/identity.sh" register "$slug" 2>&1 | tee -a "$VIBE_LOG_FILE" >&2 \
        || log_warn "$slug is running on local sign-in; vibe-auth registration failed. Fix: console Identity panel → Fix, or: sudo vibe identity register $slug"
    fi
  fi

  # Refresh /opt/vibe/CREDENTIALS.txt so apps whose first-login secrets
  # are generated at enable time (e.g. vibe-ai-router's
  # ROUTER_ADMIN_PASSWORD) land in the operator's archived credentials
  # file too. Without this call, bootstrap's phase_credentials writes
  # CREDENTIALS.txt before any app is enabled, and post-bootstrap enables
  # (the common case — admin toggles apps from the console) leave their
  # generated keys only in /opt/vibe/env/<slug>.env. The admin
  # first-login card always reads the live env file at request time, but
  # operators expect a single printed/saved copy of every credential —
  # secrets_write_credentials' PER-APP FIRST LOGIN section is what makes
  # that true (it reads each manifest's firstLogin.passwordEnvKey).
  #
  # Non-fatal: this is an archival nicety. A re-render failure shouldn't
  # mark the enable as failed.
  if declare -F secrets_write_credentials >/dev/null; then
    secrets_write_credentials \
      || log_warn "could not refresh ${VIBE_DIR}/CREDENTIALS.txt; re-run sudo bash ${APPLIANCE_DIR}/bootstrap.sh to refresh"
  fi

  # If the tunnel is active AND this app declares an extra subdomain
  # (e.g. vibe-connect's client portal at client.<domain>), warn the
  # operator that the tunnel's ingress + CNAME are stale until
  # cloudflared-up.sh re-runs. Caddy's vhost for the extra subdomain
  # IS live (step 7 above re-rendered + reloaded), but the tunnel
  # only learns about new hostnames at provision time — the wizard
  # bundles enable-app + cloudflared-up, the per-app toggle on the
  # admin card does not. Without this hint, the operator sees
  # "vibe-connect is up" and is then baffled when client.<domain>
  # 404s at the Cloudflare edge.
  _warn_if_tunnel_ingress_stale "$slug" "$manifest"

  log_ok "$slug is up"
}

# Emit a recovery hint when an app that needs its own public hostname
# is enabled but the tunnel hasn't been re-provisioned yet. No-op when
# the tunnel isn't active, or when the app is simply path-mounted under
# the existing tunnel FQDN (nothing new for the tunnel to learn). Pure
# diagnostic: never fails enable, just logs.
_warn_if_tunnel_ingress_stale() {
  local slug="$1" manifest="$2"
  local appliance_env="${VIBE_ENV_DIR}/appliance.env"
  [[ -f "$appliance_env" ]] || return 0

  # Tunnel only matters if explicitly enabled in appliance.env. Any
  # other value (false, empty, hand-edited typo) skips the warning.
  local tunnel_enabled
  tunnel_enabled="$(grep -m1 '^CLOUDFLARE_TUNNEL_ENABLED=' "$appliance_env" 2>/dev/null | cut -d= -f2- || true)"
  tunnel_enabled="${tunnel_enabled#\"}"; tunnel_enabled="${tunnel_enabled%\"}"
  tunnel_enabled="${tunnel_enabled#\'}"; tunnel_enabled="${tunnel_enabled%\'}"
  [[ "$tunnel_enabled" == "true" ]] || return 0

  # List every hostname the TUNNEL would have to learn for this app.
  # lib/vibe_hosts.py is the same host map infra/cloudflared-up.sh builds
  # its ingress from, so the two cannot disagree. Empty list → the app is
  # path-mounted under the existing main host and the tunnel already
  # routes it; nothing to warn about.
  #
  # The list covers the primary host (subdomain-per-app mode, and
  # rootServedOnly apps in EITHER mode — Caddy gives those their own
  # vhost even in single-host, so enabling e.g. vibe-1099 or
  # vibe-ai-router while the tunnel is up produces a live vhost with no
  # CNAME and no ingress rule) plus every public extra surface.
  local pending_hosts routing_mode
  pending_hosts="$(python3 "${APPLIANCE_DIR}/lib/vibe_hosts.py" \
      --state "$VIBE_STATE_FILE" --env-dir "$VIBE_ENV_DIR" \
      --manifests "$(dirname "$manifest")" \
      list tunnel --slug "$slug" 2>/dev/null | paste -sd, - || true)"
  routing_mode="$(python3 "${APPLIANCE_DIR}/lib/vibe_hosts.py" \
      --state "$VIBE_STATE_FILE" --env-dir "$VIBE_ENV_DIR" \
      get routing-mode 2>/dev/null || true)"
  [[ -n "$pending_hosts" ]] || return 0

  log_warn "$slug needs public hostname(s) the Cloudflare Tunnel does not know about yet. enable-app re-rendered Caddy (so the vhost is live on the LAN) but does NOT refresh the tunnel's ingress or CNAMEs. Requests from the public internet will fail to resolve until you re-provision." \
    slug="$slug" \
    pending_hosts="$pending_hosts" \
    routing_mode="$routing_mode" \
    "diagnose:dig +short ${pending_hosts%%,*}   # NXDOMAIN until re-provisioned" \
    "fix:click Re-provision in Configuration → Network → Cloudflare Tunnel, or run: sudo bash ${APPLIANCE_DIR}/infra/cloudflared-up.sh"
}

# Pre-flight enable validator. Returns 0 if every check passes; non-
# zero with detailed log messages if any fail. NEVER mutates state —
# the caller is the only one allowed to flip status=enabling, and
# only after pre-flight returns 0.
#
# Catches the failure modes the appliance has historically leaked into
# half-mutated state:
#
#   - manifest invalid JSON / missing required fields
#   - env template that references markers the renderer can't fill
#     (e.g. operator added a custom @SOMETHING@ that's not wired in)
#   - core stack not running (operator manually stopped postgres etc.)
#   - postgres / redis not accepting connections
#   - vibe_net network removed
#
# After a failed pre-flight the operator sees the specific list of
# what's wrong, fixes it, retries — no state cleanup needed.
_preflight_enable() {
  local slug="$1" manifest="$2" env_tmpl="$3" overlay="$4"
  local errors=0

  # 1. Manifest is valid JSON + has the schema-required fields.
  if ! python3 -c "import json; json.load(open('$manifest'))" >/dev/null 2>&1; then
    log_error "preflight FAIL: manifest is not valid JSON" file="$manifest"
    ((errors++)) || true
  else
    local missing
    missing="$(python3 - "$manifest" <<'PYEOF'
import json, sys
m = json.load(open(sys.argv[1]))
required = ['schemaVersion','slug','displayName','description',
            'image','subdomain','ports','routing','env','health']
print(','.join([k for k in required if k not in m]))
PYEOF
)"
    if [[ -n "$missing" ]]; then
      log_error "preflight FAIL: manifest missing required fields" missing="$missing"
      ((errors++)) || true
    fi
  fi

  # 2. Compose overlay + env template files exist (already checked
  # before pre-flight runs, but redundant defense is cheap here).
  [[ -f "$overlay" ]]  || { log_error "preflight FAIL: overlay missing" file="$overlay"; ((errors++)) || true; }
  [[ -f "$env_tmpl" ]] || { log_error "preflight FAIL: env template missing" file="$env_tmpl"; ((errors++)) || true; }

  # 3. Core containers required for the enable flow are running.
  # docker-bootstrap, network discovery, env file mount all assume
  # these. Pre-flight is faster than discovering it 30 seconds in.
  local c missing_containers=""
  for c in vibe-postgres vibe-redis vibe-console vibe-caddy; do
    if ! docker ps --filter "name=^${c}$" --filter status=running -q 2>/dev/null | grep -q .; then
      missing_containers+=" $c"
    fi
  done
  if [[ -n "$missing_containers" ]]; then
    log_error "preflight FAIL: core container(s) not running:$missing_containers"
    log_error "         fix: cd /opt/vibe/appliance && sudo docker compose up -d"
    ((errors++)) || true
  fi

  # 4. Postgres accepts connections (catches "container is up but
  # the daemon is still starting" — bootstrap usually waits, but a
  # console-spawned enable might race).
  if [[ "$missing_containers" != *vibe-postgres* ]]; then
    if ! docker exec vibe-postgres pg_isready -U "${POSTGRES_USER:-postgres}" >/dev/null 2>&1; then
      log_error "preflight FAIL: postgres is not yet accepting connections"
      log_error "         fix: wait 10 seconds and retry, or restart the container"
      ((errors++)) || true
    fi
  fi

  # 5. Redis is reachable with our password (catches a half-rotated
  # REDIS_PASSWORD where the redis container has the old value but
  # shared.env has the new one).
  if [[ "$missing_containers" != *vibe-redis* && -n "${REDIS_PASSWORD:-}" ]]; then
    if ! docker exec -e RP="$REDIS_PASSWORD" vibe-redis sh -c \
         'redis-cli -a "$RP" ping 2>/dev/null' 2>/dev/null | grep -q PONG; then
      log_error "preflight FAIL: redis ping with shared.env's password failed"
      log_error "         fix: check that REDIS_PASSWORD in /opt/vibe/env/shared.env"
      log_error "              matches what the redis container booted with."
      ((errors++)) || true
    fi
  fi

  # 6. vibe_net network exists.
  if ! docker network inspect vibe_net >/dev/null 2>&1; then
    log_error "preflight FAIL: vibe_net network missing"
    log_error "         fix: cd /opt/vibe/appliance && sudo docker compose up -d"
    ((errors++)) || true
  fi

  # 7. Required Postgres extensions are available on the shared
  # cluster. Manifest declares `requiredExtensions` (e.g.
  # vibe-tax-research's hybrid retrieval needs `vector` + `pg_search`).
  # If the operator has overridden the postgres image to one that
  # doesn't ship them, the app's first migration would fail mid-run
  # with a confusing "extension X is not available" error AFTER the
  # container had already created roles + spent time pulling. Catch
  # it here and turn the failure into a clean preflight FAIL with a
  # pointer at the right config knob.
  if [[ "$missing_containers" != *vibe-postgres* ]]; then
    local req_exts
    req_exts="$(_manifest_field "$manifest" '" ".join(data.get("requiredExtensions") or [])')"
    if [[ -n "$req_exts" ]]; then
      local missing_exts="" ext
      for ext in $req_exts; do
        # Whitelist extension name shape — protects the SQL
        # interpolation below from a malicious manifest, and catches
        # typos at lint time.
        case "$ext" in
          [a-z_]*) ;;
          *)
            log_error "preflight FAIL: invalid requiredExtensions entry '$ext' (lowercase letters / digits / underscores only)"
            ((errors++)) || true
            continue
            ;;
        esac
        if ! docker exec vibe-postgres psql -U "${POSTGRES_USER:-postgres}" -tA -c \
               "SELECT 1 FROM pg_available_extensions WHERE name = '$ext';" 2>/dev/null \
               | grep -q '^1$'; then
          missing_exts+=" $ext"
        fi
      done
      if [[ -n "$missing_exts" ]]; then
        log_error "preflight FAIL: postgres image lacks required extension(s):$missing_exts"
        log_error "         The appliance's shared Postgres (vibe-postgres) must ship the"
        log_error "         extensions declared in $slug's manifest.requiredExtensions."
        log_error "         Default image in docker-compose.yml is"
        log_error "             paradedb/paradedb:0.23.2-pg16"
        log_error "         which provides vector + pg_search. If your docker-compose.yml"
        log_error "         has a different postgres image, switch back to ParadeDB or"
        log_error "         pick another distribution that includes:$missing_exts"
        log_error "         Diagnose: sudo docker exec vibe-postgres psql -U postgres -c \\"
        log_error "                   \"SELECT name FROM pg_available_extensions ORDER BY 1;\""
        ((errors++)) || true
      fi
    fi
  fi

  # 7b. Hard app dependencies (manifest.requiredApps). Unlike
  # optionalDepends, these are enforced: the app treats the dependency as
  # fatal, so letting the enable proceed only converts a clear refusal
  # into a container that boots, throws, and restarts forever while the
  # operator reads Docker logs looking for the cause.
  #
  # vibe-1040 is the case. Its env schema requires a non-empty
  # VIBE_AI_TOKEN, which _render_app_env can only mint by talking to a
  # RUNNING vibe-ai-router console. With the router down, the token
  # renders empty, the config parse throws at import time, and every
  # container in the set - api, worker, and the migration one-shot -
  # exits immediately. Checking here costs one state read plus one HTTP
  # probe and produces a sentence naming the app to turn on first.
  #
  # Both halves matter: `enabled` alone is a stale claim after a crash,
  # and a health probe alone can't distinguish "never installed" from
  # "installed and briefly restarting". They are reported separately.
  local required_apps
  required_apps="$(_manifest_field "$manifest" '" ".join(data.get("requiredApps") or [])')"
  if [[ -n "$required_apps" ]]; then
    local dep dep_manifest dep_enabled dep_upstream dep_health
    for dep in $required_apps; do
      dep_manifest="${APPLIANCE_DIR}/console/manifests/${dep}.json"
      if [[ ! -f "$dep_manifest" ]]; then
        log_error "preflight FAIL: $slug requires app '$dep', which has no manifest in this appliance"
        log_error "         This is a packaging bug, not something you can fix on the host."
        log_error "         Diagnose: ls ${APPLIANCE_DIR}/console/manifests/"
        ((errors++)) || true
        continue
      fi
      dep_enabled="$(python3 -c "
import json
try:
    s = json.load(open('${VIBE_STATE_FILE}'))
    print(s.get('apps', {}).get('${dep}', {}).get('enabled', False))
except Exception:
    print(False)
" 2>/dev/null)"
      if [[ "$dep_enabled" != "True" ]]; then
        log_error "preflight FAIL: $slug requires $dep, which is not enabled"
        log_error "         $slug will not start without it (its manifest lists $dep"
        log_error "         under requiredApps). For the AI router, the appliance mints"
        log_error "         the app's router token during enable; for Vibe Auth, the app"
        log_error "         is registered for sign-in during enable. Neither can happen"
        log_error "         while $dep is off."
        log_error "         Fix:  enable $dep from the admin Apps tab, wait for it to"
        log_error "               report healthy, then enable $slug."
        log_error "         Or:   sudo bash ${APPLIANCE_DIR}/lib/enable-app.sh $dep"
        ((errors++)) || true
        continue
      fi
      # Enabled per state.json - now confirm it actually answers. Probe
      # the same way _wait_for_app_health does (through the console
      # container, which is always up and on vibe_net) so we don't add a
      # dependency on the host having curl.
      dep_upstream="$(_manifest_field "$dep_manifest" 'next((m["upstream"] for m in (data["routing"].get("matchers") or []) if m.get("name") == "api"), data["routing"]["default_upstream"])')"
      dep_health="$(_manifest_field "$dep_manifest" 'data["health"]')"
      if [[ -n "$dep_upstream" && -n "$dep_health" ]]; then
        if ! probe_health_200 "http://${dep_upstream}${dep_health}"; then
          log_error "preflight FAIL: $slug requires $dep, which is enabled but not answering ${dep_upstream}${dep_health}"
          log_error "         Enabling $slug now would mint no token and fail the same way."
          log_error "         Diagnose: sudo docker logs --tail 40 ${dep_upstream%:*}"
          log_error "         Fix:      wait for $dep to finish starting, or Disable then"
          log_error "                   Enable it from the admin Apps tab, then retry."
          ((errors++)) || true
        fi
      fi
    done
  fi

  # 8. Env render dry-run — does the template have any @MARKER@s the
  # renderer doesn't fill? This is the bug class that historically
  # bit Vibe-Payroll (SECRETS_ENCRYPTION_KEY), Vibe-MyBooks
  # (PLAID_ENCRYPTION_KEY), Vibe-Tax-Research (MASTER_KEY +
  # JWT_REFRESH_SECRET), Vibe-TB (DB_HOST/PORT/NAME/USER/PASSWORD),
  # and the SPA assets (VITE_BASE_PATH). Pre-flight catches them
  # before the app boots and crashes.
  local check_path
  check_path="$(mktemp -t "vibe-preflight-${slug}.XXXXXX")"
  if RENDER_CHECK_ONLY=1 _render_app_env "$slug" "$manifest" "$env_tmpl" "$check_path" "${VIBE_ENV_DIR}/${slug}.env" >/dev/null 2>&1; then
    local unfilled
    unfilled="$(grep -oE '@[A-Z_][A-Z_0-9]*@' "$check_path" 2>/dev/null | sort -u | tr '\n' ' ')"
    if [[ -n "$unfilled" ]]; then
      log_error "preflight FAIL: env template has unsubstituted markers: $unfilled"
      log_error "         the renderer (lib/enable-app.sh _render_app_env) doesn't"
      log_error "         know how to fill these. Either add the substitution to the"
      log_error "         renderer, or remove the marker from the template."
      ((errors++)) || true
    fi
    # 8b. Settings the app cannot start without (ui.requiredBeforeEnable).
    # Checked against what the app WOULD start with: this dry-run render
    # (template + values already saved in Settings), then appliance.env for
    # a field that lives there. Refusing here, before any image pull or
    # container start, replaces a container that throws "X: required" and
    # restarts forever (Vibe Portal without SMTP_HOST / EMAIL_FROM). A
    # field hidden by its showIf / hideIf does not count.
    # Fail CLOSED: errexit is off inside this function (it runs under
    # `if ! _preflight_enable`), so a crashed check must count as a failure
    # rather than read as "nothing missing".
    local missing_required=""
    if ! missing_required="$(_required_before_enable_missing "$manifest" "$check_path" "${VIBE_ENV_DIR}/appliance.env")"; then
      log_error "preflight FAIL: could not check the settings $slug needs before it can start (its manifest's env / ui block could not be read)"
      log_error "         This is a packaging bug, not something you can fix on the host."
      log_error "         Diagnose: python3 -m json.tool ${manifest} >/dev/null"
      ((errors++)) || true
    elif [[ -n "$missing_required" ]]; then
      local _rbe_name _rbe_cat
      _rbe_name="$(_manifest_field "$manifest" 'data.get("displayName") or data.get("slug")')"
      log_error "preflight FAIL: $_rbe_name cannot start until these settings are filled in:"
      local _rbe_label _rbe_key
      while IFS=$'\t' read -r _rbe_cat _rbe_label _rbe_key; do
        [[ -n "$_rbe_label" ]] && log_error "         - ${_rbe_label} (Settings → Apps → ${_rbe_name} → ${_rbe_cat})"
      done <<<"$missing_required"
      log_error "         Common cause: this is the first Enable and they have not been saved yet."
      log_error "         Fix: open Settings → Apps → ${_rbe_name}, fill them in, Save, then Enable again."
      if [[ -f "${VIBE_ENV_DIR}/${slug}.env" ]]; then
        log_error "         Diagnose: sudo grep -E '^($(cut -f3 <<<"$missing_required" | paste -sd'|' -))=' ${VIBE_ENV_DIR}/${slug}.env"
      else
        log_error "         (No settings have been saved for it yet: ${VIBE_ENV_DIR}/${slug}.env does not exist.)"
      fi
      ((errors++)) || true
    fi
  else
    log_error "preflight FAIL: env template render produced no output"
    ((errors++)) || true
  fi
  rm -f "$check_path"

  return "$errors"
}

# _required_before_enable_missing <manifest> <rendered-env> <appliance-env>
# Prints one line per env entry the manifest marks ui.requiredBeforeEnable
# whose value is empty in what the app would start with:
#   <category> TAB <label> TAB <KEY>
# The value comes from the rendered per-app env, then (for a field that
# lives in appliance.env: ui.appliance "shared" / "both") appliance.env.
# A field whose showIf does not match, or whose hideIf does, is skipped:
# the page hides it, so it cannot be required. Prints nothing when every
# required field is set.
_required_before_enable_missing() {
  python3 - "$1" "$2" "$3" <<'PYEOF'
import json, sys
manifest_path, rendered_path, appliance_path = sys.argv[1:4]
def parse(path):
    rows = {}
    try:
        with open(path) as f:
            for line in f:
                s = line.strip()
                if not s or s.startswith("#") or "=" not in s:
                    continue
                k, v = s.split("=", 1)
                v = v.strip()
                if len(v) >= 2 and v[0] == v[-1] and v[0] in "'\"":
                    v = v[1:-1]
                rows[k] = v
    except OSError:
        pass
    return rows
m = json.load(open(manifest_path))
rendered, appliance = parse(rendered_path), parse(appliance_path)
env = m.get("env") or {}
entries = [e for e in (env.get("required") or []) + (env.get("optional") or [])
           if isinstance(e, dict) and e.get("name")]
by_name = {e["name"]: e for e in entries}
# What the app starts with: compose loads appliance.env first and the
# per-app file last, so a per-app line wins even when blank. A shared /
# both field falls back to appliance.env only when the per-app file has no
# line for it.
def value(e):
    k, ui = e["name"], e.get("ui") or {}
    if k in rendered or ui.get("appliance") not in ("shared", "both"):
        return (rendered.get(k) or "").strip()
    return (appliance.get(k) or "").strip()
# A dependency resolves like the Settings page: this app's value, then
# appliance.env (a per-app field may depend on an appliance-wide toggle).
def dep(k):
    e = by_name.get(k)
    v = value(e) if e else (rendered.get(k) or "").strip()
    return v or (appliance.get(k) or "").strip()
# JSON true/false compare as "true"/"false", as on the page.
def norm(w):
    return ("true" if w else "false") if isinstance(w, bool) else str(w)
def match(got, want):
    return got in [norm(w) for w in want] if isinstance(want, list) else got == norm(want)
for e in entries:
    ui = e.get("ui") or {}
    if not ui.get("requiredBeforeEnable"):
        continue
    if any(not match(dep(k), w) for k, w in (ui.get("showIf") or {}).items()):
        continue
    if any(match(dep(k), w) for k, w in (ui.get("hideIf") or {}).items()):
        continue
    if not value(e):
        print("\t".join([ui.get("category") or "Application", ui.get("label") or e["name"], e["name"]]))
PYEOF
}

# Service names this app declares — same shape as update.sh's
# _app_services. Extracts service:port pairs from manifest routing
# so the convention isn't tied to slug suffix patterns.
_app_services() {
  local manifest="$1"
  python3 - "$manifest" <<'PYEOF'
import json, re, sys
with open(sys.argv[1]) as f:
    m = json.load(f)
upstream_re = re.compile(r"^([a-z0-9.-]+):\d+$")
seen = []
def add(spec):
    if not spec: return
    mm = upstream_re.match(spec)
    if mm and mm.group(1) not in seen:
        seen.append(mm.group(1))
routing = m.get("routing", {})
add(routing.get("default_upstream", ""))
for matcher in routing.get("matchers", []) or []:
    add(matcher.get("upstream", ""))
print(" ".join(seen))
PYEOF
}

# Every service the overlay contributes — the merged service list minus
# the core one. Same helper (and same rationale) as the copy in
# lib/disable-app.sh: duplicated rather than cross-sourced so each script
# stays standalone for the console's exec path. Used here only for
# diagnostics, so a failure to parse degrades to the routing-derived
# list rather than aborting the enable.
_overlay_services() {
  local slug="$1"
  local core_compose="${APPLIANCE_DIR}/docker-compose.yml"
  local overlay="${APPLIANCE_DIR}/apps/${slug}.yml"
  [[ -f "$overlay" ]] || return 0
  local all_svc core_svc
  # App services = (core + overlay + overrides) minus (core + core override).
  # Both sides must agree on the core file list or the subtraction leaks a
  # core service into the app's list and `disable` stops shared Postgres.
  local -a _all_f _core_f
  compose_files "$slug"; _all_f=( "${COMPOSE_FILES[@]}" )
  compose_files;         _core_f=( "${COMPOSE_FILES[@]}" )
  all_svc="$(docker compose "${_all_f[@]}" config --services 2>/dev/null | sort -u)"
  core_svc="$(docker compose "${_core_f[@]}" config --services 2>/dev/null | sort -u)"
  [[ -n "$all_svc" && -n "$core_svc" ]] || return 0
  comm -23 <(printf '%s\n' "$all_svc") <(printf '%s\n' "$core_svc") | tr '\n' ' '
}

_manifest_has_migrations() {
  local manifest="$1"
  python3 -c "
import json, sys
m = json.load(open('${manifest}'))
sys.exit(0 if m.get('migrations',{}).get('command') else 1)
"
}

# Run the manifest's migration command from the new image, with the
# appliance env files mounted. Used by enable-app and update.sh both;
# behaviour is identical so an enable on a fresh DB lands the same
# schema an update would.
_run_migrations() {
  local slug="$1" manifest="$2" tag="$3"
  local server_image migration_cmd
  server_image="$(_manifest_field "$manifest" 'data["image"]["server"]')"
  migration_cmd="$(_manifest_field "$manifest" '" ".join(data["migrations"]["command"])')"

  # shellcheck disable=SC2086
  docker run --rm \
    --network vibe_net \
    --env-file "${VIBE_ENV_DIR}/shared.env" \
    --env-file "${VIBE_ENV_DIR}/${slug}.env" \
    "${server_image}:${tag}" \
    $migration_cmd >>"$VIBE_LOG_FILE" 2>&1
}

# --- helpers -----------------------------------------------------------

# _manifest_field <path> <python expression operating on `data`>
#
# The expression is eval'd with an explicit globals dict. `json` is
# included because several call sites need json.dumps to round-trip a
# list out of the manifest (see _run_app_seed_if_needed). Without it
# those raise NameError, the command substitution yields an empty
# string, and the caller silently degrades — which is how the vibe-tb
# admin-user seed stopped running, making the documented first login
# return "invalid credentials".
_manifest_field() {
  local file="$1" expr="$2"
  python3 - "$file" "$expr" <<'PYEOF'
import json, sys
with open(sys.argv[1]) as f:
    data = json.load(f)
result = eval(sys.argv[2], {"data": data, "json": json})
if result is None:
    sys.exit(0)
print(result)
PYEOF
}

# {surface name: "https://<label>.<domain>"} for every extra surface in a
# vibe_hosts.py plan-app document; "{}" when there is no plan or domain.
# Feeds the @SURFACE_URL_<NAME>@ markers in _render_app_env.
_surface_urls_json() {
  local plan="$1" domain="$2"
  if [[ -z "$plan" || -z "$domain" ]]; then
    echo '{}'
    return 0
  fi
  python3 -c 'import json, sys
try:
    extras = (json.loads(sys.argv[1]) or {}).get("extras") or {}
except ValueError:
    extras = {}
print(json.dumps({n: "https://%s.%s" % (l, sys.argv[2]) for n, l in extras.items() if l}, sort_keys=True))' "$plan" "$domain" 2>/dev/null || echo '{}'
}

# Same as _manifest_field, for a JSON document held in a string (e.g. the
# output of `lib/vibe_hosts.py plan-app`). Prints nothing when the string
# is empty or not JSON.
_json_field() {
  local doc="$1" expr="$2"
  [[ -n "$doc" ]] || return 0
  python3 - "$doc" "$expr" <<'PYEOF'
import json, sys
try:
    data = json.loads(sys.argv[1])
except ValueError:
    sys.exit(0)
result = eval(sys.argv[2], {"data": data, "json": json})
if result is None:
    sys.exit(0)
print(result)
PYEOF
}

# Render a per-app env file from the template.
#   Markers replaced:
#     @ALLOWED_ORIGIN@   resolved subdomain URL
#     @DATABASE_URL@     postgresql://... (preserves existing password)
#     @APP_DATABASE_URL@ the same database as the restricted role
#                        (manifest database.appUser); blank without one
#     @REDIS_URL@        redis://...
#
# Idempotent: if env_out already exists, the DB password embedded in its
# DATABASE_URL is preserved. Other lines (operator-edited values like
# ANTHROPIC_API_KEY) are also preserved by merging the new render with
# the existing file: anything in the existing file but NOT in the
# template is kept; anything in the template wins for keys it touches.
# Run the manifest's optional `seed` command exactly once per install.
# Triggered from enable-app.sh after _wait_for_app_health succeeds.
#
# Manifest shape:
#   "seed": {
#     "command":     ["node", "dist/seed.js"],
#     "description": "Inserts the default admin user."
#   }
#
# Idempotency: state.apps.<slug>.seeded is set to "true" on success.
# Re-running enable on an already-seeded app is a no-op for this step.
# The bash `_state_app_set <slug> seeded true` writes the flag.
#
# Failure semantics: if the seed command exits non-zero, log a warning
# and return non-zero so the caller can flag it — but don't `die` and
# tear down the enable. The app is healthy; it just lacks the seed
# user. The admin can run the seed manually via:
#   sudo docker exec <container> <command>
# (the diagnostic docker-exec hint shows up in enable-app.log).
_run_app_seed_if_needed() {
  local slug="$1" manifest="$2"

  # Manifests without a seed block: nothing to do.
  local has_seed
  has_seed="$(_manifest_field "$manifest" '"yes" if "seed" in data and isinstance(data["seed"], dict) and data["seed"].get("command") else ""')"
  [[ "$has_seed" != "yes" ]] && return 0

  # Already seeded? state.apps.<slug>.seeded == "True" (python's bool repr
  # via _state_get → "True" / "False" / empty).
  local seeded
  seeded="$(python3 -c "
import json
try:
    s = json.load(open('${VIBE_STATE_FILE}'))
    print(s.get('apps', {}).get('${slug}', {}).get('seeded', False))
except Exception:
    print(False)
" 2>/dev/null)"
  if [[ "$seeded" == "True" ]]; then
    log_info "seed already ran for $slug; skipping" slug="$slug"
    return 0
  fi

  # Resolve the target container — prefer the api matcher's upstream
  # (the server tier) over default_upstream, which by convention points
  # at the client tier (nginx serving the SPA bundle) and doesn't have
  # node / dist/seed.js on it. Every Vibe app's manifest names its
  # server-tier matcher `api`; fall back to default_upstream for any
  # future manifest without that convention so the helper stays generic.
  # NB: _manifest_field runs the expression through eval(), which only
  # accepts a single expression — keep this on one line (see the
  # IndentationError caveat in _wait_for_app_health).
  local upstream container
  upstream="$(_manifest_field "$manifest" 'next((m["upstream"] for m in (data["routing"].get("matchers") or []) if m.get("name") == "api"), data["routing"]["default_upstream"])')"
  container="${upstream%:*}"
  [[ -n "$container" ]] || { log_warn "could not resolve seed target container" slug="$slug"; return 1; }

  # Pull the command into a bash array via python so multi-arg commands
  # with spaces, quotes, etc. survive intact. Python writes one arg per
  # line; mapfile reconstructs the array. Equivalent to xargs but with
  # JSON-correct quote handling.
  local seed_cmd_json
  seed_cmd_json="$(_manifest_field "$manifest" 'json.dumps(data["seed"]["command"])')"
  local -a seed_cmd
  mapfile -t seed_cmd < <(python3 -c "
import json, sys
for x in json.loads(sys.argv[1]):
    print(x)
" "$seed_cmd_json")
  [[ ${#seed_cmd[@]} -gt 0 ]] || { log_warn "seed command is empty" slug="$slug"; return 1; }

  log_step "running seed for $slug" container="$container" cmd="${seed_cmd[*]}"
  if docker exec "$container" "${seed_cmd[@]}" >>"$VIBE_LOG_FILE" 2>&1; then
    log_ok "seed completed for $slug"
    _state_app_set "$slug" seeded true
    return 0
  fi
  # On failure, surface what to run by hand.
  log_warn "seed exited non-zero — manual recovery: sudo docker exec $container ${seed_cmd[*]}" slug="$slug"
  return 1
}

# Pre-create and chown the bind-mount source directories under
# /opt/vibe/data/apps/<slug>/ so the container's runtime user can write
# to them. Without this, Docker auto-creates bind-mount source paths as
# root:root and any non-root container user (most upstream images
# nowadays) crashes with EACCES on first mkdir.
#
# Strategy: resolve the server image's runtime UID:GID, mkdir the
# top-level /opt/vibe/data/apps/<slug>/ if missing, and chown -R it.
# The recursive chown is safe because the path is owned exclusively by
# this app (appliance convention; data dirs are bind-mounted from
# /opt/vibe/data/apps/<slug>/...). If the image runs as root (USER not
# set or set to 0), the chown is a no-op and we skip it cleanly.
#
# Idempotent: re-running on an already-correct tree is a fast no-op
# (chown -R only writes inodes whose ownership actually changes on
# modern filesystems, and even on older ones the operation is harmless).
_seed_app_data_dirs() {
  local slug="$1" manifest="$2"
  local data_dir="${VIBE_DIR}/data/apps/${slug}"

  # manifest.dataOwner short-circuits the image-derived uid. Declared by
  # an app whose containers do NOT all run as the same user but DO share
  # one bind-mounted data directory: reading the SERVER image's USER
  # would leave every other container in the set locked out of the
  # directory it also has to write. vibe-1040 is the case - a Node api and
  # a Python sidecar, different base images, different baked-in uids, both
  # reading and writing the encrypted blob store. Its overlay pins every
  # service to this same uid:gid with a compose `user:` key, so the pin
  # and this chown are two halves of one decision and must agree.
  local declared_owner
  declared_owner="$(_manifest_field "$manifest" 'data.get("dataOwner","")')"
  if [[ -n "$declared_owner" ]]; then
    if [[ ! "$declared_owner" =~ ^[0-9]+:[0-9]+$ ]]; then
      log_warn "manifest dataOwner '$declared_owner' is not <uid>:<gid>; falling back to the image's USER" slug="$slug"
      declared_owner=""
    else
      mkdir -p "$data_dir"
      local sub_declared
      while IFS= read -r sub_declared; do
        [[ -n "$sub_declared" ]] && mkdir -p "$sub_declared"
      done < <(_collect_bind_mount_sources "$slug")
      log_step "ensuring $data_dir is owned by $declared_owner (manifest dataOwner)"
      chown -R "$declared_owner" "$data_dir" || { log_warn "chown failed on $data_dir" uid_gid="$declared_owner"; return 1; }
      return 0
    fi
  fi

  local server_image
  server_image="$(_manifest_field "$manifest" 'data["image"]["server"]')"
  if [[ -z "$server_image" ]]; then
    log_info "no manifest.image.server; skipping data-dir chown" slug="$slug"
    return 0
  fi

  # Tag to inspect — match what compose uses (manifest defaultTag).
  local default_tag
  default_tag="$(_manifest_field "$manifest" 'data["image"]["defaultTag"]')"
  default_tag="${default_tag:-latest}"
  local image="${server_image}:${default_tag}"

  # Defense in depth: if step 2's pull missed this image (e.g. an
  # older overlay where --include-deps didn't propagate, or an image
  # listed in compose only as a depends_on target), pull it now.
  # docker inspect on a missing image returns empty Config.User which
  # falls back to root in _image_uid_gid, leaving the bind mount with
  # wrong ownership. Pulling here costs ~10s once and is idempotent.
  if ! docker image inspect "$image" >/dev/null 2>&1; then
    log_step "pulling $image to read its USER directive"
    if ! docker pull "$image" >>"$VIBE_LOG_FILE" 2>&1; then
      log_warn "could not pull $image; UID will fall back to root and bind mount may end up with wrong ownership" image="$image"
    fi
  fi

  # Pre-create every bind-mount source path declared in the overlay
  # under /opt/vibe/data/apps/<slug>/. Without this, docker auto-
  # creates the missing host paths as root:root at compose-up time;
  # the chown -R below only walks what already exists, so the
  # auto-created subdirs stay root-owned and the non-root container
  # user crashes with EACCES on first mkdir inside the volume
  # (originally surfaced via vibe-tx-converter PDF upload).
  mkdir -p "$data_dir"
  local sub
  while IFS= read -r sub; do
    [[ -n "$sub" ]] && mkdir -p "$sub"
  done < <(_collect_bind_mount_sources "$slug")

  local uid_gid
  uid_gid="$(_image_uid_gid "$image")"
  if [[ -z "$uid_gid" || "$uid_gid" == "0:0" ]]; then
    log_info "image runs as root; no chown needed" slug="$slug" image="$image"
    return 0
  fi

  log_step "ensuring $data_dir is owned by $uid_gid (image $image)"
  chown -R "$uid_gid" "$data_dir" \
    || { log_warn "chown failed on $data_dir" uid_gid="$uid_gid"; return 1; }
  return 0
}

# Enumerate bind-mount source paths under /opt/vibe/data/apps/<slug>/
# from the app's overlay file. Used by _seed_app_data_dirs to pre-create
# subdirs before chown -R, so docker doesn't auto-create them as
# root:root at compose-up time.
#
# Emits one absolute host path per line on stdout. Matches volume
# entries shaped like "  - /opt/vibe/data/apps/<slug>/<sub>:<...>"
# and ignores comment lines.
_collect_bind_mount_sources() {
  local slug="$1"
  local overlay="${APPLIANCE_DIR}/apps/${slug}.yml"
  [[ -f "$overlay" ]] || return 0
  grep -E "^[[:space:]]*-[[:space:]]+${VIBE_DIR}/data/apps/${slug}/[^:[:space:]]+:" "$overlay" \
    | sed -E "s|^[[:space:]]*-[[:space:]]+(${VIBE_DIR}/data/apps/${slug}/[^:[:space:]]+):.*$|\1|" \
    | sort -u
}

# Resolve the runtime UID:GID for a Docker image.
#   - empty USER directive            → 0:0 (root)
#   - numeric USER ("1000" or "1:2")  → returned verbatim (single → both)
#   - named USER ("vibe", "node")     → resolved by running `id -u && id -g`
#                                        in a one-shot container with the
#                                        image's default entrypoint replaced
#                                        by sh, so we don't trigger the app's
#                                        own startup logic.
# Always echoes "<uid>:<gid>" — falls back to 0:0 on any error so the
# caller can tell "skip chown" from "actually root."
_image_uid_gid() {
  local image="$1"
  local user
  user="$(docker inspect "$image" --format '{{.Config.User}}' 2>/dev/null || true)"
  if [[ -z "$user" ]]; then
    printf '0:0'
    return 0
  fi
  if [[ "$user" =~ ^[0-9]+(:[0-9]+)?$ ]]; then
    if [[ "$user" == *:* ]]; then
      printf '%s' "$user"
    else
      printf '%s:%s' "$user" "$user"
    fi
    return 0
  fi
  # Named user — resolve via the image. --entrypoint sh skips the app's
  # actual entrypoint (e.g. server boot) so we don't pay startup cost
  # or trigger env validation.
  local out
  out="$(docker run --rm --entrypoint sh "$image" -c 'id -u; id -g' 2>/dev/null || true)"
  local uid gid
  uid="$(echo "$out" | sed -n '1p' | tr -d '[:space:]')"
  gid="$(echo "$out" | sed -n '2p' | tr -d '[:space:]')"
  if [[ -z "$uid" || -z "$gid" ]]; then
    log_warn "could not resolve UID:GID for $image (got user=$user); falling back to root" image="$image"
    printf '0:0'
    return 0
  fi
  printf '%s:%s' "$uid" "$gid"
}

# Env keys the manifest declares as inherited from appliance.env
# (`from: "appliance:<KEY>"`), one per line. Empty for no manifest.
_inherited_env_keys() {
  local manifest="${1:-}"
  [[ -n "$manifest" && -f "$manifest" ]] || return 0
  python3 - "$manifest" <<'PYEOF' 2>/dev/null | tr -d '\r' || true
import json, sys
env = (json.load(open(sys.argv[1])).get("env") or {})
for section in ("required", "optional"):
    for e in (env.get(section) or []):
        if isinstance(e, dict) and e.get("name") and str(e.get("from") or "").startswith("appliance:"):
            print(e["name"])
PYEOF
}

# _merge_env_render <existing-env> <new-render> <manifest>
# Rewrites <new-render> in place. See the rules below.
# Merge with the existing file:
#   - keys the new render lacks are carried forward (ANTHROPIC_API_KEY
#     and similar optional settings);
#   - operator-owned keys (lib/operator-keys.sh: the manifest's Tier-1
#     per-app Settings fields) keep the EXISTING value even when the
#     template also sets them, unless that value is EMPTY: a field the
#     operator cleared falls back to the template default, which is the
#     only way back to it (per-app fields have no Revert button). The template value is only the first-render
#     default; the operator owns the key after that. Without this, every
#     re-render (enable, bootstrap, routing change) reset those settings
#     to the template default: Vibe 1099's VIBE_OIDC_REQUIRE_MFA_AMR,
#     Vibe Time & Billing's SMTP and storage settings, Vibe Recap's
#     model settings. Trade-off: a changed template default for such a
#     key reaches only fresh installs.
#   - identity-owned keys keep the EXISTING value whatever the template
#     says: VIBE_AUTH_MODE (set from the console's Single sign-on panel or
#     `vibe identity mode`) and the broker's registration block
#     (lib/identity.sh _id_write_env_block). They used to survive only
#     because no template happened to name them; the first template to
#     document `VIBE_AUTH_MODE=local` would have dropped that product out
#     of oidc_only on every enable, bootstrap and routing change. A host or
#     routing change still reaches them: enable_app re-registers the
#     product afterwards, which rewrites the block.
_merge_env_render() {
  local src="$1" tmp="$2" manifest="$3"
  [[ -f "$src" ]] || return 0
  python3 - "$src" "$tmp" "$(operator_owned_keys "$manifest")" "$(_inherited_env_keys "$manifest")" <<'PYEOF'
import sys
def parse(path):
    rows = {}
    with open(path) as f:
        for line in f:
            s = line.strip()
            if not s or s.startswith("#") or "=" not in s: continue
            k, v = s.split("=", 1)
            rows[k] = v
    return rows

old = parse(sys.argv[1])
new = parse(sys.argv[2])
owned = set(k.strip() for k in (sys.argv[3] if len(sys.argv) > 3 else "").split("\n") if k.strip())
# Owned by the Single sign-on panel / lib/identity.sh, never by a template.
owned |= {"VIBE_AUTH_MODE", "VIBE_OIDC_ISSUER", "VIBE_OIDC_INTERNAL_BASE", "VIBE_OIDC_CLIENT_ID",
          "VIBE_OIDC_CLIENT_SECRET", "VIBE_OIDC_PUBLIC_URL", "VIBE_OIDC_IDP_NAME"}
merged_lines = []
for line in open(sys.argv[2]).read().splitlines():
    s = line.strip()
    if s and not s.startswith("#") and "=" in s:
        k = s.split("=", 1)[0]
        if k in owned and old.get(k, "") != "":
            line = f"{k}={old[k]}"
    merged_lines.append(line)
new_keys = set(new.keys())
# Keys the MANIFEST declares as inherited from appliance.env
# (`from: "appliance:<KEY>"`, which compose loads before this file). A
# blank value for such a key left over from an older template (where the
# line was live) must not be carried forward: `KEY=` here would mask the
# appliance's saved value with an empty one. The set comes from the
# manifest, not from `# KEY=` comment lines in the template: a template
# documents many keys that way (ANTHROPIC_API_KEY, SMTP_PASS) for which a
# blank per-app line is the operator's deliberate "not for this app"
# override, and that must survive a re-render like any other value.
inherited = set(k.strip() for k in (sys.argv[4] if len(sys.argv) > 4 else "").split("\n") if k.strip())
extras = []
for k, v in old.items():
    if k not in new_keys:
        if v == "" and k in inherited:
            print("[merge] dropping blank %s from the previous render: the manifest inherits it from appliance.env, and a blank here would mask the appliance value" % k, file=sys.stderr)
            continue
        if v == "" and k == "VIBE_AI_TOKEN":
            continue  # written blank by older versions; see _render_app_env
        extras.append(f"{k}={v}")
if extras:
    merged_lines.append("")
    merged_lines.append("# --- preserved from previous render ---")
    merged_lines += extras
with open(sys.argv[2], "w") as f:
    f.write("\n".join(merged_lines) + "\n")
PYEOF
}

# Record the labels the last _render_app_env rendered for (its
# APPLIED_PRIMARY_LABEL / APPLIED_EXTRAS_JSON) in state.apps.<slug>.
# Called by enable_app once the app is healthy; never from a check-render.
# The label is stored as a JSON string on purpose: _state_app_set turns the
# bare words "true"/"false" into booleans, and both are valid DNS labels.
APPLIED_PRIMARY_LABEL=""
APPLIED_EXTRAS_JSON=""
_persist_applied_labels() {
  local slug="$1"
  [[ -n "$APPLIED_PRIMARY_LABEL" ]] || return 0
  _state_app_set_json "$slug" subdomain "\"${APPLIED_PRIMARY_LABEL}\"" 2>/dev/null || \
    log_warn "could not persist the applied subdomain to state for $slug; the console and the next Caddy render use the desired label instead" \
      "diagnose:sudo python3 -m json.tool ${VIBE_STATE_FILE}" \
      "fix:sudo bash ${APPLIANCE_DIR}/lib/enable-app.sh $slug"
  if [[ -n "$APPLIED_EXTRAS_JSON" ]]; then
    _state_app_set_json "$slug" subdomains "$APPLIED_EXTRAS_JSON" 2>/dev/null || \
      log_warn "could not persist extra-surface labels to state for $slug; the console and the next Caddy render use the desired labels instead" \
        "diagnose:sudo python3 -m json.tool ${VIBE_STATE_FILE}" \
        "fix:sudo bash ${APPLIANCE_DIR}/lib/enable-app.sh $slug"
  fi
}

_app_is_enabled() {
  python3 - "$VIBE_STATE_FILE" "$1" <<'PYEOF'
import json, sys
try:
    with open(sys.argv[1]) as f:
        on = json.load(f).get("apps", {}).get(sys.argv[2], {}).get("enabled") is True
except (OSError, ValueError):
    on = False
sys.exit(0 if on else 1)
PYEOF
}

_render_app_env() {
  # $5 (src) is the EXISTING env file to preserve values from; defaults
  # to $out for the real enable path, where they are the same file. The
  # preflight check-render passes a temp $out plus the real file as src —
  # with RENDER_CHECK_ONLY=1 so the render also skips its side effect
  # (minting a router token that would be discarded with the temp file);
  # the applied labels are only ever persisted by enable_app itself, via
  # _persist_applied_labels, once the app is healthy.
  local slug="$1" manifest="$2" tmpl="$3" out="$4"
  local src="${5:-$4}"

  local mode domain tunnel_subdomain ip allowed_origin vite_base_path session_secure
  local staff_app_url client_portal_url surface_urls_json="{}"
  mode="$(python3 -c "import json;print(json.load(open('${VIBE_STATE_FILE}')).get('config',{}).get('mode','lan'))")"
  domain="$(python3 -c "import json;print(json.load(open('${VIBE_STATE_FILE}')).get('config',{}).get('domain',''))")"

  # Host labels come from lib/vibe_hosts.py — the one hostname resolver
  # the Caddy renderer, the Cloudflare Tunnel provisioner, doctor and the
  # console all read.
  #
  # tunnel_subdomain is the MAIN host label (state.config.tunnel_subdomain,
  # default 'vibe', with the appliance HOST_TAG on the default).
  #
  # plan-app gives this app's DESIRED labels: the operator's per-app
  # override — VIBE_APP_SUBDOMAIN for the primary host,
  # VIBE_APP_SUBDOMAIN_<NAME> for an extra surface, set via Settings →
  # Network — wins verbatim; otherwise the manifest default with the
  # HOST_TAG. Overrides are read from $src — the CURRENT env file, before
  # this render overwrites it. They aren't in the env template, so the
  # render's merge step (below) carries them forward on every re-render.
  #
  # The labels are then persisted to state.apps.<slug>.subdomain /
  # .subdomains as the APPLIED labels. The resolver serves applied labels,
  # so Caddy and the tunnel keep answering at exactly the name this env
  # file was rendered for, even if a later re-enable fails half-way.
  local -a _vibe_hosts=(python3 "${APPLIANCE_DIR}/lib/vibe_hosts.py"
                        --state "$VIBE_STATE_FILE" --env-dir "$VIBE_ENV_DIR"
                        --manifests "$(dirname "$manifest")")
  tunnel_subdomain="$("${_vibe_hosts[@]}" get main-label 2>/dev/null || true)"
  [[ -n "$tunnel_subdomain" ]] || tunnel_subdomain="vibe"

  local host_plan eff_subdomain client_subdomain_label routing_mode
  host_plan="$("${_vibe_hosts[@]}" plan-app "$slug" --app-env "$src" 2>/dev/null || true)"
  eff_subdomain="$(_json_field "$host_plan" 'data["primary"]')"
  # The client-portal surface's label — empty unless the app declares a
  # second subdomain meant for client (not staff) access. Convention from
  # console/manifests/vibe-connect.json: an entry whose audience contains
  # "client" OR whose name is "client". Vibe-Connect uses this to expose
  # its intake/portal SPA at client.<domain> on internal port 8080,
  # separate from the staff app at the primary subdomain on internal
  # port 80. The Caddy renderer
  # (lib/render-caddyfile.sh::render_extra_subdomain_vhosts) emits a
  # matching vhost, and infra/cloudflared-up.sh provisions a CNAME +
  # ingress rule for it. Apps without a client portal leave this empty.
  client_subdomain_label="$(_json_field "$host_plan" 'data["client"]')"
  if [[ -z "$host_plan" ]]; then
    # Resolver unavailable (should not happen: it ships beside this
    # script). Fall back to the manifest default so the render still
    # produces a usable env file instead of `https://.<domain>`.
    eff_subdomain="$(_manifest_field "$manifest" 'data["subdomain"]')"
    log_warn "could not resolve host labels for $slug; using the manifest default" \
      "diagnose:python3 ${APPLIANCE_DIR}/lib/vibe_hosts.py plan-app $slug"
  fi
  # Handed to _persist_applied_labels, which enable_app calls only once
  # the app is up and healthy on this env file — right before the Caddy
  # re-render (step 7). Persisting here, in step 1, would record the new
  # label as APPLIED before pull/up/health had run: a failed re-enable
  # would then leave state (and every later Caddy render and tunnel
  # provision) on a name the running container and the live Caddyfile
  # do not serve.
  APPLIED_PRIMARY_LABEL="$eff_subdomain"
  APPLIED_EXTRAS_JSON=""
  if [[ -n "$host_plan" ]]; then
    APPLIED_EXTRAS_JSON="$(_json_field "$host_plan" 'json.dumps(data["extras"])')"
  fi

  # Domain-mode routing style — mirrors lib/render-caddyfile.sh. Read
  # straight from appliance.env (settings-save writes it there). Blank or
  # unknown → single-host, so a pre-existing install with no
  # DOMAIN_ROUTING_MODE line is unchanged.
  routing_mode="$(_extract_env_value "${VIBE_ENV_DIR}/appliance.env" DOMAIN_ROUTING_MODE | tr -d "\"'[:space:]")"
  routing_mode="${routing_mode//[[:space:]]/}"
  [[ "$routing_mode" == "subdomain-per-app" ]] || routing_mode="single-host"

  # URL path prefix — the manifest's explicit `pathPrefix` if it declares
  # one, else the slug with the redundant `vibe-` stripped. Must match
  # the prefix lib/render-caddyfile.sh's _path_prefix() produces for
  # Caddy's `handle /<prefix>/*` blocks, otherwise the SPA's base-path
  # diverges from Caddy's routing and every asset request 404s.
  local path_prefix
  path_prefix="$(python3 - "$manifest" "$slug" <<'PYEOF' 2>/dev/null || true
import json, sys
manifest_path, slug = sys.argv[1], sys.argv[2]
try:
    m = json.load(open(manifest_path))
except Exception:
    m = {}
explicit = (m.get("pathPrefix") or "").strip()
print(explicit or (slug[len("vibe-"):] if slug.startswith("vibe-") else slug))
PYEOF
)"
  # Fall back to the shell derivation if python couldn't read the
  # manifest — a missing prefix here would render VITE_BASE_PATH as `//`
  # and break every asset URL, which is worse than ignoring an override.
  [[ -n "$path_prefix" ]] || path_prefix="${slug#vibe-}"

  # rootServedOnly apps are served at the root of their own subdomain in
  # BOTH routing modes (lib/render-caddyfile.sh::render_root_served_vhosts
  # covers them in single-host, where everyone else is path-mounted), so
  # their origin + base path must follow the subdomain-per-app branch
  # regardless of the operator's DOMAIN_ROUTING_MODE.
  local root_served="false"
  if [[ "$(_manifest_field "$manifest" '"true" if data.get("rootServedOnly") is True else ""')" == "true" ]]; then
    root_served="true"
  fi

  if [[ "$mode" == "domain" && -n "$domain" ]]; then
    if [[ "$routing_mode" == "subdomain-per-app" || "$root_served" == "true" ]]; then
      # Per-app subdomain routing: this app is served at the ROOT of
      # `${eff_subdomain}.${domain}`. ALLOWED_ORIGIN is that host (the
      # SPA loads from it, so cookie + CORS must match). VITE_BASE_PATH
      # is `/` because the app serves at root — the
      # /docker-entrypoint.d/40-base-path.sh hook rewrites the bundle's
      # base sentinel to `/` at container start, and enable-app always
      # --force-recreates so the new base is baked in. No catch-all 302
      # (that's what downgraded login POSTs in the pre-2026-05-12
      # per-subdomain design; serving at root needs no redirect).
      allowed_origin="https://${eff_subdomain}.${domain}"
      vite_base_path="/"
      staff_app_url="$allowed_origin"
    else
      # Single-hostname routing: every app lives under
      # `${tunnel_subdomain}.${domain}/<prefix>/`. ALLOWED_ORIGIN is the
      # same single host for every app (the SPA is loaded from that
      # origin, so cookie + CORS need to match it). VITE_BASE_PATH is
      # `/<prefix>/` — same as LAN — because the bundled SPA is built
      # with `base: '/<prefix>/'` and the /docker-entrypoint.d/
      # 40-base-path.sh hook sed-substitutes the sentinel at container
      # start.
      allowed_origin="https://${tunnel_subdomain}.${domain}"
      vite_base_path="/${path_prefix}/"
      # Staff app's full base URL (origin + path prefix, no trailing
      # slash). Vibe-Connect reads this as SITE_URL and uses it for
      # staff-facing flows: the admin UI, OIDC callbacks, etc. Anything
      # sent to a CLIENT must use client_portal_url instead.
      staff_app_url="${allowed_origin}/${path_prefix}"
    fi
    # Client portal URL — the public-facing host clients reach. Only
    # populated when the app declares a separate `client`-audience
    # subdomain. Independent of routing mode: the client portal is
    # always its own subdomain (Caddy's render_extra_subdomain_vhosts +
    # cloudflared provision it in both single-host and subdomain-per-app
    # modes). Vibe-Connect's intake links and magic-link emails embed
    # this; pointing them at staff_app_url auth-gates clients into a
    # login screen they can't pass.
    if [[ -n "$client_subdomain_label" ]]; then
      client_portal_url="https://${client_subdomain_label}.${domain}"
    else
      client_portal_url=""
    fi
    # Every extra surface's public URL, for the generic @SURFACE_URL_<NAME>@
    # marker (<NAME> derived like VIBE_APP_SUBDOMAIN_<NAME>). Lets an app
    # whose extra surface is not the `client` portal learn its own host
    # without a bespoke marker here: Vibe-Recap's `watch` surface lands in
    # SHARE_PUBLIC_URL via @SURFACE_URL_WATCH@. Domain mode only; the
    # renderer blanks the marker elsewhere, as it does CLIENT_PORTAL_URL.
    surface_urls_json="$(_surface_urls_json "$host_plan" "$domain")"
  elif [[ "$root_served" == "true" ]]; then
    # LAN / Tailscale with no path mount available: the app is reachable
    # only at the root of its emergency port (HAProxy, UFW-gated), so
    # that host:port IS the browser's origin. Anything else would put a
    # mismatched value in ALLOWED_ORIGIN and break CORS / cookies for the
    # one path that does work.
    ip="$(_host_ip_effective)"
    local _emg_port
    _emg_port="$(_manifest_field "$manifest" 'data.get("emergencyPort") or next((s.get("emergencyPort") for s in (data.get("subdomains") or []) if s.get("emergencyPort")), "")')"
    if [[ -n "$_emg_port" ]]; then
      allowed_origin="http://${ip:-localhost}:${_emg_port}"
    else
      allowed_origin="http://${ip:-localhost}"
      log_warn "$slug is rootServedOnly with no emergencyPort — it has no reachable URL in ${mode} mode" slug="$slug"
    fi
    vite_base_path="/"
    staff_app_url="$allowed_origin"
    client_portal_url=""
  else
    ip="$(_host_ip_effective)"
    allowed_origin="http://${ip:-localhost}"
    # LAN / Tailscale → Caddy path-prefix /<prefix>/. The web image's
    # /docker-entrypoint.d/40-base-path.sh reads VITE_BASE_PATH and
    # sed-substitutes the bundle's `/__VIBE_BASE_PATH__/` sentinel
    # before nginx starts. Without this, asset URLs are absolute `/`
    # and Caddy 404s every <host>/assets/... request.
    vite_base_path="/${path_prefix}/"
    staff_app_url="${allowed_origin}/${path_prefix}"
    # Non-domain modes have no separate client subdomain — Caddy only
    # routes /<prefix>/ → staff port. The client portal at the app's
    # second internal port is unreachable from outside the LAN. Leave
    # client_portal_url empty so Vibe-Connect surfaces "PORTAL_URL not
    # configured" rather than silently emitting broken intake links
    # against the LAN IP.
    client_portal_url=""
  fi

  # Whether the operator's browser reaches the appliance over HTTPS:
  #   domain    — Caddy terminates ACME certs            → true
  #   tailscale — `tailscale serve` provides the TLS hop → true
  #   lan       — plain HTTP only                        → false
  # Apps that issue `Secure` session cookies (e.g. Vibe-Connect's
  # SESSION_SECURE) must be told the truth: marking a cookie Secure when
  # the user is on plain HTTP makes the browser refuse to send it back,
  # which 401s every authenticated request immediately after login.
  #
  # rootServedOnly exception in TAILSCALE mode: such an app has no HTTPS
  # path there at all — `tailscale serve` fronts the :80 catch-all, which
  # path-mounts apps, and rootServedOnly apps are exactly the ones that
  # can't be path-mounted. Their ONLY surface is the plain-HTTP emergency
  # port, so Secure cookies would make sign-in impossible in that mode
  # (the browser accepts the Set-Cookie and then never sends it back).
  # `false` is also the honest value: the cookie's only transport is
  # inside the WireGuard tunnel. Domain mode keeps `true` — there the
  # app has a real HTTPS vhost and the plain-HTTP port is a status-check
  # fallback, as its emergencyNote documents.
  #
  # Domain mode normally keeps Secure=true. An operator can opt out via
  # `vibe cookies --lan-only` (or the console toggle) when they need the
  # plain-HTTP emergency ports to be usable for sign-in — but only while
  # lib/lan-only-cookies.sh can verify those ports are still firewalled to
  # RFC1918 + Tailscale CGNAT. Verification runs HERE, on every render, not
  # once at opt-in time: if the firewall rules are later reset or lost, the
  # next enable silently restores Secure cookies rather than leaving a
  # weakening in place whose justification has evaporated.
  if [[ "$mode" == "lan" ]]; then
    session_secure="false"
  elif [[ "$mode" == "tailscale" && "$root_served" == "true" ]]; then
    session_secure="false"
  elif declare -F lan_only_cookies_active >/dev/null 2>&1 && lan_only_cookies_active; then
    session_secure="false"
    log_warn "session cookies rendered WITHOUT the Secure flag for $slug (operator opt-in; emergency ports verified LAN/tailnet-only)" \
             slug="$slug" gate="lan_only_cookies"
  else
    session_secure="true"
  fi

  # DB password — preserve from existing env file if present, else generate.
  # `local db_pass=""` (not bare `local db_pass`) so the [[ -z ]] read
  # below doesn't fail under `set -u` when the if-branch is skipped.
  local db_pass=""
  if [[ -f "$src" ]]; then
    db_pass="$(_extract_db_password "$src")"
  fi
  [[ -z "$db_pass" ]] && db_pass="$(openssl rand -hex 32)"

  # Password of the optional restricted role (manifest database.appUser).
  # Same preservation as db_pass.
  local app_db_user app_db_pass=""
  app_db_user="$(_manifest_field "$manifest" 'data.get("database",{}).get("appUser","")')"
  if [[ -n "$app_db_user" ]]; then
    if [[ -f "$src" ]]; then
      app_db_pass="$(_extract_app_db_password "$src")"
    fi
    [[ -z "$app_db_pass" ]] && app_db_pass="$(openssl rand -hex 32)"
  fi

  # Vibe-Connect's Phase 28 intake encryption-at-rest key. 32 raw bytes
  # encoded as base64 (libsodium secretbox / XChaCha20-Poly1305). Same
  # preservation pattern as db_pass — rotating this key would brick every
  # already-encrypted intake row + file on disk. The placeholder is
  # substituted by the python block below for templates that reference
  # @CONNECT_INTAKE_ENCRYPTION_KEY@; harmless on slugs whose template
  # doesn't carry the marker.
  local intake_key=""
  if [[ -f "$src" ]]; then
    intake_key="$(_extract_env_value "$src" "CONNECT_INTAKE_ENCRYPTION_KEY")"
  fi
  [[ -z "$intake_key" ]] && intake_key="$(openssl rand -base64 32 | tr -d '\n')"

  # Vibe-Shield's AES-256-GCM key-encryption key (VS_KEK). 32 raw bytes
  # base64-encoded. Same preservation pattern as intake_key — rotating
  # VS_KEK without the explicit `make rotate-kek-apply` re-wrap dance in
  # Vibe-Shield unrecoverably bricks every encrypted vault row. Generated
  # once on first render and preserved on every subsequent re-render.
  # Harmless on slugs whose template doesn't reference @VS_KEK@.
  local vs_kek=""
  if [[ -f "$src" ]]; then
    vs_kek="$(_extract_env_value "$src" "VS_KEK")"
  fi
  [[ -z "$vs_kek" ]] && vs_kek="$(openssl rand -base64 32 | tr -d '\n')"

  # Vibe-Shield's admin API key (GATEWAY_ADMIN_KEY). Surfaced two ways:
  # (1) the admin console's First-login info card reads this back from
  # /opt/vibe/env/vibe-shield.env via the manifest's firstLogin.passwordEnvKey
  # hook, and (2) /opt/vibe/CREDENTIALS.txt's VIBE SHIELD section, which
  # lib/secrets.sh re-renders at the end of every enable_app run. 32 hex
  # chars (128 bits) is overkill for an HMAC-shaped opaque token but
  # matches the rest of the appliance's hex32 secret shape. Preserved
  # across re-renders so existing operator sessions don't break on a
  # re-bootstrap. Harmless on slugs whose
  # template doesn't reference @GATEWAY_ADMIN_KEY@.
  local gateway_admin_key=""
  if [[ -f "$src" ]]; then
    gateway_admin_key="$(_extract_env_value "$src" "GATEWAY_ADMIN_KEY")"
  fi
  [[ -z "$gateway_admin_key" ]] && gateway_admin_key="$(openssl rand -hex 32)"

  # Vibe-1099's MASTER_KEY — 32 raw bytes, base64. Same shape and
  # generate-once-preserve-forever contract as VS_KEK: it derives every
  # purpose key that encrypts TINs, JWKs, and W-9 PDFs, so regenerating
  # it would unrecoverably brick all encrypted data. Preserved across
  # re-renders by reading the MASTER_KEY line back from the existing env
  # file. Harmless on slugs whose template doesn't reference @MASTER_KEY@.
  local master_key=""
  if [[ -f "$src" ]]; then
    master_key="$(_extract_env_value "$src" "MASTER_KEY")"
  fi
  [[ -z "$master_key" ]] && master_key="$(openssl rand -base64 32 | tr -d '\n')"

  # Vibe-AI-Router's first-login admin password (ROUTER_ADMIN_PASSWORD). Same
  # generate-once-preserve-forever shape as gateway_admin_key, surfaced the same
  # two ways: the console's First-login card (manifest firstLogin.passwordEnvKey)
  # and /opt/vibe/CREDENTIALS.txt. Preserved so a re-enable doesn't silently
  # invalidate the password the operator wrote down — the router's bootstrap
  # re-applies whatever value is here on every run. Harmless on slugs whose
  # template doesn't reference @ROUTER_ADMIN_PASSWORD@.
  local router_admin_password=""
  if [[ -f "$src" ]]; then
    router_admin_password="$(_extract_env_value "$src" "ROUTER_ADMIN_PASSWORD")"
  fi
  [[ -z "$router_admin_password" ]] && router_admin_password="$(openssl rand -hex 32)"

  # Vibe-1099's first-login admin password — same pattern, same rationale.
  local vibe1099_admin_password=""
  if [[ -f "$src" ]]; then
    vibe1099_admin_password="$(_extract_env_value "$src" "VIBE1099_ADMIN_PASSWORD")"
  fi
  [[ -z "$vibe1099_admin_password" ]] && vibe1099_admin_password="$(openssl rand -hex 32)"

  # Vibe AI Router dual-mode wiring (D3, router-option addendum). Only for apps
  # whose template references @VIBE_AI_TOKEN@. Mint-once-preserve-forever: an
  # existing token survives re-enable (minting again would orphan the old row).
  # When the router console is not reachable — not enabled yet, or still
  # starting — the app is rendered in DIRECT mode with a warning; re-enabling
  # the app after the router is up flips it to router mode. Never guess: a
  # router-mode render without a valid token would refuse to boot (by design).
  local vibe_ai_mode="direct" vibe_ai_token=""
  if grep -q "@VIBE_AI_TOKEN@" "$tmpl" 2>/dev/null; then
    if [[ -f "$src" ]]; then
      vibe_ai_token="$(_extract_env_value "$src" "VIBE_AI_TOKEN")"
    fi
    if [[ -n "$vibe_ai_token" ]]; then
      # keep the operator's mode choice on re-enable; default router since a token exists
      vibe_ai_mode="$(_extract_env_value "$src" "VIBE_AI_MODE")"
      [[ -z "$vibe_ai_mode" ]] && vibe_ai_mode="router"
    else
      if [[ "${RENDER_CHECK_ONLY:-0}" == "1" ]]; then
        # A check-render must not mint: each mint registers a row with
        # the router, and a token minted here is discarded with the temp
        # file — one orphan registration per preflight run.
        vibe_ai_token=""
      else
        vibe_ai_token="$(_mint_vibe_ai_token "$slug" || true)"
      fi
      if [[ -n "$vibe_ai_token" ]]; then
        vibe_ai_mode="router"
        log_ok "vibe-ai-router app token minted" app="$slug"
      else
        log_warn "vibe-ai-router console not reachable — rendering $slug in direct AI mode" \
                 hint="enable vibe-ai-router, then re-run: vibe enable $slug"
      fi
    fi
  fi

  # Manifest-declared generated secrets. Any env entry whose `from` is
  # `generated:<shape>` gets a @NAME@ marker filled here — generated once
  # on first enable, then PRESERVED verbatim from the existing env file on
  # every re-render. This is the generic form of the hand-written
  # MASTER_KEY / ROUTER_ADMIN_PASSWORD / VIBE1099_ADMIN_PASSWORD blocks
  # above: adding the tenth app should not mean adding a tenth bespoke
  # `local foo=""; _extract_env_value ...` stanza to this function.
  #
  # Preservation is the whole point and is not optional. Several of these
  # are key material that derives at-rest encryption (Vibe-1040's
  # TIN_HASH_SALT salts the client join key; STORAGE_ENCRYPTION_KEY
  # unwraps every stored page image) — regenerating one on a routine
  # re-enable would silently orphan every record already written under it.
  # The existing file is therefore always read first, and a value found
  # there wins over a fresh one.
  #
  # The hand-written blocks above still run and still win for the markers
  # they own; this pass only fills names the manifest declares.
  local generated_json="{}"
  local generated_pairs
  generated_pairs="$(_manifest_field "$manifest" 'chr(10).join(e["name"] + " " + e["from"].split(":", 1)[1] for section in ("required", "optional") for e in (data.get("env", {}).get(section) or []) if isinstance(e.get("from"), str) and e["from"].startswith("generated:"))' 2>/dev/null || true)"
  if [[ -n "$generated_pairs" ]]; then
    local -a generated_kv=()
    local g_name g_shape g_value
    while read -r g_name g_shape; do
      # Trim any trailing control character - python3 on a CRLF host
      # emits a CR per line, and a shape that silently failed to match
      # would leave the marker unfilled with only a warning to show for it.
      g_name="${g_name%%[![:print:]]*}"; g_shape="${g_shape%%[![:print:]]*}"
      [[ -n "$g_name" ]] || continue
      g_value=""
      [[ -f "$src" ]] && g_value="$(_extract_env_value "$src" "$g_name")"
      if [[ -z "$g_value" ]]; then
        case "$g_shape" in
          hex32)          g_value="$(openssl rand -hex 32)" ;;
          hex16)          g_value="$(openssl rand -hex 16)" ;;
          base64-32bytes) g_value="$(openssl rand -base64 32 | tr -d '[:space:]')" ;;
          *)
            # Unknown shape: leave the marker unfilled rather than invent
            # a value. Pre-flight's "unsubstituted markers" check turns
            # this into a named FAIL before anything boots.
            log_warn "manifest declares generated:$g_shape for $g_name, which the renderer does not know how to produce" slug="$slug"
            continue
            ;;
        esac
      fi
      generated_kv+=("$g_name" "$g_value")
    done <<< "$generated_pairs"
    if [[ ${#generated_kv[@]} -gt 0 ]]; then
      generated_json="$(python3 -c '
import json, sys
a = sys.argv[1:]
print(json.dumps(dict(zip(a[0::2], a[1::2]))))
' "${generated_kv[@]}")"
    fi
  fi

  # Another app's key, for calling that app: `from: "app:<slug>:<KEY>"`.
  # Copied from the other app's env file on EVERY render, never preserved:
  # that file is the one place the key is made, so a new one there must
  # reach here. Blank while the other app is off, and the marker is filled
  # either way, so pre-flight never fails for an app that is not there.
  local peer_pairs p_name p_slug p_key p_value
  peer_pairs="$(_manifest_field "$manifest" 'chr(10).join(e["name"] + " " + " ".join(e["from"].split(":")[1:]) for section in ("required", "optional") for e in (data.get("env", {}).get(section) or []) if isinstance(e.get("from"), str) and e["from"].startswith("app:"))' 2>/dev/null || true)"
  if [[ -n "$peer_pairs" ]]; then
    while read -r p_name p_slug p_key; do
      p_key="${p_key%%[![:print:]]*}"
      [[ -n "$p_name" && -n "$p_slug" && -n "$p_key" ]] || continue
      p_value=""
      if _app_is_enabled "$p_slug" && [[ -f "${VIBE_ENV_DIR}/${p_slug}.env" ]]; then
        p_value="$(_extract_env_value "${VIBE_ENV_DIR}/${p_slug}.env" "$p_key")"
      fi
      if [[ -z "$p_value" ]]; then
        log_info "$slug has no key for $p_slug, which is off or has not made one" \
                 hint="enable $p_slug, then re-run: vibe enable $slug"
      fi
      generated_json="$(python3 -c '
import json, sys
d = json.loads(sys.argv[1]); d[sys.argv[2]] = sys.argv[3]
print(json.dumps(d))
' "$generated_json" "$p_name" "$p_value")"
    done <<< "$peer_pairs"
  fi

  # DB and redis target details from manifest.
  local db_name db_user
  db_name="$(_manifest_field "$manifest" 'data.get("database",{}).get("name","")')"
  db_user="$(_manifest_field "$manifest" 'data.get("database",{}).get("user","")')"

  local database_url=""
  if [[ -n "$db_name" && -n "$db_user" ]]; then
    database_url="postgresql://${db_user}:${db_pass}@postgres:5432/${db_name}"
  fi
  local app_database_url=""
  if [[ -n "$db_name" && -n "$app_db_user" ]]; then
    app_database_url="postgresql://${app_db_user}:${app_db_pass}@postgres:5432/${db_name}"
  fi

  # Redis logical DB index — manifest field, fallback 0.
  local redis_db
  redis_db="$(_manifest_field "$manifest" 'data.get("redis",{}).get("db",0)')"
  redis_db="${redis_db:-0}"
  local redis_url="redis://:${REDIS_PASSWORD}@redis:6379/${redis_db}"

  # Substitute via python so passwords containing '/', '&', etc. don't
  # break sed. Several upstream Vibe-* apps don't read DATABASE_URL —
  # they read DB_HOST / DB_PORT / DB_NAME / DB_USER / DB_PASSWORD as
  # individual fields (Vibe-TB) or alias other secret names
  # (Vibe-Payroll's SECRETS_ENCRYPTION_KEY, Vibe-MyBooks's
  # PLAID_ENCRYPTION_KEY, Vibe-Tax-Research's MASTER_KEY +
  # JWT_REFRESH_SECRET). The renderer ships every shared/derived value
  # as its own marker; the per-app env template picks the names that
  # particular app expects.
  local tmp
  tmp="$(mktemp "${out}.XXXXXX")"
  chmod 600 "$tmp"

  # Generic routing markers (@ROUTING_MODE@ = lan|domain|tailscale,
  # @DOMAIN_ROUTING_MODE@ = single-host|subdomain-per-app) so an app that
  # must know how it is reached (vibe-auth derives issuer URLs from them)
  # does not need a bespoke stanza here. Passed via the environment so the
  # positional argv below stays untouched.
  if ! VIBE_RENDER_ROUTING_MODE="$mode" VIBE_RENDER_DOMAIN_ROUTING_MODE="$routing_mode" \
  VIBE_RENDER_SURFACE_URLS="$surface_urls_json" \
  VIBE_RENDER_APP_DATABASE_URL="$app_database_url" \
  python3 - "$tmpl" "$tmp" \
      "$allowed_origin" "$database_url" "$redis_url" \
      "${ENCRYPTION_KEY:-}" "${JWT_SECRET:-}" \
      "$db_name" "$db_user" "$db_pass" \
      "$vite_base_path" "$session_secure" "$intake_key" \
      "$vs_kek" "$gateway_admin_key" \
      "$staff_app_url" "$client_portal_url" \
      "$master_key" "$router_admin_password" "$vibe1099_admin_password" \
      "$vibe_ai_mode" "$vibe_ai_token" "$generated_json" <<'PYEOF'
import base64, json, sys
src, dst, allowed_origin, database_url, redis_url, \
    encryption_key, jwt_secret, db_name, db_user, db_pass, \
    vite_base_path, session_secure, intake_key, \
    vs_kek, gateway_admin_key, \
    staff_app_url, client_portal_url, \
    master_key, router_admin_password, vibe1099_admin_password, \
    vibe_ai_mode, vibe_ai_token, generated_json = sys.argv[1:24]
# Some upstream apps want the appliance's 32-byte AES key as base64 (32
# raw bytes -> 44-char base64 with padding) rather than the hex form
# we ship in shared.env. Derive it once here so per-app templates can
# reference @ENCRYPTION_KEY_B64@ without each app re-encoding by hand.
# Falls back to empty if the hex value is malformed (preserves the
# placeholder unset rather than crashing render).
encryption_key_b64 = ""
try:
    if encryption_key:
        encryption_key_b64 = base64.b64encode(bytes.fromhex(encryption_key)).decode("ascii")
except ValueError:
    pass
with open(src) as f:
    body = f.read()
body = body.replace("@ALLOWED_ORIGIN@",     allowed_origin)
body = body.replace("@DATABASE_URL@",       database_url)
body = body.replace("@REDIS_URL@",          redis_url)
body = body.replace("@ENCRYPTION_KEY@",     encryption_key)
body = body.replace("@ENCRYPTION_KEY_B64@", encryption_key_b64)
body = body.replace("@JWT_SECRET@",         jwt_secret)
body = body.replace("@DB_NAME@",            db_name)
body = body.replace("@DB_USER@",            db_user)
body = body.replace("@DB_PASSWORD@",        db_pass)
body = body.replace("@DB_HOST@",            "postgres")
body = body.replace("@DB_PORT@",            "5432")
body = body.replace("@VITE_BASE_PATH@",     vite_base_path)
body = body.replace("@SESSION_SECURE@",     session_secure)
body = body.replace("@CONNECT_INTAKE_ENCRYPTION_KEY@", intake_key)
body = body.replace("@VS_KEK@",             vs_kek)
body = body.replace("@GATEWAY_ADMIN_KEY@",  gateway_admin_key)
body = body.replace("@MASTER_KEY@",         master_key)
body = body.replace("@ROUTER_ADMIN_PASSWORD@", router_admin_password)
body = body.replace("@VIBE1099_ADMIN_PASSWORD@", vibe1099_admin_password)
body = body.replace("@VIBE_AI_MODE@",        vibe_ai_mode)
body = body.replace("@VIBE_AI_TOKEN@",       vibe_ai_token)
if not vibe_ai_token:
    # No router, no line: an app that validates its settings (Vibe
    # Calculators) refuses to start on a blank token, but not on a missing one.
    import re as _re
    body = _re.sub(r"(?m)^VIBE_AI_TOKEN=[ \t]*\n?", "", body)
body = body.replace("@STAFF_APP_URL@",      staff_app_url)
body = body.replace("@CLIENT_PORTAL_URL@",  client_portal_url)
import os as _os
# The restricted role's URL; blank for an app without database.appUser.
body = body.replace("@APP_DATABASE_URL@",    _os.environ.get("VIBE_RENDER_APP_DATABASE_URL", ""))
body = body.replace("@ROUTING_MODE@",        _os.environ.get("VIBE_RENDER_ROUTING_MODE", "lan"))
body = body.replace("@DOMAIN_ROUTING_MODE@", _os.environ.get("VIBE_RENDER_DOMAIN_ROUTING_MODE", "single-host"))
# Extra-surface URLs (@SURFACE_URL_<NAME>@, <NAME> as in VIBE_APP_SUBDOMAIN_<NAME>):
# filled in domain mode, blanked otherwise so no literal marker reaches an app.
import re as _re
try:
    _surfaces = json.loads(_os.environ.get("VIBE_RENDER_SURFACE_URLS") or "{}") or {}
except ValueError:
    _surfaces = {}
for _sname, _surl in _surfaces.items():
    body = body.replace("@SURFACE_URL_%s@" % _re.sub(r"[^A-Z0-9]", "_", _sname.upper()), _surl)
body = _re.sub(r"@SURFACE_URL_[A-Z0-9_]+@", "", body)
# Manifest-declared generated secrets (env[].from = "generated:<shape>").
# Applied last so a hand-written marker above always wins for a name both
# describe - the bespoke blocks carry per-app caveats the generic pass
# cannot know about.
for _name, _value in (json.loads(generated_json) or {}).items():
    body = body.replace("@%s@" % _name, _value)
with open(dst, "w") as f:
    f.write(body)
PYEOF
  then
    # Checked by hand: the callers run this function with `||`, which turns
    # errexit off in here. Going on would put an empty file (a full disk) over
    # the live one, and the app's encryption keys with it.
    rm -f "$tmp"
    log_error "could not write the new settings of $slug; $out is unchanged. Diagnose: df -h ${out%/*}" slug="$slug"
    return 1
  fi

  # Carry operator values forward (see _merge_env_render).
  if ! _merge_env_render "$src" "$tmp" "$manifest" || [[ ! -s "$tmp" ]]; then
    rm -f "$tmp"
    log_error "could not carry the existing settings of $slug over; $out is unchanged. Diagnose: df -h ${out%/*}" slug="$slug"
    return 1
  fi

  mv "$tmp" "$out" || { rm -f "$tmp"; return 1; }
  chmod 600 "$out"
  log_info "rendered $out" slug="$slug"
}

# Extract the password embedded in DATABASE_URL of a per-app env file.
# Returns empty if not present.
# Read the per-app DB password back out of a rendered env file, so a
# re-render preserves it and db-bootstrap grants the role the same
# password the app was given. Templates name it differently per app:
# most ship a bare DATABASE_URL=, Vibe-TB also ships DB_PASSWORD=, and
# Vibe Auth ships only VIBE_AUTH_DATABASE_URL= plus
# AUTHENTIK_POSTGRESQL__PASSWORD= (that one shipped and every enable
# died with "could not extract per-app DB password"). Precedence:
# DATABASE_URL, DB_PASSWORD, any *DATABASE_URL, any *POSTGRESQL__PASSWORD.
# Prints nothing when none is present.
_extract_db_password() {
  local file="$1"
  [[ -f "$file" ]] || return 0
  python3 - "$file" <<'PYEOF'
import re, sys
URL_RE = re.compile(r"^[A-Z0-9_]*DATABASE_URL=postgres(?:ql)?://[^:/@]+:([^@]+)@")
found = {}
try:
    with open(sys.argv[1]) as f:
        for raw in f:
            line = raw.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, _, val = line.partition("=")
            if key == "APP_DATABASE_URL":
                continue  # the restricted role's, never the owner's
            if key == "DATABASE_URL" or key.endswith("_DATABASE_URL"):
                m = URL_RE.match(line)
                if m:
                    found.setdefault("exact_url" if key == "DATABASE_URL" else "any_url", m.group(1))
            elif key == "DB_PASSWORD" and val:
                found.setdefault("db_password", val)
            elif key.endswith("POSTGRESQL__PASSWORD") and val:
                found.setdefault("any_password", val)
except FileNotFoundError:
    pass
for k in ("exact_url", "db_password", "any_url", "any_password"):
    if k in found:
        print(found[k])
        break
PYEOF
}

# The restricted role's password (manifest database.appUser), read back out
# of APP_DATABASE_URL so a re-render keeps it. Prints nothing when absent.
_extract_app_db_password() {
  local file="$1"
  [[ -f "$file" ]] || return 0
  sed -nE 's#^[[:space:]]*APP_DATABASE_URL=postgres(ql)?://[^:/@]+:([^@]+)@.*$#\2#p' "$file" | head -n 1
}

# Mint a Vibe-AI-Router app token through the router console's admin API
# (D3, router-option addendum). Prints the token on success; prints nothing
# and returns non-zero when the router isn't available — callers degrade to
# direct mode. Reached via the console container on vibe_net (like the
# health probes) so this works in every routing mode; credentials are the
# ones this enable flow itself provisioned into vibe-ai-router.env. The
# session cookie's Secure attribute is a browser instruction, not a server
# gate, so plain-HTTP inside the docker network is fine.
_mint_vibe_ai_token() {
  local app="$1"
  local router_env="${VIBE_ENV_DIR}/vibe-ai-router.env"
  [[ -f "$router_env" ]] || return 1
  local email pass
  email="$(_extract_env_value "$router_env" "ROUTER_ADMIN_EMAIL")"
  pass="$(_extract_env_value "$router_env" "ROUTER_ADMIN_PASSWORD")"
  [[ -z "$email" ]] && email="admin@appliance.local"
  [[ -n "$pass" ]] || return 1
  docker exec -i vibe-ai-router-console node --input-type=module - "$app" "$email" "$pass" <<'NODEEOF' 2>/dev/null
// stdin scripts get argv = [node, "-", ...args]
const [app, email, password] = process.argv.slice(2);
const base = 'http://127.0.0.1:8222';
const login = await fetch(base + '/admin-api/auth/login', {
  method: 'POST',
  headers: { 'content-type': 'application/json', 'x-vibe-admin': '1' },
  body: JSON.stringify({ email, password }),
});
if (login.status !== 200) process.exit(1);
const cookie = (login.headers.get('set-cookie') ?? '').split(';')[0];
const minted = await fetch(base + '/admin-api/app-tokens', {
  method: 'POST',
  headers: { cookie, 'content-type': 'application/json', 'x-vibe-admin': '1' },
  body: JSON.stringify({ app }),
});
if (minted.status >= 300) process.exit(1);
const body = await minted.json();
if (!body.token) process.exit(1);
process.stdout.write(body.token);
NODEEOF
}

# Extract a bare KEY=value from a per-app env file. Returns empty if
# absent. Used for preserving secrets that must survive re-renders
# (rotating them would break already-encrypted data on disk).
_extract_env_value() {
  local file="$1" key="$2"
  [[ -f "$file" ]] || return 0
  awk -F= -v k="$key" '
    $0 ~ /^[[:space:]]*#/ { next }
    NF < 2 { next }
    $1 == k { sub(/^[^=]+=/, "", $0); print $0; exit }
  ' "$file"
}

# Wait for the app's /health endpoint via Caddy's internal route.
# Probes through `docker exec vibe-console curl` rather than a one-shot
# `docker run --rm curlimages/curl` per probe — the console container
# is always up and on vibe_net, and it has curl installed (carried in
# from the docker.com apt setup in console/Dockerfile). Each probe
# costs ~50 ms instead of 1-2 s of container spawn.
#
# Crashloop fast-path: if the upstream container's docker state is
# anything but `running` after a failed probe, return early with the
# container's logs surfaced. Without this, a container that crashes at
# startup (bad config, missing cert, port conflict) would burn the
# full health timeout while every probe returned "Could not resolve
# host" — a misleading symptom that sends the operator hunting for a
# DNS bug instead of reading the actual crash reason.
_wait_for_app_health() {
  local slug="$1" manifest="$2"
  local upstream health timeout_s container
  # The python expression runs through `eval()`. Multi-line expressions
  # outside brackets parse as two statements with the second
  # erroneously indented — that yields an IndentationError at eval
  # time and `upstream` becomes empty. Then curl probes
  # `http:///health` and every probe fails until the timeout.
  # Keep this on a single line.
  upstream="$(_manifest_field "$manifest" 'data["routing"]["matchers"][0]["upstream"] if data["routing"].get("matchers") else data["routing"]["default_upstream"]')"
  health="$(_manifest_field "$manifest" 'data["health"]')"
  # health_timeout_s is optional; default 120s. Vibe-GLM-OCR sets it
  # higher because it loads a 461 MiB vision model on startup.
  timeout_s="$(_manifest_field "$manifest" 'data.get("health_timeout_s", 120)')"
  timeout_s="${timeout_s:-120}"
  # Probe target's container_name (e.g. vibe-connect-client:80 →
  # vibe-connect-client). We compare the container's State.Status
  # against `running` to decide whether to keep waiting or bail.
  container="${upstream%:*}"

  log_step "waiting for $slug health" upstream="$upstream" path="$health" timeout_s="$timeout_s"

  local deadline=$(( $(date +%s) + timeout_s ))
  while (( $(date +%s) < deadline )); do
    # 200-only via the shared probe (lib/health-probe.sh).
    if probe_health_200 "http://${upstream}${health}"; then
      log_ok "$slug is healthy"
      return 0
    fi
    # Probe failed. If the container isn't running, no amount of
    # additional waiting will help — surface the crash logs and bail.
    # `docker inspect` can still race with compose during the very
    # first second after `up -d`, so an empty/unknown status is treated
    # as "keep waiting" rather than fatal.
    local status
    status="$(docker inspect --format '{{.State.Status}}' "$container" 2>/dev/null || true)"
    case "$status" in
      running|"") : ;;  # keep waiting
      restarting|exited|dead|removing|paused|created)
        log_error "container $container is in state '$status' — not waiting for /health"
        log_error "last 50 lines of docker logs $container:"
        docker logs --tail 50 "$container" 2>&1 | sed 's/^/  | /' >&2 || true
        # Also tee to the log file for the post-mortem in /opt/vibe/logs.
        docker logs --tail 50 "$container" >>"$VIBE_LOG_FILE" 2>&1 || true
        return 1
        ;;
    esac
    sleep 3
  done
  return 1
}

# Probe every manifest.health_extra[] target. The main health wait covers
# the surface Caddy fronts; an app tier nothing proxies (vibe-ai-router's
# /v1 gateway) would otherwise never be checked, so the enable could
# report success with that tier crash-looping.
#
# Runs AFTER _wait_for_app_health, so the app has already had its full
# health_timeout_s to come up; these targets get a shorter grace window
# because their containers started first (the proxied tier depends_on
# them). Returns non-zero naming the first target that never answered.
_wait_for_extra_health() {
  local slug="$1" manifest="$2"
  local targets
  # NB: no f-string here. _manifest_field passes this through eval() and
  # the shell hands the quotes over verbatim, so a `f"{e[\"name\"]}"`
  # reaches Python as an illegal escape and the expression dies silently
  # (empty output → the probe is skipped, which is exactly the failure
  # this function exists to prevent). Plain join, plain quotes.
  targets="$(_manifest_field "$manifest" '"\n".join(" ".join([e["name"], e["upstream"], e["path"], "advisory" if e.get("advisory") else "required"]) for e in (data.get("health_extra") or []))')"
  [[ -n "$targets" ]] || return 0

  local name upstream path kind deadline rc=0
  while read -r name upstream path kind; do
    [[ -n "$name" ]] || continue
    log_step "waiting for $slug/$name health" upstream="$upstream" path="$path"
    deadline=$(( $(date +%s) + 60 ))
    while (( $(date +%s) < deadline )); do
      if probe_health_200 "http://${upstream}${path}"; then
        log_ok "$slug/$name is healthy"
        continue 2
      fi
      sleep 3
    done
    if [[ "$kind" == "advisory" ]]; then
      # advisory: the app degrades without this tier, so it must not fail
      # the enable (or, in update.sh, roll back a good update).
      log_warn "$slug/$name did not answer http://${upstream}${path} within 60s; $slug runs without it until it recovers" diagnose="sudo docker logs --tail 50 ${upstream%:*}"
      continue
    fi
    log_error "$slug/$name did not answer http://${upstream}${path} within 60s"
    log_error "         Diagnose: sudo docker logs --tail 50 ${upstream%:*}"
    rc=1
  done <<< "$targets"
  return "$rc"
}

# Update state.json's apps.<slug> object. Pairs of key=value follow the
# slug. Pass an explicit value for each key.
#
# Wraps the read-modify-write in a flock on <path>.lock so concurrent
# spawns from the console (e.g. operator clicks Enable on two apps in
# quick succession) can't clobber each other. The lock file descriptor
# is closed automatically on python interpreter exit, which releases
# the lock — no explicit unlock needed.
_state_app_set() {
  local slug="$1"; shift
  python3 - "$VIBE_STATE_FILE" "$slug" "$@" <<'PYEOF'
import json, sys, os, datetime, fcntl
path, slug, *kvs = sys.argv[1:]
_lk = open(path + ".lock", "w")
fcntl.flock(_lk.fileno(), fcntl.LOCK_EX)
try:
    with open(path) as f:
        s = json.load(f)
except FileNotFoundError:
    s = {"schemaVersion": 1, "config": {}, "phases": {}, "apps": {}}
except ValueError as e:
    print("state.json is MALFORMED (%s) - refusing to replace it with an empty default. Back it up and fix the JSON (sudo python3 -m json.tool /opt/vibe/state.json), or restore a known-good copy, then re-run." % e, file=sys.stderr)
    sys.exit(1)
apps = s.setdefault("apps", {})
entry = apps.setdefault(slug, {})
it = iter(kvs)
for k in it:
    v = next(it)
    if os.environ.get("_STATE_APP_JSON") == "1":
        entry[k] = json.loads(v)
    elif v in ("true", "false"):
        entry[k] = (v == "true")
    else:
        entry[k] = v
entry["at"] = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
tmp = path + ".tmp"
with open(tmp, "w") as f:
    json.dump(s, f, indent=2, sort_keys=True)
    f.write("\n")
os.replace(tmp, path)
PYEOF
}

# _state_app_set for a structured value: `value` is a JSON document
# (object/array) stored as-is under state.apps.<slug>.<key>.
_state_app_set_json() {
  local slug="$1" key="$2" value="$3"
  [[ -n "$value" ]] || value='{}'
  _STATE_APP_JSON=1 _state_app_set "$slug" "$key" "$value"
}

# _state_app_clear_keys <slug> <key1> [<key2> ...]
#   Remove the given keys from state.apps.<slug>. Used on the enable
#   success path to clear stale failure messages that _state_app_set
#   left behind on a prior failed attempt — passing an empty string to
#   _state_app_set would only overwrite-with-empty, leaving a noisy key
#   in state.json that the admin card still treats as truthy in some
#   render paths.
_state_app_clear_keys() {
  local slug="$1"; shift
  [[ "$#" -eq 0 ]] && return 0
  python3 - "$VIBE_STATE_FILE" "$slug" "$@" <<'PYEOF'
import json, sys, os, datetime, fcntl
path, slug, *keys = sys.argv[1:]
_lk = open(path + ".lock", "w")
fcntl.flock(_lk.fileno(), fcntl.LOCK_EX)
try:
    with open(path) as f:
        s = json.load(f)
except (FileNotFoundError, ValueError):
    sys.exit(0)
entry = s.get("apps", {}).get(slug)
if not entry:
    sys.exit(0)
changed = False
for k in keys:
    if k in entry:
        del entry[k]
        changed = True
if not changed:
    sys.exit(0)
entry["at"] = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
tmp = path + ".tmp"
with open(tmp, "w") as f:
    json.dump(s, f, indent=2, sort_keys=True)
    f.write("\n")
os.replace(tmp, path)
PYEOF
}

# Standalone entry. Supports:
#   bash enable-app.sh <slug>             actually enable the app
#   bash enable-app.sh --dry-run <slug>   pre-flight only; no state mutation
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  case "${1:-}" in
    --dry-run)
      shift
      ENABLE_DRY_RUN=1 enable_app "${1:?slug required}"
      ;;
    -h|--help)
      cat <<EOF
Usage:
  bash enable-app.sh <slug>            Enable the app (the real thing).
  bash enable-app.sh --dry-run <slug>  Pre-flight check only — validates
                                       manifest, core stack, env render.
                                       No state mutation, no containers
                                       touched. Useful for "would this
                                       work?" before committing.
EOF
      exit 0
      ;;
    *)
      enable_app "${1:?slug required}"
      ;;
  esac
fi
