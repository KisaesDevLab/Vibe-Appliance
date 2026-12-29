#!/usr/bin/env bash
# lib/identity.sh — Vibe Auth (single sign-on) lifecycle for products.
#
# Idempotency: every action converges. `register` on an already-registered
#   product re-uses its client_id and only rewrites the env block;
#   `mode` with the current mode is a no-op recreate; `disable` on an
#   unregistered product just clears keys.
# Reverse: `disable <slug>` undoes `register <slug>`; `disable-all` undoes
#   `register-all` (run when vibe-auth itself is disabled).
#
# Usage (spawned by the console like every other lifecycle script, or via
# `sudo vibe identity ...`):
#   identity.sh status <slug> [--no-verify] → JSON on stdout; also asks the product whether break-glass signs in (breakglassCheck) unless --no-verify
#   identity.sh register <slug>          → register with the broker, write VIBE_OIDC_*, recreate, ensure break-glass ("Fix")
#   identity.sh rotate <slug>            → new client secret, rewrite env, recreate
#   identity.sh disable <slug>           → drop registration, clear VIBE_OIDC_*, VIBE_AUTH_MODE=local, recreate
#   identity.sh unregister <slug>        → drop the broker registration only (product is being disabled)
#   identity.sh mode <slug> <local|both|oidc_only>
#   identity.sh rotate-breakglass <slug>  → new break-glass password (reactivates a disabled account)
#   identity.sh breakglass-status <slug>  → JSON: is the break-glass account really usable? (asks the product; verifies the stored password)
#   identity.sh recheck-breakglass [slug] [reason] → re-test every product in oidc_only (after a DB restore); red alert, never a mode change
#   identity.sh breakglass-alerts         → JSON: the open re-check alerts, by slug
#   identity.sh access <slug> [open|restricted] [everyone|none] → who may use single sign-on for this product
#   identity.sh setup-token              → JSON {token,done,url}
#   identity.sh rebase                   → re-derive issuers/redirects after a routing change
#   identity.sh address-drift            → JSON: did the host's LAN address change under the rendered URLs?
#   identity.sh reapply-address          → re-render + re-register vibe-auth and every registered product at the current address
#   identity.sh register-all             → every enabled sso.capable product (run after enabling vibe-auth)
#   identity.sh sync-idp-name            → every registered product's sign-in label to the firm name (after the setup wizard)
#   identity.sh disable-all              → every registered product back to local (run before disabling vibe-auth)
#   identity.sh portal-gate <status|on|off|access [open|restricted] [everyone|none]>
#                                        → the client portal's sign-in gate (LANDING_REQUIRE_VIBE_AUTH; see below)
#
# Contract with the broker: docs in kisaes/vibe-auth COMPAT.md §2.3.
# Secrets never appear on a command line: JSON bodies go over stdin to
# `docker exec -i vibe-console curl`, the same in-network path the health
# probes use, so this works in every routing mode.

# shellcheck shell=bash
VIBE_DIR="${VIBE_DIR:-/opt/vibe}"
VIBE_ENV_DIR="${VIBE_ENV_DIR:-${VIBE_DIR}/env}"

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  set -euo pipefail
  _self_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  APPLIANCE_DIR="${APPLIANCE_DIR:-$(cd "${_self_dir}/.." && pwd)}"
  export APPLIANCE_DIR
  # shellcheck source=/dev/null
  for _f in log.sh compose-files.sh state.sh secrets.sh health-probe.sh db-bootstrap.sh render-caddyfile.sh render-haproxy.sh enable-app.sh; do
    . "${_self_dir}/${_f}"
  done
  log_init
fi

# The one definition of an operator-owned env key (see the file header).
if ! declare -F operator_owned_keys >/dev/null 2>&1; then
  # shellcheck source=/dev/null
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/operator-keys.sh"
fi

VA_SLUG="vibe-auth"
VA_ENV="${VIBE_ENV_DIR}/${VA_SLUG}.env"
VA_UPSTREAM="http://vibe-auth:8080"

# ---------------------------------------------------------------- Sentinel
#
# A unit with runtime "sentinel" (Vibe Sentinel's control plane) is installed
# by vibe-sentinel-installer into its own compose project, not by this
# appliance. Its sign-on settings live in the installer's .env, which keeps
# VIBE_AUTH_MODE and VIBE_OIDC_* across its own re-runs (its lib/secrets.sh),
# and only the installer can re-merge its compose and recreate its API
# (modules/core/apply-identity.sh). Every step below that touches a
# product's env file, containers or health goes through these accessors.
# They need the host: the console runs Sentinel's sign-on actions as the
# sentinel-identity host action (lib/host-runner.sh).
SENTINEL_ETC="${SENTINEL_ETC:-/etc/vibe-sentinel}"
SENTINEL_ID_ENV="${SENTINEL_ID_ENV:-${SENTINEL_ETC}/.env}"
SENTINEL_INSTALLER_DIR="${SENTINEL_INSTALLER_DIR:-/opt/vibe-sentinel-installer}"
SENTINEL_APPLY_IDENTITY="${SENTINEL_APPLY_IDENTITY:-${SENTINEL_INSTALLER_DIR}/modules/core/apply-identity.sh}"

_id_is_sentinel() {
  [[ "$(_id_sso_field "$1" 'data.get("runtime") or "appliance"' appliance)" == "sentinel" ]]
}

# The product's env file: the appliance's per-app file, or Sentinel's .env.
_id_env_file() {
  if _id_is_sentinel "$1"; then printf '%s' "$SENTINEL_ID_ENV"
  else printf '%s/%s.env' "$VIBE_ENV_DIR" "$1"; fi
}

# Installed on this host: the installer writes the merged compose file only
# after its preflight passes (its config.json comes earlier).
_id_sentinel_installed() { [[ -s "${SENTINEL_ETC}/compose.yml" ]]; }

# Write one key into the product's env file. Into Sentinel's .env only
# VIBE_AUTH_MODE and VIBE_OIDC_* (the keys the installer leaves to the
# appliance), atomically, mode 600. The value travels on stdin.
_id_env_set() {
  local slug="$1" k="$2" v="$3"
  if ! _id_is_sentinel "$slug"; then secrets_set_kv_per_app "$slug" "$k" "$v"; return; fi
  [[ "$k" == "VIBE_AUTH_MODE" || "$k" == VIBE_OIDC_* ]] \
    || die "refusing to write ${k} into ${SENTINEL_ID_ENV}: only VIBE_AUTH_MODE and VIBE_OIDC_* are the appliance's to write there."
  [[ -f "$SENTINEL_ID_ENV" ]] || die "${slug}: ${SENTINEL_ID_ENV} is missing, so Sentinel is not installed on this host." \
    "Install Sentinel first (Apps → Security & Compliance → Set up Sentinel), then register it."
  printf '%s' "$v" | python3 -c 'import os, sys
p, k = sys.argv[1:3]
v = sys.stdin.read()
lines = open(p).read().split("\n")
out, done = [], False
for l in lines:
    if l.split("=", 1)[0] == k:
        if not done:
            out.append(k + "=" + v); done = True
        continue
    out.append(l)
if not done:
    while out and out[-1] == "": out.pop()
    out.append(k + "=" + v)
tmp = "%s.tmp.%d" % (p, os.getpid())
with open(tmp, "w") as f: f.write("\n".join(out).rstrip("\n") + "\n")
os.chmod(tmp, 0o600); os.replace(tmp, p)' "$SENTINEL_ID_ENV" "$k"
}

# Sentinel's settings live on the host. The console container cannot see
# them, so a Sentinel action there would misreport or half-apply.
_id_sentinel_host_only() {
  _id_is_sentinel "$1" || return 0
  declare -F state_in_container >/dev/null && state_in_container || return 0
  die "${1} is Vibe Sentinel, whose sign-on settings live on the host (${SENTINEL_ETC}); this cannot run in the console container. Nothing was changed." \
      "The console's Single sign-on panel runs it as a host action. From a shell on the server: sudo vibe identity <action> ${1}"
}

# GET /auth/status from inside the Sentinel API container: the appliance's
# networks do not reach Sentinel's (its compose project has its own).
_id_sentinel_auth_status() {
  local c port up
  c="$(_id_breakglass_container "$1")"
  [[ -n "$c" ]] || return 1
  up="$(_id_auth_upstream "$1")"; port="${up##*:}"
  [[ "$port" =~ ^[0-9]+$ ]] || port=4600
  docker exec -i "$c" node -e 'fetch("http://127.0.0.1:" + process.argv[1] + "/auth/status").then(r => r.ok ? r.text() : process.exit(1)).then(t => process.stdout.write(t || "")).catch(() => process.exit(1))' "$port" 2>/dev/null </dev/null
}

# ---------------------------------------------------------------- helpers

_id_manifest() { printf '%s' "${APPLIANCE_DIR}/console/manifests/$1.json"; }

# The broker mounts its console API under VIBE_AUTH_BASE_PATH (rendered
# from @VITE_BASE_PATH@): "/vibe-auth" in every path-mounted mode, "" when
# the app is root-served (subdomain-per-app). Read it from the env file
# rather than hardcoding it, or every API call 404s in that mode.
_id_va_base() {
  local b; b="$(_extract_env_value "$VA_ENV" VIBE_AUTH_BASE_PATH)"
  b="${b#/}"; b="${b%/}"
  [[ -n "$b" ]] && printf '/%s' "$b"
  return 0
}

# Browser-facing origin of vibe-auth, scheme included, exactly as the
# template rendered it into VIBE_AUTH_APPLIANCE_ORIGIN (there is no
# ALLOWED_ORIGIN in vibe-auth.env). In LAN mode the origin is http://<ip>:
# Caddy does bind :443 with `tls internal`, but its internal CA never
# issues a certificate for a bare IP, so https://<ip> fails the TLS
# handshake (ERR_SSL_PROTOCOL_ERROR) and every product runs on http with
# SESSION_SECURE=false. This used to rewrite http→https and the first LAN
# enable produced setup links nothing could open. Broker ≥1.0.2 derives
# its own scheme from the same origin, so the two agree.
_id_va_origin() {
  local o; o="$(_extract_env_value "$VA_ENV" VIBE_AUTH_APPLIANCE_ORIGIN)"
  [[ -n "$o" ]] || die "VIBE_AUTH_APPLIANCE_ORIGIN missing in ${VA_ENV}. Fix: sudo vibe enable vibe-auth (re-renders the env file), then retry."
  printf '%s' "$o"
}

# Scheme of that origin ("http" or "https"), for the broker's /rebase body.
_id_va_scheme() {
  local o; o="$(_id_va_origin)"
  case "$o" in http://*) printf 'http' ;; *) printf 'https' ;; esac
}

# Broker base URL as the browser reaches it: origin + base path. Fails
# (rather than printing a host-less path) when the origin is missing.
_id_va_public_base() {
  local o; o="$(_id_va_origin)" || return 1
  printf '%s%s' "$o" "$(_id_va_base)"
}

_id_sso_field() {
  # _id_sso_field <slug> <python expr over data["sso"]> [default]
  local m; m="$(_id_manifest "$1")"
  [[ -f "$m" ]] || { printf '%s' "${3:-}"; return 0; }
  python3 - "$m" "$2" "${3:-}" <<'PYEOF' 2>/dev/null || printf '%s' "${3:-}"
import json, sys
m, expr, default = sys.argv[1:4]
try:
    data = json.load(open(m))
    sso = data.get("sso") or {}
    v = eval(expr, {"data": data, "sso": sso, "json": json})
    print(v if isinstance(v, str) else json.dumps(v))
except Exception:
    print(default)
PYEOF
}

_id_sso_declared() { [[ "$(_id_sso_field "$1" 'sso.get("capable", False)' false)" == "true" ]]; }

# host:port that serves the product's /auth/* — sso.internalUrl when the
# manifest declares it (the same precedence the registration body uses,
# so matcher ORDER is never load-bearing), else its first matcher under
# /auth (the path itself or a sub-path: /authors/* is not /auth), else
# the routing default upstream. Empty when unknown.
_id_auth_upstream() {
  local v
  v="$(_id_sso_field "$1" '(str(sso.get("internalUrl") or "").split("://")[-1].rstrip("/") or next((str(x.get("upstream","")) for x in ((data.get("routing") or {}).get("matchers") or []) if str(x.get("path","")) == "/auth" or str(x.get("path","")).startswith("/auth/")), "") or str((data.get("routing") or {}).get("default_upstream") or ""))' '')"
  [[ "$v" == "null" ]] && v=""
  printf '%s' "$v"
}

_id_app_enabled() {
  if _id_is_sentinel "$1"; then _id_sentinel_installed && return 0; fi
  python3 -c "import json;print('1' if (json.load(open('${VIBE_STATE_FILE}')).get('apps',{}).get('$1',{}).get('enabled')) else '0')" 2>/dev/null | grep -q 1
}

# Body of a GET, through the same vibe-console curl the health probe uses.
# Separate function so the script tests can stub it.
_id_probe_body() {
  docker exec vibe-console curl -s --max-time 5 "$1" 2>/dev/null || true
}

