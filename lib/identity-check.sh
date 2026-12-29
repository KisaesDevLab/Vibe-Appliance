#!/usr/bin/env bash
# lib/identity-check.sh - is the appliance's identity provider reachable the
# way other products (Vibe Sentinel first) will reach it?
#
# Sourced by lib/enable-app.sh (right after a unit that provides "identity"
# is enabled and Caddy reloaded) and by doctor.sh. Read-only: it reads the
# live Caddyfile and probes two health paths from the console container
# (lib/health-probe.sh), and changes nothing.
#
# The two paths are the identity contract, not one product's details:
# Sentinel's preflight/identity.sh asks <base>/auth/-/health/live/
# (Authentik) and <base>/vibe-auth/health (the broker). Which containers
# answer them comes from the provider's manifest: routing.default_upstream
# is the broker, the routing.mounts entry for /auth is Authentik.
#
# Requires: lib/health-probe.sh (probe_http_code), python3.

IDENTITY_AUTHENTIK_HEALTH="/auth/-/health/live/"
IDENTITY_BROKER_HEALTH="/vibe-auth/health"

# identity_provider_manifests <manifests-dir> - one path per appliance unit
# whose manifest says provides: ["identity"].
identity_provider_manifests() {
  python3 - "$1" <<'PYEOF' 2>/dev/null || true
import json, os, sys
d = sys.argv[1]
for f in sorted(os.listdir(d)):
    if not f.endswith(".json") or f.startswith("_"):
        continue
    p = os.path.join(d, f)
    try:
        m = json.load(open(p, encoding="utf-8"))
    except Exception:
        continue
    if (m.get("runtime") or "appliance") == "appliance" and "identity" in (m.get("provides") or []):
        print(p)
PYEOF
}

# identity_routes_problems <manifest> <caddyfile> - one line per problem,
# nothing when the provider is routed and answering.
identity_routes_problems() {
  local manifest="$1" caddyfile="$2" fields broker authentik code
  fields="$(python3 - "$manifest" <<'PYEOF' 2>/dev/null || true
import json, sys
m = json.load(open(sys.argv[1], encoding="utf-8"))
r = m.get("routing") or {}
auth = ""
for mt in r.get("mounts") or []:
    if str(mt.get("path", "")).rstrip("/") == "/auth":
        auth = mt.get("upstream", "")
print(r.get("default_upstream", ""), auth or "-")
PYEOF
)"
  read -r broker authentik <<<"$fields"
  [[ "$authentik" == "-" ]] && authentik=""

  if [[ -z "$broker" ]]; then
    echo "the identity provider's manifest names no broker upstream (routing.default_upstream)"
    return 0
  fi
  if [[ -z "$authentik" ]]; then
    echo "the identity provider's manifest routes nothing at /auth (routing.mounts), so Authentik is not published"
  fi

  if [[ ! -s "$caddyfile" ]]; then
    echo "the live Caddyfile ($caddyfile) is missing or empty"
  else
    grep -q "reverse_proxy[[:space:]]\+${broker}\b" "$caddyfile" \
      || echo "the Caddyfile has no route to the broker ($broker), so /vibe-auth/ is not served"
    if [[ -n "$authentik" ]]; then
      grep -q "reverse_proxy[[:space:]]\+${authentik}\b" "$caddyfile" \
        || echo "the Caddyfile has no route to Authentik ($authentik), so /auth/ is not served"
      grep -Eq '(handle|handle_path|route|@[A-Za-z0-9_-]+ path)[^{]*/auth(/|\*|[[:space:]])' "$caddyfile" \
        || echo "the Caddyfile has no /auth/ path handler"
    fi
  fi

  code="$(probe_http_code "http://${broker}${IDENTITY_BROKER_HEALTH}")"
  if [[ -z "$code" ]]; then
    echo "could not probe the broker: vibe-console is not running"
  elif [[ "$code" == "404" && "$(probe_http_code "http://${broker}/health")" == "200" ]]; then
    # Up, but served at the root of its own subdomain by a broker that only
    # knows the address it is mounted at. Re-rendering Caddy cannot help.
    echo "the broker is healthy but too old to answer ${IDENTITY_BROKER_HEALTH} on its own subdomain. Sign-in is not affected; installing Vibe Sentinel needs it. Update Vibe Auth, then run doctor again"
  elif [[ "$code" != "200" ]]; then
    echo "the broker did not answer http://${broker}${IDENTITY_BROKER_HEALTH} (HTTP ${code})"
  fi
  if [[ -n "$authentik" ]]; then
    code="$(probe_http_code "http://${authentik}${IDENTITY_AUTHENTIK_HEALTH}")"
    # Authentik: any 2xx, as Sentinel's preflight accepts.
    if [[ -n "$code" && "$code" != 2?? ]]; then
      echo "Authentik did not answer http://${authentik}${IDENTITY_AUTHENTIK_HEALTH} (HTTP ${code})"
    fi
  fi
  return 0
}