# 0 when something speaks HTTP at host:port $1, whatever the status.
_id_answers_http() {
  local code
  code="$(docker exec vibe-console curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://$1/auth/status" 2>/dev/null)" || true
  [[ "$code" =~ ^[1-5][0-9][0-9]$ ]]
}

# Runtime detection. A product can gain SSO in a release before the appliance
# ships the matching manifest: every product embedding @kisaesdevlab/vibe-auth
# answers GET /auth/status (public, unprefixed — Caddy strips the prefix and so
# do we) on its api tier with the engine's JSON status. An ENABLED app that
# answers with THAT is SSO-capable whatever its vendored manifest says;
# registration then uses the package defaults (/auth/oidc/callback,
# /auth/oidc/backchannel, no public paths, `npx vibe-auth` break-glass).
# Declared capability never probes.
#
# The status code alone is not evidence: a product whose web tier serves a
# single-page app answers 200 with index.html for EVERY path, so vibe-ai-router
# and vibe-tx-converter — neither of which contains a line of SSO code — were
# detected, registered, recreated and then failed break-glass on the LAN box.
# Require the engine's shape: a JSON object with "mode" and an "oidc" object.
_id_sso_detected() {
  local slug="$1" up body
  _id_app_enabled "$slug" || return 1
  if _id_is_sentinel "$slug"; then
    body="$(_id_sentinel_auth_status "$slug")" || return 1
  else
    up="$(_id_auth_upstream "$slug")"
    [[ -n "$up" ]] || return 1
    probe_health_200 "http://${up}/auth/status" || return 1
    body="$(_id_probe_body "http://${up}/auth/status")"
  fi
  [[ -n "$body" ]] || return 1
  printf '%s' "$body" | python3 -c 'import json,sys
try:
    d = json.loads(sys.stdin.read())
except Exception:
    sys.exit(1)
sys.exit(0 if isinstance(d, dict) and "mode" in d and isinstance(d.get("oidc"), dict) else 1)' 2>/dev/null
}

# Registered = the broker's client id is in the product's env file. That is
# evidence of SSO support on its own: an app registered through runtime
# detection must stay manageable (disable-all, rebase, the panel) even
# while its api is down and /auth/status cannot answer.
_id_registered() {
  local env; env="$(_id_env_file "$1")"
  [[ -f "$env" && -n "$(_extract_env_value "$env" VIBE_OIDC_CLIENT_ID)" ]]
}

_id_sso_capable() { _id_sso_declared "$1" || _id_registered "$1" || _id_sso_detected "$1"; }

# Operator-owned env keys for a product, one per line: the manifest's
# Tier-1 per-app Settings fields (lib/operator-keys.sh is the single
# definition, shared with the env re-render). Any VIBE_OIDC_* among them
# is operator policy (MFA at the IdP, JIT, fallback role, role map): the
# broker's registration block never overwrites it and `disable` never
# strips it. A manifest entry without a Tier-1 ui block is documentation
# only, so documenting VIBE_OIDC_CLIENT_ID never blocks registration.
_id_operator_keys() { operator_owned_keys "$(_id_manifest "$1")"; }

# Refuse an action on an app that is not SSO-capable and not registered.
# Without this, `disable` on a plain app wrote VIBE_AUTH_MODE=local into
# its env and force-recreated it.
_id_require_target() {
  local slug="$1"
  [[ -f "$(_id_manifest "$slug")" ]] \
    || die "${slug}: unknown app — no manifest at $(_id_manifest "$slug"). Common causes: a typo in the slug, or an app newer than this appliance build." \
           "Diagnose: ls ${APPLIANCE_DIR}/console/manifests/ ; Fix: use a slug from that list, or update the appliance from the console's Updates panel and retry."
  _id_sso_capable "$slug" && return 0
  die "${slug} is not SSO-capable and not registered with vibe-auth: its manifest declares no sso block, its env has no VIBE_OIDC_CLIENT_ID and its api does not answer /auth/status. Nothing was changed." \
      "Diagnose: sudo vibe identity status ${slug} ; sudo docker exec vibe-console curl -s -o /dev/null -w '%{http_code}\n' http://$(_id_auth_upstream "$slug")/auth/status (200 = SSO support). Fix: update ${slug} to a release with Vibe Auth support, then Register it on the console's Single sign-on panel."
}

_id_va_enabled() {
  python3 -c "import json;print('1' if (json.load(open('${VIBE_STATE_FILE}')).get('apps',{}).get('${VA_SLUG}',{}).get('enabled')) else '0')" 2>/dev/null | grep -q 1
}

_id_va_healthy() {
  # /health is served unprefixed in every base-path configuration.
  probe_health_200 "${VA_UPSTREAM}/health" 2>/dev/null
}

_id_console_token() {
  local t; t="$(_extract_env_value "$VA_ENV" VIBE_AUTH_CONSOLE_TOKEN)"
  [[ -n "$t" ]] || die "VIBE_AUTH_CONSOLE_TOKEN missing in ${VA_ENV}; enable vibe-auth first (Apps panel or: sudo vibe enable vibe-auth)"
  printf '%s' "$t"
}

# _id_api <METHOD> <path> [json-body]  → response body on stdout; exit 1 on HTTP >= 400
# The console token travels on stdin (first line), never in argv, so it is
# not visible in `ps` on the host while the call runs. `read` in a POSIX
# sh consumes exactly one line from a pipe; curl then reads the rest as
# the request body.
_id_api() {
  local method="$1" path="$2" body="${3:-}"
  local token; token="$(_id_console_token)"
  local out code
  out="$(printf '%s\n%s' "$token" "$body" | docker exec -i vibe-console sh -c \
    'IFS= read -r t; curl -s -o /tmp/id.out -w "%{http_code}" -X "$0" -H "Authorization: Bearer $t" -H "Content-Type: application/json" --data-binary @- "$1"; echo; cat /tmp/id.out' \
    "$method" "${VA_UPSTREAM}$(_id_va_base)${path}")" || return 1
  code="${out%%$'\n'*}"; body="${out#*$'\n'}"
  printf '%s' "$body"
  [[ "$code" =~ ^2 ]] || { log_error "vibe-auth API ${method} ${path} → HTTP ${code}: ${body:0:300}"; return 1; }
}

# The product's browser base URL: ALLOWED_ORIGIN + VITE_BASE_PATH (sans
# trailing slash), forced to https — Caddy serves :443 in every mode.
_id_product_base_url() {
  local slug="$1" env origin base
  env="$(_id_env_file "$slug")"
  if _id_is_sentinel "$slug"; then
    # The installer renders Sentinel's public address (its own ingress).
    base="$(_extract_env_value "$env" VIBE_OIDC_PUBLIC_URL)"
    [[ -n "$base" ]] || die "VIBE_OIDC_PUBLIC_URL missing in ${env}; re-run the Sentinel installer (sudo bash ${SENTINEL_INSTALLER_DIR}/install.sh)"
    printf '%s' "${base%/}"
    return 0
  fi
  origin="$(_extract_env_value "$env" ALLOWED_ORIGIN)"
  [[ -n "$origin" ]] || die "ALLOWED_ORIGIN missing in ${env}; enable ${slug} first"
  # Scheme as rendered: http://<ip> in LAN. Rewriting to https here made the
  # broker register https redirect URIs for a product the browser reaches
  # over http, so every LAN sign-in failed on redirect_uri mismatch.
  base="$(_extract_env_value "$env" VITE_BASE_PATH)"
  base="${base%/}"
  [[ "$base" == "/" ]] && base=""
  printf '%s%s' "$origin" "$base"
}

_id_registration_body() {
  local slug="$1" base_url="$2" m; m="$(_id_manifest "$slug")"
  python3 - "$m" "$slug" "$base_url" <<'PYEOF'
import json, sys
m, slug, base_url = sys.argv[1:4]
data = json.load(open(m)); sso = data.get("sso") or {}
routing = data.get("routing") or {}
# Back-channel logout target: the tier that serves /auth/* — an explicit matcher for it,
# else sso.internalUrl, else the default upstream. Caddy strips the prefix, so no path.
auth_matcher = next((x for x in (routing.get("matchers") or [])
                     if str(x.get("path", "")) == "/auth" or str(x.get("path", "")).startswith("/auth/")), None)
internal = sso.get("internalUrl") or ("http://" + auth_matcher["upstream"] if auth_matcher else "http://" + routing.get("default_upstream", ""))
print(json.dumps({
    "slug": slug,
    "displayName": data.get("displayName") or slug,
    "baseUrl": base_url,
    "internalUrl": internal,
    "redirectPaths": sso.get("redirectPaths") or ["/auth/oidc/callback"],
    "logoutPaths": sso.get("logoutPaths") or ["/auth/oidc/backchannel"],
    "publicPaths": sso.get("publicPaths") or [],
    "edgeGate": bool(sso.get("edgeGate", False)),
}))
PYEOF
}

# Write the VIBE_OIDC_* block (JSON "env" object) into the product's env file.
# Keys the manifest declares are operator-owned (see _id_operator_keys)
# and are never overwritten here, even if a broker release starts
# returning one.
_id_write_env_block() {
  local slug="$1" json="$2" k v owned
  owned="$(_id_operator_keys "$slug")"
  while IFS=$'\t' read -r k v; do
    [[ -n "$k" ]] || continue
    if grep -qxF -- "$k" <<< "$owned"; then
      log_info "keeping operator-set ${k} for ${slug}; the broker's value is ignored" slug="$slug"
      continue
    fi
    # The broker's internal address is a container on vibe_net. Sentinel runs
    # on its own network, so with it Sentinel never reached Authentik and every
    # sign-in answered 503. Blank: it uses the public issuer.
    if [[ "$k" == "VIBE_OIDC_INTERNAL_BASE" ]] && _id_is_sentinel "$slug"; then v=""; fi
    _id_env_set "$slug" "$k" "$v"
  done < <(python3 -c 'import json,sys; e=json.load(sys.stdin).get("env",{}); [print(k, v, sep="\t") for k,v in e.items() if k.startswith("VIBE_OIDC_")]' <<< "$json")
}

# Strips the broker-written VIBE_OIDC_* block only. Operator-owned keys
# (manifest-declared, e.g. VIBE_OIDC_REQUIRE_MFA_AMR) stay: stripping
# them dropped the MFA requirement to the package default (false) for
# every later re-registration.
_id_clear_env_block() {
  local slug="$1" f; f="$(_id_env_file "$1")"
  [[ -f "$f" ]] || return 0
  python3 - "$f" "$(_id_operator_keys "$slug")" <<'PYEOF'
import os, sys
p = sys.argv[1]
keep = set(k.strip() for k in sys.argv[2].split("\n") if k.strip())
def broker_key(l):
    return l.startswith("VIBE_OIDC_") and l.split("=", 1)[0] not in keep
lines = [l for l in open(p).read().split("\n") if not broker_key(l)]
tmp = f"{p}.tmp.{os.getpid()}"
with open(tmp, "w") as f: f.write("\n".join(lines).rstrip("\n") + "\n")
os.chmod(tmp, 0o600); os.replace(tmp, p)
PYEOF
}

# Recreate the product's containers so the new env_file is baked in
# (compose bakes env_file at create; `restart` is not enough), then gate on health.
_id_recreate() {
  local slug="$1" m services default_tag
  if _id_is_sentinel "$slug"; then
    # The installer re-merges its compose (which has .env baked in),
    # recreates only the API, waits for health and checks the values
    # reached the container.
    [[ -f "$SENTINEL_APPLY_IDENTITY" ]] || die "${SENTINEL_APPLY_IDENTITY} is missing: the Sentinel installer on this host predates single sign-on from the appliance." \
      "Update it: sudo git -C ${SENTINEL_INSTALLER_DIR} pull --ff-only, then retry."
    log_step "applying identity settings to ${slug} (Sentinel installer)"
    bash "$SENTINEL_APPLY_IDENTITY" </dev/null 2>&1 | tee -a "$VIBE_LOG_FILE" >&2 \
      || die "${slug}: the Sentinel installer could not apply the identity settings; see the lines above." \
             "Diagnose: sudo docker compose -p vibe-sentinel logs sentinel-api --tail 100 ; Fix: sudo vibe identity disable ${slug} to fall back to local sign-in"
    return 0
  fi
  m="$(_id_manifest "$slug")"
  services="$(_id_recreate_services "$slug")"
  [[ -n "$services" ]] || die "could not derive services for ${slug}"
  default_tag="$(_manifest_field "$m" 'data["image"]["defaultTag"]')"
  APP_TAG="$(app_image_tag "$slug" "${default_tag:-latest}")"
  export APP_TAG
  log_step "recreating ${slug} to apply identity settings" services="$services"
  # shellcheck disable=SC2086
  ( cd "$APPLIANCE_DIR" && compose_files "$slug" && docker compose "${COMPOSE_FILES[@]}" up -d --force-recreate --no-deps $services ) \
    2>&1 | tee -a "$VIBE_LOG_FILE" >&2 \
    || die "compose up failed for ${slug}; see ${VIBE_LOG_FILE}"
  _wait_for_app_health "$slug" "$m" \
    || die "${slug} did not become healthy after recreate. Diagnose: sudo docker logs $(_id_breakglass_container "$slug") --tail 100 ; Fix: sudo vibe identity disable ${slug} to fall back to local sign-in"
}

# ---------------------------------------------------------------- break-glass
#
# The break-glass PASSWORD lives here (vibe-auth.env); the ACCOUNT and its
# hash live in the product's database. They drift apart silently: a product
# database restore, `update --rollback --with-db`, an admin disabling or
# demoting the account in the product UI. A stored password string is
# therefore not evidence of anything. Everything that used to test "is a
# password stored?" now asks the product (breakglass-status below).

# A product may decline break-glass on purpose (manifest sso.breakglassProvided:
# false — Vibe MyBooks keeps its own sign-in as the backup to single sign-on).
# Such a product is "not provided", never "failed": nothing is provisioned,
# rotated or verified, and oidc_only stays refused because nobody could get
# in if single sign-on went down.
_id_breakglass_provided() {
  local v; v="$(_id_sso_field "$1" 'sso.get("breakglassProvided", True) is not False' 'true' | tr -d '')"
  [[ "$v" != "false" ]]
}

_id_breakglass_key() { local u; u="$(printf '%s' "$1" | tr 'a-z-' 'A-Z_')"; printf 'VIBE_BREAKGLASS_PASSWORD_%s' "$u"; }

_id_breakglass_container() {
  if _id_is_sentinel "$1"; then
    # A service of Sentinel's compose project; its container name is
    # compose's, so ask the installer.
    [[ -f "$SENTINEL_APPLY_IDENTITY" ]] && bash "$SENTINEL_APPLY_IDENTITY" --container 2>/dev/null </dev/null | head -n1
    return 0
  fi
  _id_sso_field "$1" 'sso.get("breakglassService") or (data["slug"] + "-server")' "$1-server"
}

# What the operator types into the product's /login/local form. Products
# that sign people in by email and validate the field as an email (Vibe
# 1099) reject the bare username, so their manifest names the address.
_id_breakglass_identifier() {
  _id_sso_field "$1" 'sso.get("breakglassIdentifier") or "vibe-breakglass"' 'vibe-breakglass'
}

# argv of the break-glass CLI, one element per line, with the literal
# `ensure` element replaced by $2 (rotate | status | verify).
_id_breakglass_argv() {
  local slug="$1" verb="$2" cmd_json
  cmd_json="$(_id_sso_field "$slug" 'sso.get("breakglassCommand") or ["npx","vibe-auth","breakglass","ensure","--json"]' '["npx","vibe-auth","breakglass","ensure","--json"]')"
  python3 -c 'import json,sys; [print(sys.argv[2] if x == "ensure" else x) for x in json.loads(sys.argv[1])]' "$cmd_json" "$verb" | tr -d '\r'
}

# Ensure (or rotate) the product's vibe-breakglass admin (D12). The password
# is captured once → vibe-auth.env. Returns 1 when the CLI could not run.
_id_breakglass() {
  local slug="$1" action="${2:-ensure}" container out line
  container="$(_id_breakglass_container "$slug")"
  local -a cmd=()
  while IFS= read -r line; do [[ -n "$line" ]] && cmd+=("$line"); done < <(_id_breakglass_argv "$slug" "$action")
  log_step "provisioning break-glass admin in ${container}" slug="$slug"
  local errf why; errf="$(mktemp)"
  if ! out="$(docker exec -i "$container" "${cmd[@]}" 2>"$errf" </dev/null)"; then
    cat "$errf" >>"$VIBE_LOG_FILE"
    # The CLI says why in one "vibe-auth: ..." line, for example that the
    # app's own setup wizard is not finished. That beats our guesses.
    why="$(sed -n 's/^vibe-auth: //p' "$errf" | tail -n1 | cut -c1-400)"
    rm -f "$errf"
    if [[ -n "$why" ]]; then
      log_warn "no break-glass account in ${slug} yet: ${why}" slug="$slug"
      return 1
    fi
    log_warn "break-glass provisioning failed in ${container}; oidc_only will stay refused for ${slug}. Common causes: the app image predates Vibe Auth support, or the manifest's sso.breakglassService / sso.breakglassCommand do not match the image." slug="$slug"
    log_warn "Diagnose: sudo docker exec -it ${container} ${cmd[*]} ; Fix: update ${slug} and the appliance, then: sudo vibe identity register ${slug}" slug="$slug"
    return 1
  fi
  cat "$errf" >>"$VIBE_LOG_FILE"; rm -f "$errf"
  local pw status ident
  pw="$(python3 -c 'import json,sys
t=sys.stdin.read()
d=None
for l in reversed([x for x in t.splitlines() if x.strip().startswith("{")]):
    try:
        d=json.loads(l); break
    except Exception: pass
print((d or {}).get("password",""))' <<< "$out" 2>/dev/null || true)"
  status="$(python3 -c 'import json,sys
t=sys.stdin.read()
d=None
for l in reversed([x for x in t.splitlines() if x.strip().startswith("{")]):
    try:
        d=json.loads(l); break
    except Exception: pass
print((d or {}).get("status","") if d is not None else "unparsable")' <<< "$out" 2>/dev/null || true)"
  if [[ "$status" == "unparsable" || -z "$status" ]]; then
    log_warn "break-glass CLI in ${container} printed no JSON; treating it as a failure. Diagnose: sudo docker exec -it ${container} ${cmd[*]}" slug="$slug"
    return 1
  fi
  ident="$(_id_breakglass_identifier "$slug")"
  local where="the product's /login/local page"
  _id_is_sentinel "$slug" && where="$(_extract_env_value "$SENTINEL_ID_ENV" VIBE_OIDC_PUBLIC_URL)/api/auth/break-glass"
  if [[ -n "$pw" ]]; then
    secrets_set_kv_per_app "$VA_SLUG" "$(_id_breakglass_key "$slug")" "$pw"
    # Shown ONCE here (console captures stdout) and archived in CREDENTIALS.txt.
    printf '\n==== BREAK-GLASS (%s) ====\nsign in as: %s\npassword:   %s\nwhere:      %s\nStored under %s in %s and in %s/CREDENTIALS.txt\n===========================\n\n' \
      "$slug" "$ident" "$pw" "$where" "$(_id_breakglass_key "$slug")" "$VA_ENV" "$VIBE_DIR"
    declare -F secrets_write_credentials >/dev/null && secrets_write_credentials >/dev/null 2>&1 || true
  else
    log_info "break-glass admin already present for ${slug} (${status}); password unchanged" slug="$slug"
  fi
}

# breakglass-status <slug> → one JSON document on stdout. Read-only.
#
#   stored           a password is kept on the appliance for this product
#   probed           the product answered `breakglass status`
#   exists/active/admin
#   ready            the PRODUCT says the account can be used in an outage
#                    (incl. product rules: second factor enrolled, not locked,
#                    no forced password change — package >= 1.0.6 or the
#                    manifest's sso.breakglassStatusCommand)
#   passwordChecked  the product can verify a password (package >= 1.0.6 and
#                    UserAdapter.verifyLocalPassword)
#   passwordMatches  the stored password still authenticates
#   ok               stored AND ready AND not (passwordChecked and mismatch)
#   provided         false when the manifest says the product has no
#                    break-glass account by design (sso.breakglassProvided)
#   state            verified     ok, and the product confirmed the stored
#                                 password signs in
#                    unverified   ok, but the password could not be checked
#                                 (adapter without verifyLocalPassword, or
#                                 the verify command did not answer)
#                    not_ready    not ok: see problems[]
#                    not_provided the product declines break-glass (no exec)
#   problems[]       why not, in words an operator can act on
#
# The stored password travels on stdin to `docker exec -i`, never in argv.
id_breakglass_status() {
  local slug="$1" container pw stored=false out="" cout="" vout="" rc=0 line
  container="$(_id_breakglass_container "$slug")"
  if ! _id_breakglass_provided "$slug"; then
    python3 -c 'import json,sys
slug, ident, container = sys.argv[1:4]
print(json.dumps({"slug": slug, "identifier": ident, "container": container, "provided": False, "state": "not_provided",
  "stored": False, "probed": False, "exists": None, "active": None, "admin": None, "ready": False,
  "passwordChecked": False, "passwordMatches": None, "ok": False,
  "problems": [f"{slug} does not provide a break-glass account (by design, per its manifest): it keeps its own sign-in as the backup to single sign-on, so oidc_only is not offered"],
  "fix": None}))' "$slug" "$(_id_breakglass_identifier "$slug")" "$container"
    return 0
  fi
  pw="$(_extract_env_value "$VA_ENV" "$(_id_breakglass_key "$slug")")"
  [[ -n "$pw" ]] && stored=true

  local -a cmd=() vcmd=() ccmd=()
  while IFS= read -r line; do [[ -n "$line" ]] && cmd+=("$line"); done < <(_id_breakglass_argv "$slug" status)
  while IFS= read -r line; do [[ -n "$line" ]] && vcmd+=("$line"); done < <(_id_breakglass_argv "$slug" verify)
  while IFS= read -r line; do [[ -n "$line" ]] && ccmd+=("$line"); done < <(_id_sso_field "$slug" '"\n".join(sso.get("breakglassStatusCommand") or [])' '' | tr -d '\r')

  out="$(docker exec -i "$container" "${cmd[@]}" 2>>"${VIBE_LOG_FILE:-/dev/null}" </dev/null)" || rc=$?
  if [[ ${#ccmd[@]} -gt 0 ]]; then
    cout="$(docker exec -i "$container" "${ccmd[@]}" 2>>"${VIBE_LOG_FILE:-/dev/null}" </dev/null)" || cout=""
  fi
  if [[ "$stored" == true && $rc -eq 0 ]]; then
    vout="$(printf '%s' "$pw" | docker exec -i "$container" "${vcmd[@]}" 2>>"${VIBE_LOG_FILE:-/dev/null}")" || vout=""
  fi

  python3 - "$slug" "$stored" "$rc" "$(_id_breakglass_identifier "$slug")" "$container" "$out" "$cout" "$vout" <<'PYEOF'
import json, sys
slug, stored, rc, ident, container, out, cout, vout = sys.argv[1:9]
stored = stored == "true"

def last_json(text):
    for l in reversed([x for x in (text or "").splitlines() if x.strip().startswith("{")]):
        try:
            return json.loads(l)
        except Exception:
            pass
    return None

st = last_json(out) if rc == "0" else None
custom = last_json(cout)
ver = last_json(vout)
problems = []
r = {"slug": slug, "identifier": ident, "container": container, "provided": True, "stored": stored, "probed": st is not None,
     "exists": None, "active": None, "admin": None, "ready": False,
     "passwordChecked": False, "passwordMatches": None}

if st is None:
    problems.append(f"could not run the break-glass status command in {container}: the container is down, the image predates Vibe Auth support, or the manifest's sso.breakglassService/breakglassCommand do not match the image")
else:
    r["exists"] = bool(st.get("exists"))
    r["active"] = bool(st.get("active"))
    # package < 1.0.6 reports no admin/ready: the role cannot be judged here.
    r["admin"] = st.get("admin") if "admin" in st else None
    if not r["exists"]:
        problems.append("the account does not exist in the product (database restored or reset?)")
    elif not r["active"]:
        problems.append("the account is disabled in the product")
    if r["admin"] is False:
        problems.append("the account is no longer an administrator in the product")
    for p in (st.get("problems") or []):
        if isinstance(p, str) and p not in problems and not p.startswith("account ") and not p.startswith("role is"):
            problems.append(p)
    for k in ("secondFactorEnrolled", "locked", "mustChangePassword"):
        if k in st:
            r[k] = st[k]

if custom is not None:
    # A product's own readiness script (e.g. Vibe 1040: the second factor).
    for k in ("secondFactorEnrolled", "locked", "mustChangePassword"):
        if k in custom:
            r[k] = custom[k]
    if custom.get("secondFactorEnrolled") is False and not any("second factor" in p for p in problems):
        problems.append("a second factor is required for this account and none is enrolled: sign in once at /login/local and enrol an authenticator NOW, not during an outage")
    if custom.get("ready") is False and not problems:
        problems.append("the product reports the break-glass account is not ready")

if not stored:
    problems.append("no break-glass password is stored on the appliance")

if ver is not None and ver.get("checked") is True:
    r["passwordChecked"] = True
    r["passwordMatches"] = bool(ver.get("matches"))
    if not r["passwordMatches"]:
        problems.append("the stored password no longer signs in (the product database was restored, or the password was changed in the product)")

r["ready"] = st is not None and r["exists"] is True and r["active"] is True and r["admin"] is not False and not [p for p in problems if "stored" not in p and "no longer signs in" not in p]
r["ok"] = bool(stored and r["ready"] and r["passwordMatches"] is not False)
r["problems"] = problems
r["state"] = ("verified" if r["passwordChecked"] else "unverified") if r["ok"] else "not_ready"
if r["ok"]:
    r["fix"] = None
elif st is None:
    r["fix"] = f"sudo vibe identity register {slug}"
elif r["exists"] is False or not stored:
    r["fix"] = f"sudo vibe identity register {slug}   (recreates the account and stores a new password)"
elif r["passwordMatches"] is False or r["active"] is False:
    r["fix"] = f"sudo vibe identity rotate-breakglass {slug}   (reactivates the account and sets a new password)"
else:
    r["fix"] = "follow the problem text; then re-check"
print(json.dumps(r))
PYEOF
}

# Die unless the product's break-glass account is verifiably usable.
_id_require_breakglass_ok() {
  local slug="$1" why="$2" js ok probs fix
  if ! _id_breakglass_provided "$slug"; then
    die "${why} refused for ${slug}: it does not provide a break-glass account (by design, per its manifest), so nobody could sign in if single sign-on went down." \
        "It keeps its own sign-in as the backup: use mode 'both'. Fix: sudo vibe identity mode ${slug} both"
  fi
  js="$(id_breakglass_status "$slug")" || js='{}'
  ok="$(python3 -c 'import json,sys; print("1" if json.loads(sys.argv[1] or "{}").get("ok") else "0")' "$js" 2>/dev/null || echo 0)"
  if [[ "$ok" == "1" ]]; then
    # Owner 2026-12-06: "unverified" (an active admin, but the stored
    # password could not be tested) is ALLOWED, with a warning nobody can
    # miss. not_ready and not_provided stay refused (below / above).
    if [[ "$js" == *'"state": "unverified"'* ]]; then
      log_warn "WARNING: ${slug}'s break-glass account is an active admin, but the stored password could NOT be tested (the app version cannot verify it, or the check did not answer). ${why} is allowed, but nothing proves the password in the firm password manager still signs in. Test it NOW at ${slug}'s /login/local as $(_id_breakglass_identifier "$slug"); if it fails: sudo vibe identity rotate-breakglass ${slug}" slug="$slug"
    fi
    return 0
  fi
  probs="$(python3 -c 'import json,sys; print("; ".join(json.loads(sys.argv[1] or "{}").get("problems") or ["break-glass status unavailable"]))' "$js" 2>/dev/null || echo "break-glass status unavailable")"
  fix="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1] or "{}").get("fix") or "")' "$js" 2>/dev/null || true)"
  die "${why} refused for ${slug}: the break-glass account is not usable — ${probs}." \
      "Diagnose: sudo vibe identity breakglass-status ${slug} ; Fix: ${fix:-sudo vibe identity register ${slug}} ; then retry. While the product stays in 'both' mode, local passwords keep working."
}

# ---------------------------------------------------------------- re-check after restore
#
# A product database restore (update --rollback --with-db, the automatic
# restore after a failed update, a standby promote that places restored
# data) can silently break the stored-password/account pair. Products
# already in oidc_only never pass the mode guard again, so they are
# re-checked here. The mode is NEVER changed: a product whose break-glass
# is no longer `verified` gets a red alert (console Single sign-on panel,
# `vibe identity status`) and an error in the log, and the operator acts.
#
# Alerts live in one JSON file keyed by slug; a later check that comes back
# `verified` (or the product leaving oidc_only) clears its alert.

_id_bg_alerts_file() { printf '%s' "${VIBE_BG_ALERTS_FILE:-${VIBE_DIR}/data/identity/breakglass-alerts.json}"; }

# _id_bg_alert_write <slug> <set|clear> [status-json] [reason]
_id_bg_alert_write() {
  local f; f="$(_id_bg_alerts_file)"
  mkdir -p "$(dirname "$f")" 2>/dev/null || true
  python3 - "$f" "$1" "$2" "${3:-}" "${4:-}" <<'PYEOF' || log_warn "could not record the break-glass alert in ${f}" slug="$1"
import json, os, sys, time
path, slug, op, js, reason = sys.argv[1:6]
try:
    import fcntl
    _lk = open(path + ".lock", "w"); fcntl.flock(_lk.fileno(), fcntl.LOCK_EX)
except Exception:
    pass
try:
    data = json.load(open(path))
    if not isinstance(data, dict): data = {}
except Exception:
    data = {}
if op == "clear":
    if slug not in data: sys.exit(0)
    data.pop(slug, None)
else:
    try: st = json.loads(js or "{}")
    except Exception: st = {}
    data[slug] = {"slug": slug, "at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "reason": reason or "re-check",
                  "mode": "oidc_only", "state": st.get("state") or "unknown",
                  "problems": st.get("problems") or ["break-glass status unavailable"], "fix": st.get("fix")}
tmp = path + ".tmp"
with open(tmp, "w") as fh: json.dump(data, fh)
os.replace(tmp, path)
PYEOF
}

# breakglass-alerts → {"<slug>": {...}} (empty object when none). Read-only.
id_breakglass_alerts() {
  local f; f="$(_id_bg_alerts_file)"
  python3 - "$f" <<'PYEOF'
import json, sys
try:
    d = json.load(open(sys.argv[1])); print(json.dumps(d if isinstance(d, dict) else {}))
except Exception:
    print("{}")
PYEOF
}

# recheck-breakglass [slug] [reason]: every enabled SSO product (or one) in
# oidc_only is asked again. Never changes a mode; never fails the caller
# for a product that is not verified (exit 0) — it alerts instead.
id_recheck_breakglass() {
  local only="${1:-}" reason="${2:-re-check}" slug mode js state n=0 bad=0
  local -a slugs=()
  if [[ -n "$only" ]]; then slugs=("$only"); else
    while IFS= read -r slug; do [[ -n "$slug" ]] && slugs+=("$slug"); done < <(_id_enabled_sso_slugs | tr -d '\r')
  fi
  for slug in "${slugs[@]}"; do
    mode="$(_extract_env_value "$(_id_env_file "$slug")" VIBE_AUTH_MODE)"
    if [[ "$mode" != "oidc_only" ]]; then _id_bg_alert_write "$slug" clear; continue; fi
    n=$((n + 1))
    js="$(id_breakglass_status "$slug" 2>/dev/null)" || js=""
    state="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1] or "{}").get("state") or "unknown")' "$js" 2>/dev/null || echo unknown)"
    state="${state%$'\r'}"
    if [[ "$state" == "verified" ]]; then
      _id_bg_alert_write "$slug" clear
      log_ok "${slug} is in oidc_only and its break-glass still signs in (after ${reason})" slug="$slug"
    else
      bad=$((bad + 1))
      _id_bg_alert_write "$slug" set "$js" "$reason"
      local probs
      probs="$(python3 -c 'import json,sys; print("; ".join(json.loads(sys.argv[1] or "{}").get("problems") or []))' "$js" 2>/dev/null || true)"
      log_error "BREAK-GLASS ALERT: ${slug} is in oidc_only and, after ${reason}, its break-glass account is ${state}${probs:+: ${probs}}. If single sign-on goes down nobody can get into ${slug}. The mode was NOT changed. Diagnose: sudo vibe identity breakglass-status ${slug} ; Fix: sudo vibe identity rotate-breakglass ${slug} (or move it to 'both': sudo vibe identity mode ${slug} both)" slug="$slug"
    fi
  done
  log_info "break-glass re-check after ${reason}: ${n} product(s) in oidc_only, ${bad} alert(s)"
  return 0
}

_id_require_va() {
  _id_va_enabled || die "vibe-auth is not enabled. Enable it from the Apps panel or: sudo vibe enable vibe-auth"
  _id_va_healthy || die "vibe-auth is not healthy yet (broker/authentik still starting). Diagnose: sudo docker logs vibe-auth --tail 50 ; then retry."
}

# Every ENABLED app that is SSO-capable: declared in its manifest,
# already registered, or detected at runtime (see _id_sso_detected).
# Providers are excluded.
_id_enabled_sso_slugs() {
  local slug declared
  local runtime
  while IFS=$'\t' read -r slug declared runtime; do
    [[ -n "$slug" ]] || continue
    runtime="${runtime%$'\r'}"
    if [[ "$runtime" == "sentinel" ]]; then
      # Installed here, and only where its settings can be read: on the
      # host. In the console container Sentinel is left to the panel's
      # host action.
      declare -F state_in_container >/dev/null && state_in_container && continue
      _id_sentinel_installed || continue
    fi
    if [[ "$declared" == "1" ]]; then printf '%s\n' "$slug"
    elif _id_registered "$slug" || _id_sso_detected "$slug"; then printf '%s\n' "$slug"
    fi
  done < <(python3 - "$VIBE_STATE_FILE" "${APPLIANCE_DIR}/console/manifests" <<'PYEOF'
import json, os, sys
state, mdir = sys.argv[1:3]
apps = (json.load(open(state)).get("apps") or {})
for f in sorted(os.listdir(mdir)):
    if not f.endswith(".json") or f.startswith("_"): continue
    try: m = json.load(open(os.path.join(mdir, f)))
    except Exception: continue
    slug = m.get("slug") or f[:-5]
    if "identity" in (m.get("provides") or []): continue
    runtime = m.get("runtime") or "appliance"
    # A Sentinel unit counts when installed (checked in bash), whether or
    # not the console enabled it: it may have been installed from a shell.
    if runtime != "sentinel" and not (apps.get(slug) or {}).get("enabled"): continue
    print(slug, "1" if (m.get("sso") or {}).get("capable") else "0", runtime, sep="\t")
PYEOF
)
}

# ---------------------------------------------------------------- broker floor
#
# The appliance and the broker ship separately (`defaultTag: latest`), so a
# box can run a broker that predates what a product needs. Known floors:
#   1.0.2  scheme follows the appliance origin (plain http in LAN mode)
#   1.0.4  a sign-in that ENROLS a second factor carries amr "mfa"; a product
#          that requires MFA at the IdP (VIBE_OIDC_REQUIRE_MFA_AMR=true)
#          refuses every user's first sign-in on an older broker
#   1.0.5  per-product access (GET|PUT /registrations/<slug>/access)
#   1.0.9  serves on the appliance origin host verbatim; needed when the
#          sign-in host is not literally auth.<domain> (HOST_TAG, or a
#          custom VIBE_APP_SUBDOMAIN) in subdomain-per-app mode
VA_MIN_VERSION="1.0.2"

_id_va_version() {
  local resp
  resp="$(_id_api GET /version '' 2>/dev/null)" || return 1
  python3 -c 'import json,sys; print(json.load(sys.stdin).get("version") or "")' <<< "$resp" 2>/dev/null | tr -d '\r'
}

# _id_version_ge <have> <want>  → exit 0 when have >= want (numeric x.y.z).
_id_version_ge() {
  python3 - "$1" "$2" <<'PYEOF'
import re, sys
def parse(v):
    m = re.match(r"^\s*v?(\d+)\.(\d+)\.(\d+)", v or "")
    return tuple(int(x) for x in m.groups()) if m else None
have, want = parse(sys.argv[1]), parse(sys.argv[2])
sys.exit(0 if have is not None and want is not None and have >= want else 1)
PYEOF
}

# _id_require_broker <min-version> <what needs it>
_id_require_broker() {
  local want="$1" what="$2" have
  have="$(_id_va_version)" || have=""
  [[ -n "$have" ]] || die "${what}: could not read the vibe-auth version (GET /version). Diagnose: sudo docker logs vibe-auth --tail 50 ; Fix: wait for vibe-auth to become healthy, then retry."
  _id_version_ge "$have" "$want" && return 0
  die "${what} needs vibe-auth ${want} or newer; this appliance runs ${have}." \
      "Fix: update Vibe Auth from the console's Updates panel (or: sudo vibe update vibe-auth), then retry. Nothing was changed."
}

# The broker version a product needs: the manifest's sso.minBroker, never
# below the appliance-wide floor.
_id_product_min_broker() {
  local want; want="$(_id_sso_field "$1" 'sso.get("minBroker") or ""' '')"
  if [[ -n "$want" ]] && _id_version_ge "$want" "$VA_MIN_VERSION"; then printf '%s' "$want"; else printf '%s' "$VA_MIN_VERSION"; fi
}

# ---------------------------------------------------------------- what to recreate
#
# Identity settings are env vars read by ONE tier: the one that serves
# /auth/*. Recreating the whole overlay for a secret rotation or a mode
# change re-ran migration one-shots, bounced queue workers mid-job and, in
# one product, wiped a static volume the web tier was serving. So:
#   1. sso.recreate in the manifest, when present, is the exact list;
#   2. otherwise every overlay service EXCEPT one-shots (restart: "no").
_id_recreate_services() {
  local slug="$1" all declared
  all="$(_overlay_services "$slug")"
  [[ -n "$all" ]] || return 0
  declared="$(_id_sso_field "$slug" '" ".join(sso.get("recreate") or [])' '')"
  if [[ -n "$declared" ]]; then
    # Only names that really are services of this overlay.
    local s out=""
    for s in $declared; do
      grep -qxF -- "$s" <<< "$(tr ' ' '\n' <<< "$all")" && out+="${out:+ }$s"
    done
    [[ -n "$out" ]] && { printf '%s' "$out"; return 0; }
    log_warn "sso.recreate for ${slug} names no service of its overlay (${declared}); recreating the default set" slug="$slug"
  fi
  local oneshots
  oneshots="$( ( cd "$APPLIANCE_DIR" && compose_files "$slug" && docker compose "${COMPOSE_FILES[@]}" config --format json ) 2>/dev/null \
    | python3 -c 'import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    sys.exit(0)
for name, svc in (d.get("services") or {}).items():
    if str(svc.get("restart") or "") == "no":
        print(name)' 2>/dev/null | tr -d '\r' || true)"
  local s out=""
  for s in $all; do
    grep -qxF -- "$s" <<< "$oneshots" && continue
    out+="${out:+ }$s"
  done
  printf '%s' "${out:-$all}"
}

# ---------------------------------------------------------------- per-product access
#
# Who may sign in to a product through single sign-on (broker >= 1.0.5).
# A product is open to every firm user until it is restricted; then only
# the people ticked in Vibe Auth → Users, and vibe-admin members, get in.
# Enforcement is authentik's: nothing is written to the product's env and
# nothing is recreated. In 'both' mode a local product password still works.
#
#   identity.sh access <slug>                          → JSON {slug,restricted,...}
#   identity.sh access <slug> restricted [everyone|none]
#   identity.sh access <slug> open
id_access() {
  local slug="$1" want="${2:-}"
  _id_require_target "$slug"
  _id_require_va
  _id_require_broker "1.0.5" "per-product access"
  _id_registered "$slug" || die "${slug} is not registered with vibe-auth, so there is nothing to restrict. Fix: sudo vibe identity register ${slug}"
  _id_access_core "$slug" "$want" "${3:-none}" "sudo vibe identity register ${slug}"
  if [[ "$want" == "restricted" ]]; then
    log_info "While ${slug} is in 'both' mode a local product password still signs in; switch it to oidc_only to make the restriction complete." slug="$slug"
  fi
}

# The broker half of `access`: read (no <want>) or set it. Callers have
# already checked that vibe-auth is up, new enough, and holds a
# registration for <slug>. <fix> is the command that creates one.
_id_access_core() {
  local slug="$1" want="${2:-}" seed="${3:-none}" fix="$4" resp body
  if [[ -z "$want" ]]; then
    resp="$(_id_api GET "/registrations/${slug}/access" '')" \
      || die "could not read access for ${slug}: vibe-auth has no registration for it. Fix: ${fix}"
    python3 -c 'import json,sys; d=json.load(sys.stdin); print(json.dumps({"slug": sys.argv[1], "restricted": bool(d.get("restricted")), "updatedAt": d.get("updatedAt"), "updatedBy": d.get("updatedBy")}))' "$slug" <<< "$resp"
    return 0
  fi
  case "$want" in open|restricted) ;; *) die "usage: identity.sh access <slug> [open|restricted] [everyone|none]" ;; esac
  case "$seed" in everyone|none) ;; *) die "seed must be 'everyone' (start with every active user ticked) or 'none' (administrators only)" ;; esac
  body="$(python3 -c 'import json,sys; print(json.dumps({"restricted": sys.argv[1] == "restricted", "seed": sys.argv[2]}))' "$want" "$seed")"
  resp="$(_id_api PUT "/registrations/${slug}/access" "$body")" || die "could not change access for ${slug}. Diagnose: sudo docker logs vibe-auth --tail 50"
  if [[ "$want" == "restricted" ]]; then
    log_ok "${slug}: single sign-on restricted to ticked users and vibe-admin members$( [[ "$seed" == "everyone" ]] && printf ' (started with every active user ticked)')"
    log_info "Tick or untick people in Vibe Auth → Users." slug="$slug"
  else
    log_ok "${slug}: single sign-on open to every firm user again (the ticked list is kept)"
  fi
  python3 -c 'import json,sys; d=json.load(sys.stdin); print(json.dumps({"slug": sys.argv[1], "restricted": bool(d.get("restricted")), "seeded": d.get("seeded", 0)}))' "$slug" <<< "$resp"
}

# ---------------------------------------------------------------- client portal gate
#
# LANDING_REQUIRE_VIBE_AUTH (Settings → Landing page) puts the console's
# public landing — /, /api/v1/public/*, /tools/*, the client portal — behind
# Vibe Auth's edge gate (D10). The gate is an authentik forward_single proxy
# provider, which the broker creates for any registration with
# edgeGate: true, so the portal registers as the pseudo-product
# "vibe-portal": no manifest, no env file, nothing to recreate and no
# break-glass (the console's /admin keeps its own login). The broker also
# mints an OAuth2 client for it that nothing uses; that is the price of
# reusing the registration API unchanged. Access (open / restricted to
# ticked people) works as for any product: the broker binds the
# "<slug>-edge" application too.
#
# Clients never use firm sign-on (Vibe Auth D5): Vibe Auth accounts are firm
# accounts, so a gated portal is a staff-only portal. The setting says so.
#
#   identity.sh portal-gate status                       → JSON
#   identity.sh portal-gate on                           → pre-flight + register (upsert; idempotent)
#   identity.sh portal-gate off                          → drop the registration (idempotent)
#   identity.sh portal-gate access [open|restricted] [everyone|none]
#
# Reverse of `on` is `off`. Caddy is rendered separately (settings-save's
# landing-gate job, or any render): the gate is in the Caddyfile only while
# the setting is on AND vibe-auth is enabled.
PG_SLUG="vibe-portal"

_id_landing_required() {
  local v; v="$(_extract_env_value "${VIBE_ENV_DIR}/appliance.env" LANDING_REQUIRE_VIBE_AUTH 2>/dev/null || true)"
  v="${v//\"/}"; v="${v//\'/}"
  [[ "${v,,}" == "true" ]]
}

_id_state_mode() {
  python3 -c "import json,sys; print((json.load(open(sys.argv[1])).get('config') or {}).get('mode') or 'lan')" "$VIBE_STATE_FILE" 2>/dev/null | tr -d '\r'
}

# The portal's browser origin — the host Caddy gates (render-caddyfile.sh
# console_handle_lines "canonical"): the main host in domain mode, the
# host's address in LAN/Tailscale mode, scheme as apps render it.
_id_portal_base_url() {
  local mode url ip
  mode="$(_id_state_mode)"
  if [[ "$mode" == "domain" ]]; then
    url="$(PYTHONDONTWRITEBYTECODE=1 python3 "${APPLIANCE_DIR}/lib/vibe_hosts.py" get main-url 2>/dev/null | tr -d '\r')"
  else
    ip="$(_host_ip_effective 2>/dev/null || true)"
    [[ -n "$ip" ]] && url="http://${ip}"
  fi
  [[ -n "${url:-}" ]] || return 1
  printf '%s' "$url"
}

# Enabled products whose own edge gate shares the portal's host. The
# outpost matches a request to a provider by host alone, so two gates on
# one host cannot both work. One slug per line.
_id_portal_host_conflicts() {
  local host="$1" slug base
  while IFS= read -r slug; do
    [[ -n "$slug" ]] || continue
    [[ "$(_id_sso_field "$slug" 'sso.get("edgeGate", False)' false)" == "true" ]] || continue
    [[ -f "$(_id_env_file "$slug")" ]] || continue
    base="$(_id_product_base_url "$slug" 2>/dev/null)" || continue
    [[ "$(_id_origin_host "$base")" == "$host" ]] && printf '%s\n' "$slug"
  done < <(_id_enabled_sso_slugs)
  return 0
}

# The broker's record for vibe-portal (JSON), or exit 1 when it has none.
_id_portal_registration() {
  _id_api GET "/registrations/${PG_SLUG}" '' 2>/dev/null
}

id_portal_gate_on() {
  _id_require_va
  _id_require_broker "$VA_MIN_VERSION" "the client portal's sign-in gate"
  _id_require_named_host_broker
  local va_mode; va_mode="$(_extract_env_value "$VA_ENV" VIBE_AUTH_APPLIANCE_MODE)"
  if [[ "$va_mode" == tailscale* && "${VIBE_IDENTITY_ALLOW_TAILSCALE:-0}" != "1" ]]; then
    die "the client portal cannot require Vibe Auth in Tailscale mode yet: browsers reach the appliance at its https tailnet name, which is not the address the sign-in gate would be registered at. Nothing was changed; the portal stays open." \
        "Fix: use LAN or domain mode, then turn the setting on again."
  fi
  local base host conflicts body
  base="$(_id_portal_base_url)" \
    || die "cannot work out the client portal's address: no domain is configured and the host's LAN address is unknown. Nothing was changed." \
           "Diagnose: sudo vibe doctor ; Fix: finish network setup (Settings → Network), then turn the setting on again."
  host="$(_id_origin_host "$base")"
  conflicts="$(_id_portal_host_conflicts "$host")"
  if [[ -n "$conflicts" ]]; then
    die "the client portal shares ${host} with $(tr '\n' ' ' <<< "$conflicts")which has its own Vibe Auth edge gate; the gate matches by hostname, so both cannot work on one host. Nothing was changed." \
        "Fix: switch to subdomain-per-app routing (Settings → Network) so each gate has its own host, then turn the setting on again."
  fi
  body="$(python3 -c 'import json,sys; print(json.dumps({"slug": sys.argv[1], "displayName": "Client portal", "baseUrl": sys.argv[2], "internalUrl": "http://console:3000", "redirectPaths": ["/auth/oidc/callback"], "logoutPaths": [], "publicPaths": [], "edgeGate": True}))' "$PG_SLUG" "$base")"
  log_step "registering the client portal's sign-in gate with vibe-auth" base_url="$base"
  _id_api POST /registrations "$body" >/dev/null \
    || die "vibe-auth refused the client portal's registration. Nothing else was changed." \
           "Diagnose: sudo docker logs vibe-auth --tail 50 ; Fix: once vibe-auth is healthy, turn the setting on again (or: sudo vibe identity portal-gate on)"
  log_ok "client portal registered with vibe-auth at ${base}; Caddy gates it once the Caddyfile is re-rendered"
}

id_portal_gate_off() {
  if ! _id_va_enabled || ! _id_va_healthy; then
    # Nothing to reach. The record is harmless without the Caddy gate, and
    # register-all drops it once vibe-auth is back and the switch is off.
    log_info "vibe-auth is not running; the client portal's registration (if any) is dropped when it is back"
    return 0
  fi
  if ! _id_portal_registration >/dev/null; then
    log_ok "client portal: no Vibe Auth registration to drop"
    return 0
  fi
  _id_api DELETE "/registrations/${PG_SLUG}" '' >/dev/null \
    || die "could not drop the client portal's vibe-auth registration. Diagnose: sudo docker logs vibe-auth --tail 50 ; Fix: sudo vibe identity portal-gate off"
  log_ok "client portal: Vibe Auth registration dropped"
}

# Bring the broker in line with the switch: registered while required,
# dropped while not. Used after vibe-auth (re)appears and after a rebase.
_id_portal_converge() {
  if _id_landing_required; then
    ( id_portal_gate_on ) || { log_warn "the client portal requires Vibe Auth but could not be registered; it stays closed (503) until this is fixed. Fix: sudo vibe identity portal-gate on, or turn the setting off in Settings → Landing page"; return 1; }
  else
    ( id_portal_gate_off ) >/dev/null 2>&1 || true
  fi
}

id_portal_gate_status() {
  local required=false va_enabled=false va_healthy=false reg="" restricted="" expected=""
  _id_landing_required && required=true
  _id_va_enabled && va_enabled=true
  [[ "$va_enabled" == true ]] && _id_va_healthy && va_healthy=true
  expected="$(_id_portal_base_url 2>/dev/null || true)"
  if [[ "$va_healthy" == true ]]; then
    reg="$(_id_portal_registration || true)"
    if [[ -n "$reg" ]]; then
      restricted="$(_id_api GET "/registrations/${PG_SLUG}/access" '' 2>/dev/null \
        | python3 -c 'import json,sys; print("true" if json.load(sys.stdin).get("restricted") else "false")' 2>/dev/null || true)"
    fi
  fi
  python3 - "$required" "$va_enabled" "$va_healthy" "$expected" "$reg" "$restricted" "$(_id_state_mode)" <<'PYEOF'
import json, sys
required, va_enabled, va_healthy, expected, reg, restricted, mode = sys.argv[1:8]
t = lambda s: s == "true"
r = None
if reg:
    try:
        r = (json.loads(reg) or {}).get("registration") or None
    except Exception:
        r = None
registered = bool(r)
edge = bool(r and r.get("edgeGate"))
base = (r or {}).get("baseUrl")
problems = []
if t(required):
    if not t(va_enabled):
        problems.append("Vibe Auth is not enabled, so nobody can sign in: the client portal is closed. Enable Vibe Auth, or turn 'Require Vibe Auth for the client portal' off.")
    elif not t(va_healthy):
        problems.append("Vibe Auth is not healthy, so nobody can sign in: the client portal is closed until it recovers.")
    elif not registered or not edge:
        problems.append("the client portal is not registered with Vibe Auth: the portal is closed. Fix: sudo vibe identity portal-gate on")
    elif expected and base != expected:
        problems.append(f"the client portal is registered at {base} but is served at {expected}: sign-in fails. Fix: sudo vibe identity portal-gate on")
    if mode == "tailscale":
        problems.append("Tailscale mode is not supported for the client portal's sign-in gate.")
state = "off"
if t(required):
    state = "on" if not problems else "unavailable"
print(json.dumps({
    "slug": "vibe-portal", "required": t(required), "state": state,
    "vibeAuthEnabled": t(va_enabled), "vibeAuthHealthy": t(va_healthy),
    "registered": registered, "edgeGate": edge, "baseUrl": base, "expectedBaseUrl": expected or None,
    "restricted": None if restricted == "" else t(restricted),
    "problems": problems,
}))
PYEOF
}

id_portal_gate_access() {
  _id_require_va
  _id_require_broker "1.0.5" "limiting who may open the client portal"
  _id_portal_registration >/dev/null \
    || die "the client portal is not registered with vibe-auth, so there is nothing to restrict." \
           "Fix: turn on 'Require Vibe Auth for the client portal' in Settings → Landing page (or: sudo vibe identity portal-gate on)"
  _id_access_core "$PG_SLUG" "${1:-}" "${2:-none}" "sudo vibe identity portal-gate on"
}

# ---------------------------------------------------------------- address drift
#
# In LAN mode every URL the appliance renders carries the host's IPv4
# address: each app's ALLOWED_ORIGIN, vibe-auth's own origin, and — built
# from those — every redirect URI registered with the identity provider. A
# DHCP move updates state.json (console/server.js refreshHostIp) and
# nothing else. Local sign-in keeps working at the new address; EVERY
# single sign-on product fails at once with a redirect mismatch, and
# products in oidc_only are down to break-glass. `rebase` alone cannot fix
# it: it rebuilds URLs from env files that still hold the old address.
#
#   identity.sh address-drift    → JSON {drift, rendered, current, affected[]}
#   identity.sh reapply-address  → re-render + re-register vibe-auth and every
#                                  registered product at the current address

_id_origin_host() { local o="${1#*://}"; o="${o%%/*}"; o="${o%%:*}"; printf '%s' "$o"; }

id_address_drift() {
  local current rendered slug rows=""
  current="$(_host_ip_effective 2>/dev/null || true)"
  rendered="$(_id_origin_host "$(_extract_env_value "$VA_ENV" VIBE_AUTH_APPLIANCE_ORIGIN)")"
  for slug in $(_id_enabled_sso_slugs); do
    _id_registered "$slug" || continue
    _id_is_sentinel "$slug" && continue   # its own ingress, not this host's IP
    rows+="${slug}"$'\t'"$(_id_origin_host "$(_extract_env_value "$(_id_env_file "$slug")" ALLOWED_ORIGIN)")"$'\n'
  done
  python3 - "$current" "$rendered" "$rows" <<'PYEOF'
import json, re, sys
current, rendered, rows = sys.argv[1:4]
ipv4 = lambda h: bool(re.match(r"^\d{1,3}(\.\d{1,3}){3}$", h or ""))
affected = []
for line in rows.splitlines():
    if "\t" not in line: continue
    slug, host = line.split("\t", 1)
    if ipv4(host) and ipv4(current) and host != current:
        affected.append({"slug": slug, "rendered": host})
# Only an IPv4 literal can drift this way: a domain or a tailnet name does
# not change when the address does.
va = ipv4(rendered) and ipv4(current) and rendered != current
print(json.dumps({"drift": bool(va or affected), "current": current or None,
                  "rendered": rendered or None, "vibeAuth": va, "affected": affected}))
PYEOF
}

id_reapply_address() {
  local js drift slug
  js="$(id_address_drift)"
  drift="$(python3 -c 'import json,sys; print("1" if json.loads(sys.argv[1]).get("drift") else "0")' "$js")"
  if [[ "$drift" != "1" ]]; then
    log_ok "address unchanged: vibe-auth and every registered product already use $(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("current") or "the current address")' "$js")"
    return 0
  fi
  log_warn "this appliance's address changed: $(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(str(d.get("rendered")) + " -> " + str(d.get("current")))' "$js"). Re-rendering and re-registering; each app restarts once."
  # The identity provider first: products register against ITS new origin.
  # (Its enable hook re-registers every product; each product's own enable
  # below then registers again with the product's new address.)
  ( bash "${APPLIANCE_DIR}/lib/enable-app.sh" "$VA_SLUG" ) 2>&1 | tee -a "${VIBE_LOG_FILE:-/dev/null}" >&2 \
    || die "could not re-render ${VA_SLUG} at the new address. Diagnose: tail -50 ${VIBE_LOG_FILE} ; Fix: sudo vibe enable ${VA_SLUG}, then: sudo vibe identity reapply-address"
  local rc=0
  for slug in $(python3 -c 'import json,sys; [print(a["slug"]) for a in json.loads(sys.argv[1]).get("affected") or []]' "$js" | tr -d '\r'); do
    ( bash "${APPLIANCE_DIR}/lib/enable-app.sh" "$slug" ) 2>&1 | tee -a "${VIBE_LOG_FILE:-/dev/null}" >&2 \
      || { log_warn "could not re-render ${slug}; it still points at the old address. Fix: sudo vibe enable ${slug}" slug="$slug"; rc=1; }
  done
  # vibe-auth's enable hook already re-registered the portal (register-all);
  # once more after every product, in case that ran before the address settled.
  _id_portal_converge || rc=1
  [[ $rc -eq 0 ]] && log_ok "address re-applied; single sign-on now uses $(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("current"))' "$js")"
  return $rc
}

# ---------------------------------------------------------------- actions

# status <slug> [verify]: with "verify" (the default for `vibe identity
# status <slug>`; the console passes --no-verify and loads the same answer
# lazily from breakglass-status) a registered, enabled app also gets
# breakglassCheck: the product's own answer, password verified over stdin.
id_status() {
  local verify="${2:-}" slug="$1" env capable=false registered=false mode="local" issuer="" bg=false va_enabled=false va_healthy=false
  local enabled=false declared=false detected=false
  env="$(_id_env_file "$slug")"
  _id_app_enabled "$slug" && enabled=true
  _id_sso_declared "$slug" && declared=true
  # Probe only what the manifest does not already settle, and only running apps.
  [[ "$declared" == false && "$enabled" == true ]] && _id_sso_detected "$slug" && detected=true
  if [[ -f "$env" ]]; then
    [[ -n "$(_extract_env_value "$env" VIBE_OIDC_CLIENT_ID)" ]] && registered=true
    issuer="$(_extract_env_value "$env" VIBE_OIDC_ISSUER)"
    local m; m="$(_extract_env_value "$env" VIBE_AUTH_MODE)"; [[ -n "$m" ]] && mode="$m"
  fi
  # "breakglass" = a password is STORED here. Whether the account is usable is
  # a separate, slower question (docker exec): `breakglass-status <slug>`.
  [[ -f "$VA_ENV" && -n "$(_extract_env_value "$VA_ENV" "$(_id_breakglass_key "$slug")")" ]] && bg=true
  # Registered counts: an app registered via runtime detection stays
  # capable (and listed) while its api is down.
  [[ "$declared" == true || "$detected" == true || "$registered" == true ]] && capable=true
  _id_va_enabled && va_enabled=true
  [[ "$va_enabled" == true ]] && _id_va_healthy && va_healthy=true
  local provided=true check=""
  _id_breakglass_provided "$slug" || provided=false
  if [[ "$verify" == verify && "$registered" == true && "$enabled" == true ]]; then
    check="$(id_breakglass_status "$slug" 2>/dev/null)" || check=""
  fi
  python3 -c 'import json,sys
a=sys.argv[1:]
try:
    _al = json.loads(a[15] or "{}").get(a[0])
except Exception:
    _al = None
r={"slug":a[0],"ssoCapable":a[1]=="true","registered":a[2]=="true","mode":a[3],"breakglass":a[4]=="true","issuer":a[5] or None,"vibeAuthEnabled":a[6]=="true","vibeAuthHealthy":a[7]=="true","enabled":a[8]=="true","declared":a[9]=="true","detected":a[10]=="true","breakglassIdentifier":a[11],"breakglassProvided":a[12]=="true","breakglassAlert":_al}
if a[13] == "verify":
    try:
        c = json.loads([l for l in a[14].splitlines() if l.strip().startswith("{")][-1])
    except Exception:
        c = None
    if c is None and r["registered"] and r["enabled"]:
        c = {"ok": False, "state": "unknown", "problems": ["break-glass status unavailable"]}
    r["breakglassCheck"] = c
print(json.dumps(r))' \
    "$slug" "$capable" "$registered" "$mode" "$bg" "$issuer" "$va_enabled" "$va_healthy" "$enabled" "$declared" "$detected" "$(_id_breakglass_identifier "$slug")" "$provided" "$verify" "$check" "$(id_breakglass_alerts 2>/dev/null)"
}

# A Sentinel unit's status, recorded for the console (which cannot see
# /etc/vibe-sentinel) as host_services["sso:<slug>"]. No secret is in it.
id_report_host() {
  local slug="$1" st
  _id_is_sentinel "$slug" || die "report-host is for Sentinel units only"
  st="$(id_status "$slug")"
  state_set_host_service "sso:${slug}" reported "$st"
  printf '%s\n' "$st"
}

# A Sentinel removed with its data and set up again has no break-glass account
# until it is registered again, but its old password was still stored, shown
# in the console and printed in CREDENTIALS.txt. Dropped only when the product
# itself answers that the account does not exist.
_id_forget_lost_breakglass() {
  local slug="$1" key; key="$(_id_breakglass_key "$slug")"
  [[ -f "$VA_ENV" && -n "$(_extract_env_value "$VA_ENV" "$key")" ]] || return 0
  id_breakglass_status "$slug" 2>/dev/null </dev/null \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if d.get("probed") is True and d.get("exists") is False else 1)' 2>/dev/null \
    || return 0
  secrets_set_kv_per_app "$VA_SLUG" "$key" "" \
    && log_warn "dropped the stored break-glass password of ${slug}: that account no longer exists there. Next: register it again (admin page, Single sign-on)" slug="$slug"
}

# report-host for every Sentinel unit that declares single sign-on (bootstrap,
# doctor, and after a console install of Sentinel).
id_report_sentinel() {
  local s
  for s in $(_id_sentinel_sso_slugs); do
    _id_forget_lost_breakglass "$s" || true
    id_report_host "$s" >/dev/null || log_warn "could not record ${s}'s single sign-on status"
  done
}

# Every Sentinel unit whose manifest declares single sign-on.
_id_sentinel_sso_slugs() {
  local f s
  for f in "${APPLIANCE_DIR}/console/manifests"/*.json; do
    [[ -f "$f" ]] || continue
    s="$(python3 -c 'import json,sys
m = json.load(open(sys.argv[1]))
print(m.get("slug", "") if m.get("runtime") == "sentinel" and (m.get("sso") or {}).get("capable") else "")' "$f" 2>/dev/null || true)"
    s="${s%$'\r'}"
    [[ -n "$s" ]] && printf '%s\n' "$s"
  done
  return 0
}

# Q-A9. In the console container, register-all and rebase skip Sentinel
# (its settings are on the host). Queue a sentinel-identity `register` host
# action for each Sentinel unit instead, so it follows a new Vibe Auth
# address too. "registered" limits it to units the host reports registered
# (a rebase moves existing registrations; register-all registers all).
# Installed means the host's fact says so. The output, which holds a
# break-glass password only when the account is new (it is also stored:
# sudo vibe credentials), is deleted by the runner after an hour.
_id_queue_sentinel_register() {
  declare -F state_in_container >/dev/null && state_in_container || return 0
  local only="${1:-}" s id
  for s in $(_id_sentinel_sso_slugs); do
    id="$(python3 - "${VIBE_STATE_FILE:-${VIBE_DIR}/state.json}" "${VIBE_DIR}/host-actions" "$s" "$only" <<'PYEOF' 2>/dev/null
import json, os, secrets, sys, time
state_p, ha, slug, only = sys.argv[1:5]
try:
    hs = json.load(open(state_p)).get("host_services") or {}
except Exception:
    sys.exit(0)
if (hs.get("sentinel") or {}).get("status") != "installed":
    sys.exit(0)
if only == "registered":
    try:
        if json.loads((hs.get("sso:" + slug) or {}).get("detail") or "{}").get("registered") is not True:
            sys.exit(0)
    except ValueError:
        sys.exit(0)
rid = "%d-%s" % (int(time.time() * 1000), secrets.token_hex(4))
os.makedirs(os.path.join(ha, "queue"), exist_ok=True)
stage = os.path.join(ha, ".stage-" + rid)
fd = os.open(stage, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
with os.fdopen(fd, "w") as f:
    json.dump({"id": rid, "action": "sentinel-identity", "slug": slug, "args": {"verb": "register"},
               "requested_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}, f, indent=2)
os.replace(stage, os.path.join(ha, "queue", rid + ".json"))
print(rid)
PYEOF
)" || id=""
    id="${id%$'\r'}"
    [[ -n "$id" ]] || continue
    log_info "${s}: its settings are on the host; registering it there (host action ${id}). Its row in the Single sign-on panel updates when that finishes." slug="$s"
  done
  return 0
}

id_register() {
  local slug="$1"
  _id_require_va
  [[ -f "$(_id_env_file "$slug")" ]] || die "${slug} is not enabled (no env file at $(_id_env_file "$slug")). Enable it first."
  if ! _id_sso_declared "$slug"; then
    # An app registered earlier (client id in its env) is re-registered
    # without a fresh probe: "Fix registration" and register-all must work
    # for it even while its api is still starting.
    if ! _id_registered "$slug"; then
      _id_sso_detected "$slug" || die "${slug} is not SSO-capable: its manifest declares no sso block and its api does not answer /auth/status." \
        "Diagnose: sudo docker exec vibe-console curl -s -o /dev/null -w '%{http_code}\n' http://$(_id_auth_upstream "$slug")/auth/status ; sudo docker logs $(_id_breakglass_container "$slug") --tail 50. Fix: update the app (and then the appliance) to a release with Vibe Auth support, then retry Register."
    fi
    log_warn "${slug} supports SSO (it answers /auth/status, or was registered before) but its vendored manifest predates SSO: registering with the package defaults (redirect /auth/oidc/callback, back-channel /auth/oidc/backchannel, no public paths). Update the appliance for the app's full sso block and break-glass command." slug="$slug"
  fi
  # A manifest that DECLARES sso says what the release should contain, not what
  # the running image does contain (every manifest pins `latest`; the box may
  # not have pulled yet). Registering an image without Vibe Auth support
  # "succeeds", writes env the app ignores and shows a Registered badge on an
  # app with no single sign-on. First registration therefore asks the app.
  if _id_sso_declared "$slug" && ! _id_registered "$slug"; then
    local _try _seen=false
    for _try in 1 2 3 4 5; do
      _id_sso_detected "$slug" && { _seen=true; break; }
      sleep "${VIBE_IDENTITY_PROBE_SLEEP:-3}"
    done
    # No answer at all is an app that is not up, not an image without support:
    # updating it, which the message below advises, would not help.
    if [[ "$_seen" != true ]] && ! _id_answers_http "$(_id_auth_upstream "$slug")"; then
      die "${slug} is not running, or not answering yet, so it cannot be registered for single sign-on. Nothing was changed." \
        "Diagnose: sudo docker ps -a --filter name=${slug} ; sudo docker logs $(_id_breakglass_container "$slug") --tail 50 (and the log of any ${slug} container shown as Exited) ; Fix: enable ${slug} again (sudo vibe enable ${slug}), which registers it once it is up."
    fi
    [[ "$_seen" == true ]] || die "${slug} declares single sign-on in its manifest but its running image does not answer /auth/status, so it has no Vibe Auth support yet. Nothing was changed." \
      "Diagnose: sudo docker exec vibe-console curl -s -o /dev/null -w '%{http_code}\n' http://$(_id_auth_upstream "$slug")/auth/status ; Fix: update ${slug} from the console's Updates panel (or: sudo vibe update ${slug}), then Register it again."
  fi
  _id_require_broker "$(_id_product_min_broker "$slug")" "registering ${slug}"
  _id_require_named_host_broker
  # Tailscale mode: the browser is on https://<host>.<tailnet>.ts.net (tailscale
  # serve), but every origin the appliance renders there is http://<default-route
  # ip>, and Caddy binds 127.0.0.1. A registration would record redirect URIs on
  # a host the browser never uses, so every sign-in would fail on redirect
  # mismatch. Refuse rather than configure something that cannot work.
  local _va_mode; _va_mode="$(_extract_env_value "$VA_ENV" VIBE_AUTH_APPLIANCE_MODE)"
  if [[ "$_va_mode" == tailscale* && "${VIBE_IDENTITY_ALLOW_TAILSCALE:-0}" != "1" ]]; then
    die "single sign-on is not supported in Tailscale mode yet: app addresses are rendered as http://<ip> while browsers reach the appliance at its https tailnet name, so sign-in would fail on a redirect mismatch. Nothing was changed; ${slug} keeps local sign-in."         "Fix: use LAN or domain mode for single sign-on. To try it anyway: VIBE_IDENTITY_ALLOW_TAILSCALE=1 sudo -E vibe identity register ${slug}"
  fi
  local base_url body resp
  # `die` inside the command substitution kills only the subshell, so a product
  # env file without ALLOWED_ORIGIN used to leave base_url empty and the broker
  # answered "HTTP 400 invalid url" — two misleading errors for one missing key.
  base_url="$(_id_product_base_url "$slug" 2>/dev/null)" || true
  if [[ -z "$base_url" ]]; then
    # Not `die`: register-all calls this in a loop, and one product missing a
    # key is not an aborted bootstrap. The dispatch below still exits non-zero.
    if _id_is_sentinel "$slug"; then
      log_error "cannot derive ${slug}'s base URL: VIBE_OIDC_PUBLIC_URL missing in $(_id_env_file "$slug"). Fix: re-run the Sentinel installer (sudo bash ${SENTINEL_INSTALLER_DIR}/install.sh), then retry." slug="$slug"
    else
      log_error "cannot derive ${slug}'s base URL: ALLOWED_ORIGIN missing in $(_id_env_file "$slug"). Fix: sudo vibe enable ${slug} (re-renders the env from its template), then retry." slug="$slug"
    fi
    return 1
  fi
  body="$(_id_registration_body "$slug" "$base_url")"
  if _id_is_sentinel "$slug"; then
    # Sign-in works; back-channel logout does not yet: the broker posts it
    # to sso.internalUrl container-to-container, and Sentinel's API is on
    # its own Docker network (docs/QUESTIONS.md Q-A7).
    log_warn "${slug}: the broker cannot reach Sentinel's API on its Docker network, so signing out of Vibe Auth does not sign people out of Sentinel at once; Sentinel's own session lifetime still applies." slug="$slug"
  fi
  log_step "registering ${slug} with vibe-auth" base_url="$base_url"
  resp="$(_id_api POST /registrations "$body")" || die "registration failed for ${slug}"
  _id_write_env_block "$slug" "$resp"
  # D11: VIBE_AUTH_MODE is NOT written here.
  _id_recreate "$slug"
  # Registration stands even when break-glass does not: single sign-on works
  # without it. But say so plainly — a swallowed failure used to end in the
  # same green line as a success.
  local _bg_js="" _bg_ok="0" _bg_probs=""
  local _mode; _mode="$(_extract_env_value "$(_id_env_file "$slug")" VIBE_AUTH_MODE)"; _mode="${_mode:-local}"
  if ! _id_breakglass_provided "$slug"; then
    log_ok "${slug} registered with vibe-auth (mode unchanged: ${_mode}); break-glass: not provided by this product (by design), so oidc_only is not offered"
    return 0
  fi
  if _id_breakglass "$slug" ensure; then
    _bg_js="$(id_breakglass_status "$slug" 2>/dev/null)" || _bg_js=""
    _bg_ok="$(python3 -c 'import json,sys; print("1" if json.loads(sys.argv[1] or "{}").get("ok") else "0")' "$_bg_js" 2>/dev/null || echo 0)"
    _bg_probs="$(python3 -c 'import json,sys; print("; ".join(json.loads(sys.argv[1] or "{}").get("problems") or []))' "$_bg_js" 2>/dev/null || true)"
  else
    _bg_probs="the break-glass command could not run in the product container"
  fi
  if [[ "$_bg_ok" == "1" ]] && [[ "$_bg_js" == *'"state": "unverified"'* ]]; then
    log_ok "${slug} registered with vibe-auth (mode unchanged: ${_mode}); break-glass ready, but the product could not verify the stored password: test it at /login/local after any database restore"
  elif [[ "$_bg_ok" == "1" ]]; then
    log_ok "${slug} registered with vibe-auth (mode unchanged: ${_mode}); break-glass verified"
  else
    log_warn "${slug} registered with vibe-auth (mode unchanged: ${_mode}), but its BREAK-GLASS ACCOUNT IS NOT READY: ${_bg_probs:-unknown}. Single sign-on works; oidc_only stays refused until this is fixed." slug="$slug"
    log_warn "Diagnose: sudo vibe identity breakglass-status ${slug}" slug="$slug"
  fi
}

id_rotate() {
  local slug="$1" resp
  _id_require_target "$slug"
  _id_require_va
  resp="$(_id_api POST "/registrations/${slug}/rotate" '{}')" || die "rotate failed for ${slug}"
  _id_write_env_block "$slug" "$resp"
  _id_recreate "$slug"
  log_ok "${slug}: client secret rotated"
}

id_unregister() {
  local slug="$1"
  if _id_va_enabled && _id_va_healthy; then
    _id_api DELETE "/registrations/${slug}" '' >/dev/null 2>&1 || log_warn "could not drop the broker registration for ${slug} (broker unreachable); it will be cleaned up by the next register/verify" slug="$slug"
  fi
}

id_disable() {
  local slug="$1"
  _id_require_target "$slug"
  id_unregister "$slug"
  _id_clear_env_block "$slug"
  [[ -f "$(_id_env_file "$slug")" ]] && _id_env_set "$slug" VIBE_AUTH_MODE local
  _id_recreate "$slug"
  log_ok "${slug}: single sign-on disabled; local sign-in only"
}

id_mode() {
  local slug="$1" mode="$2" env; env="$(_id_env_file "$1")"
  case "$mode" in local|both|oidc_only) ;; *) die "mode must be local, both or oidc_only" ;; esac
  [[ -f "$env" ]] || die "${slug} is not enabled"
  _id_require_target "$slug"
  if [[ "$mode" != "local" ]]; then
    [[ -n "$(_extract_env_value "$env" VIBE_OIDC_CLIENT_ID)" ]] || die "${slug} is not registered with vibe-auth. Fix: sudo vibe identity register ${slug}"
    # The client id in the env file is not proof: disabling a product drops
    # its broker registration and keeps the env block. Turning SSO on
    # against a client the broker no longer has breaks every SSO sign-in
    # (and with oidc_only, every sign-in but break-glass). Ask the broker.
    _id_require_va
    _id_api GET "/registrations/${slug}" '' >/dev/null 2>&1 \
      || die "${mode} refused for ${slug}: vibe-auth did not confirm a registration for it. Common causes: the app was disabled and re-enabled (the broker registration was dropped, the env block kept), or the broker's database was reset." \
             "Diagnose: sudo vibe identity status ${slug} ; sudo docker logs vibe-auth --tail 50. Fix: sudo vibe identity register ${slug} (or the panel's Fix registration), then set the mode again."
  fi
  if [[ "$mode" == "oidc_only" ]]; then
    # A stored password string proves nothing: the account may be gone,
  # disabled, demoted, missing a required second factor, or hold another
  # password after a database restore. Ask the product.
    _id_require_breakglass_ok "$slug" "oidc_only"
    log_warn "switching ${slug} to oidc_only: local passwords stop working for everyone except vibe-breakglass" slug="$slug"
  fi
  _id_env_set "$slug" VIBE_AUTH_MODE "$mode"
  _id_recreate "$slug"
  # Out of oidc_only, or into it only past the guard: an old re-check alert is moot.
  _id_bg_alert_write "$slug" clear
  log_ok "${slug}: VIBE_AUTH_MODE=${mode}"
}

id_setup_token() {
  local resp origin base
  _id_va_enabled || { echo '{"token":null,"done":false,"url":null,"error":"vibe-auth not enabled"}'; return 0; }
  _id_va_healthy || { echo '{"token":null,"done":false,"url":null,"error":"vibe-auth not healthy yet"}'; return 0; }
  resp="$(_id_api GET /setup/token '')" || { echo '{"token":null,"done":false,"url":null,"error":"broker unreachable"}'; return 0; }
  base="$(_id_va_public_base)" || { echo '{"token":null,"done":false,"url":null,"error":"VIBE_AUTH_APPLIANCE_ORIGIN missing in vibe-auth.env; re-run: sudo vibe enable vibe-auth"}'; return 0; }
  python3 -c 'import json,sys; d=json.load(sys.stdin); t=d.get("token"); s=d.get("state") or {}; o=sys.argv[1]; print(json.dumps({"token":t,"done":bool(s.get("done")),"url":(o+"/setup?token="+t) if t else (o+"/admin")}))' "$base" <<< "$resp"
}

# Host the broker should derive issuers from. Brokers before 1.0.9 strip a
# literal "auth." in subdomain-per-app mode and re-add it themselves, so
# for the built-in label the origin https://auth.<domain> is sent as the
# bare <domain>. Any other label (the appliance HOST_TAG gives
# auth-<tag>, or the operator renamed it) is sent as rendered — broker
# 1.0.9+ serves on the origin host verbatim; _id_require_named_host_broker
# refuses older ones.
_id_va_rebase_host() {
  local origin mode host
  origin="$(_id_va_origin)"
  mode="$(_extract_env_value "$VA_ENV" VIBE_AUTH_APPLIANCE_MODE)"
  host="${origin#*://}"; host="${host%%/*}"
  [[ "$mode" == *subdomain-per-app ]] && host="${host#auth.}"
  printf '%s' "$host"
}

# In subdomain-per-app mode vibe-auth has its own hostname. A broker older
# than 1.0.9 assumes that hostname's label is exactly "auth" and would
# publish auth.<host> as the sign-in address — a name nothing serves. Stop
# before registering anything against it.
_id_require_named_host_broker() {
  local origin mode host
  mode="$(_extract_env_value "$VA_ENV" VIBE_AUTH_APPLIANCE_MODE)"
  [[ "$mode" == *subdomain-per-app ]] || return 0
  origin="$(_id_va_origin)"
  host="${origin#*://}"; host="${host%%/*}"
  [[ "$host" == auth.* ]] && return 0
  _id_require_broker "1.0.9" "serving the sign-in service at ${host} (a hostname tag or custom subdomain)"
}

id_rebase() {
  _id_require_va
  _id_require_named_host_broker
  local products="{}" slug
  for slug in $(_id_enabled_sso_slugs); do
    [[ -n "$(_extract_env_value "$(_id_env_file "$slug")" VIBE_OIDC_CLIENT_ID)" ]] || continue
    products="$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); d[sys.argv[2]]=sys.argv[3]; print(json.dumps(d))' "$products" "$slug" "$(_id_product_base_url "$slug")")"
  done
  local host body resp
  host="$(_id_va_rebase_host)"
  local scheme; scheme="$(_id_va_scheme)"
  body="$(python3 -c 'import json,sys; print(json.dumps({"host": sys.argv[1], "scheme": sys.argv[2], "products": json.loads(sys.argv[3])}))' "$host" "$scheme" "$products")"
  resp="$(_id_api POST /rebase "$body")" || die "rebase failed"
  # Apply each product's new env block and recreate it.
  while IFS= read -r slug; do
    [[ -n "$slug" ]] || continue
    local one; one="$(python3 -c 'import json,sys; d=json.load(sys.stdin); p=[x for x in d["products"] if x["slug"]==sys.argv[1]][0]; print(json.dumps({"env": p["env"]}))' "$slug" <<< "$resp")"
    _id_write_env_block "$slug" "$one"
    # Subshell: a failure inside calls die (exit), which must end this
    # product's step, not the loop.
    ( _id_recreate "$slug" ) || log_warn "recreate failed for ${slug} after rebase. Fix: sudo vibe identity register ${slug}" slug="$slug"
  done < <(python3 -c 'import json,sys; d=json.load(sys.stdin); [print(p["slug"]) for p in d["products"] if p["slug"] in json.loads(sys.argv[1])]' "$products" <<< "$resp")
  log_ok "vibe-auth rebased for $(python3 -c 'import json,sys;print(len(json.loads(sys.argv[1])))' "$products") product(s)"
  _id_queue_sentinel_register registered
  # The portal has no env file to rebase from; re-register it at the
  # address it is served at now.
  _id_portal_converge || true
}

# Bring every registered product's sign-in button label up to the firm name.
#
# The label is VIBE_OIDC_IDP_NAME in the broker's registration block ("Sign
# in with <name>"). `vibe enable vibe-auth` registers every enabled product
# (register-all) before anyone has run the Vibe Auth setup wizard, so they
# all got the broker's default, "Vibe Auth"; the firm name the wizard sets
# reached a product only at its next `vibe identity register`.
#
# Per registered product (client id in its env): GET /registrations/<slug>
# (no ?reveal, so no secret travels and nothing rotates), and if the broker's
# VIBE_OIDC_IDP_NAME differs from the env file, write just that key and
# recreate the product. Skipped: a failed GET, an empty name, a broker client
# id that is not the one in the env file (that product needs a register, not
# this), and an operator-owned VIBE_OIDC_IDP_NAME. Idempotent and cheap when
# nothing changed: no write, no recreate.
#
# The broker answers /health 200 only after its bootstrap has loaded the
# firm name from its database (Vibe-Auth packages/broker/src/server.ts), so
# a restarting broker can never hand back the default and flap every
# product to "Vibe Auth"; not ready = nothing done ("ready": false).
#
# Run by the console once Vibe Auth reports setup done (console/identity.js),
# or by hand: sudo vibe identity sync-idp-name. Prints one JSON line,
# {"ready":bool,"updated":[...],"unchanged":[...],"skipped":[...],"failed":[...]};
# exits 1 when a product failed (the rest are still done).
id_sync_idp_name() {
  local updated=() unchanged=() skipped=() failed=()
  local slug env have resp want rid owned
  if ! _id_va_enabled || ! _id_va_healthy; then
    printf '{"ready": false, "updated": [], "unchanged": [], "skipped": [], "failed": []}\n'
    return 0
  fi
  for slug in $(_id_enabled_sso_slugs); do
    # Sentinel's compose does not pass VIBE_OIDC_IDP_NAME to its API, so a
    # new label would only restart it.
    _id_is_sentinel "$slug" && continue
    env="$(_id_env_file "$slug")"
    have="$(_extract_env_value "$env" VIBE_OIDC_CLIENT_ID)"
    [[ -n "$have" ]] || continue
    if ! resp="$(_id_api GET "/registrations/${slug}" '' 2>/dev/null)"; then
      log_warn "${slug}: could not read its registration from vibe-auth; sign-in label not checked. Fix: sudo vibe identity register ${slug}" slug="$slug"
      failed+=("$slug"); continue
    fi
    # \x1f, not a tab: a tab is IFS whitespace, so an empty client id would
    # collapse and shift the name into it.
    IFS=$'\x1f' read -r rid want < <(python3 -c 'import json,sys
d = json.loads(sys.stdin.read() or "{}")
name = " ".join(str((d.get("env") or {}).get("VIBE_OIDC_IDP_NAME") or "").split())
print((d.get("registration") or {}).get("clientId") or "", name, sep="\x1f")' <<< "$resp" 2>/dev/null || printf '\x1f\n')
    owned="$(_id_operator_keys "$slug")"
    if [[ -z "$want" || "$rid" != "$have" ]] || grep -qxF -- VIBE_OIDC_IDP_NAME <<< "$owned"; then
      skipped+=("$slug"); continue
    fi
    if [[ "$(_extract_env_value "$env" VIBE_OIDC_IDP_NAME)" == "$want" ]]; then
      unchanged+=("$slug"); continue
    fi
    _id_env_set "$slug" VIBE_OIDC_IDP_NAME "$want"
    log_step "${slug}: sign-in label is now \"${want}\"; recreating" slug="$slug"
    # Subshell: _id_recreate reports failure through die (exit 1).
    if ( _id_recreate "$slug" ); then
      updated+=("$slug")
    else
      log_warn "${slug}: new sign-in label written but the recreate failed. Fix: sudo vibe identity register ${slug}" slug="$slug"
      failed+=("$slug")
    fi
  done
  printf '{"ready": true, "updated": %s, "unchanged": %s, "skipped": %s, "failed": %s}\n' \
    "$(_id_json_list ${updated[@]+"${updated[@]}"})" "$(_id_json_list ${unchanged[@]+"${unchanged[@]}"})" \
    "$(_id_json_list ${skipped[@]+"${skipped[@]}"})" "$(_id_json_list ${failed[@]+"${failed[@]}"})"
  (( ${#failed[@]} == 0 ))
}

_id_json_list() { python3 -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "$@"; }

id_register_all() {
  _id_require_va
  local slug rc=0
  for slug in $(_id_enabled_sso_slugs); do
    # Subshell: id_register reports failure through die (exit 1), which
    # would otherwise end the whole loop and leave every later product
    # unregistered.
    ( id_register "$slug" ) || { log_warn "registration failed for ${slug}; continuing" slug="$slug"; rc=1; }
  done
  _id_queue_sentinel_register
  # The client portal's gate follows LANDING_REQUIRE_VIBE_AUTH: this runs
  # when vibe-auth is (re-)enabled, and the setting may have been turned on
  # long before.
  _id_portal_converge || rc=1
  return $rc
}

id_disable_all() {
  local slug
  for slug in $(_id_enabled_sso_slugs); do
    [[ -n "$(_extract_env_value "$(_id_env_file "$slug")" VIBE_OIDC_CLIENT_ID)" ]] || continue
    ( id_disable "$slug" ) || log_warn "could not disable SSO for ${slug}. Fix: sudo vibe identity disable ${slug}" slug="$slug"
  done
  ( id_portal_gate_off ) || true
  if _id_landing_required; then
    # The setting stays on: the portal closes rather than opening silently.
    log_warn "LANDING_REQUIRE_VIBE_AUTH is on but Vibe Auth is being disabled: the client portal is closed (503) until Vibe Auth is back. Fix: turn 'Require Vibe Auth for the client portal' off in Settings → Landing page, or re-enable vibe-auth."
  fi
}

# ---------------------------------------------------------------- dispatch
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  action="${1:-}"; slug="${2:-}"
  if [[ -n "$slug" && ! "$slug" =~ ^[a-z][a-z0-9-]+$ ]]; then die "invalid slug: $slug"; fi
  case "$action" in
    status|register|rotate|disable|mode|rotate-breakglass|breakglass-status|recheck-breakglass|report-host)
      [[ -z "$slug" ]] || _id_sentinel_host_only "$slug" ;;
  esac
  case "$action" in
    status)            [[ -n "$slug" ]] || die "slug required"; if [[ "${3:-}" == "--no-verify" ]]; then id_status "$slug"; else id_status "$slug" verify; fi ;;
    register)          [[ -n "$slug" ]] || die "slug required"; id_register "$slug" ;;
    rotate)            [[ -n "$slug" ]] || die "slug required"; id_rotate "$slug" ;;
    disable)           [[ -n "$slug" ]] || die "slug required"; id_disable "$slug" ;;
    unregister)        [[ -n "$slug" ]] || die "slug required"; id_unregister "$slug" ;;
    mode)              [[ -n "$slug" && -n "${3:-}" ]] || die "usage: identity.sh mode <slug> <local|both|oidc_only>"; id_mode "$slug" "$3" ;;
    rotate-breakglass) [[ -n "$slug" ]] || die "slug required"; _id_require_target "$slug"
                       _id_breakglass_provided "$slug" || die "${slug} does not provide a break-glass account (by design, per its manifest); there is nothing to rotate." "It keeps its own sign-in as the backup to single sign-on."
                       _id_breakglass "$slug" rotate || die "break-glass rotation failed for ${slug}; the stored password was NOT changed. Diagnose: sudo vibe identity breakglass-status ${slug}" ;;
    breakglass-status) [[ -n "$slug" ]] || die "slug required"; _id_require_target "$slug"
                       _bg_out="$(id_breakglass_status "$slug")"; printf '%s\n' "$_bg_out"
                       # A good answer (or a product no longer in oidc_only) clears a re-check alert.
                       if [[ "$_bg_out" == *'"state": "verified"'* || "$(_extract_env_value "$(_id_env_file "$slug")" VIBE_AUTH_MODE)" != "oidc_only" ]]; then _id_bg_alert_write "$slug" clear; fi ;;
    recheck-breakglass) [[ -z "$slug" ]] || _id_require_target "$slug"; id_recheck_breakglass "$slug" "${3:-re-check}" ;;
    breakglass-alerts) id_breakglass_alerts ;;
    access)            [[ -n "$slug" ]] || die "slug required"; id_access "$slug" "${3:-}" "${4:-none}" ;;
    # The console cannot read Sentinel's settings, so the host records its
    # status (the same JSON as `status --no-verify`) as a host fact the
    # Single sign-on panel shows: after each sentinel-identity host action,
    # and from bootstrap and doctor.
    report-host)       [[ -n "$slug" ]] || die "slug required"; id_report_host "$slug" ;;
    report-sentinel)   id_report_sentinel ;;
    setup-token)       id_setup_token ;;
    rebase)            id_rebase ;;
    address-drift)     id_address_drift ;;
    reapply-address)   id_reapply_address ;;
    register-all)      id_register_all ;;
    sync-idp-name)     id_sync_idp_name ;;
    disable-all)       id_disable_all ;;
    portal-gate)
      case "${2:-status}" in
        status) id_portal_gate_status ;;
        on)     id_portal_gate_on ;;
        off)    id_portal_gate_off ;;
        access) id_portal_gate_access "${3:-}" "${4:-none}" ;;
        *) die "usage: identity.sh portal-gate <status|on|off|access [open|restricted] [everyone|none]>" ;;
      esac ;;
    *) die "usage: identity.sh <status|register|rotate|disable|unregister|mode|rotate-breakglass|breakglass-status|recheck-breakglass|breakglass-alerts|access|setup-token|rebase|address-drift|reapply-address|register-all|sync-idp-name|disable-all|portal-gate|report-host|report-sentinel> [slug] [arg]" ;;
  esac
fi
