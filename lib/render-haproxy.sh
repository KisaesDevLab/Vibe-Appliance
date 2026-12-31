# lib/render-haproxy.sh — atomically render /opt/vibe/data/emergency-proxy/haproxy.cfg.
#
# Idempotency: rendering the same state produces byte-identical output.
#   The atomic write-tmp + rename pattern means a Ctrl-C mid-render is
#   safe and the live file is never half-written.
# Reverse: rm /opt/vibe/data/emergency-proxy/haproxy.cfg and re-run.
#   No .bak files (the config is fully derived from state + manifests, so
#   an older revision is reproducible by re-running with prior state).
#
# Inputs:
#   /opt/vibe/state.json                      — enabled apps list
#   console/manifests/<slug>.json             — for each enabled app, source of emergencyPort
#
# Output:
#   /opt/vibe/data/emergency-proxy/haproxy.cfg
#
# Validation: when haproxy:3.2-alpine is locally available, the rendered
# file is validated via `docker run --rm` before installation. Validation
# failure aborts the render with the live file untouched.
#
# Reload: if vibe-emergency-proxy is running, send SIGHUP after install
# (HAProxy's hitless reload). If not running yet (first bootstrap), do
# nothing — phase_core_up will start the container and the new config is
# loaded at start.

# shellcheck shell=bash
# Depends on: log_info, log_step, log_warn, die (lib/log.sh)

VIBE_DIR="${VIBE_DIR:-/opt/vibe}"
VIBE_HAPROXY_DIR="${VIBE_HAPROXY_DIR:-${VIBE_DIR}/data/emergency-proxy}"
VIBE_HAPROXY_CFG="${VIBE_HAPROXY_CFG:-${VIBE_HAPROXY_DIR}/haproxy.cfg}"
VIBE_HAPROXY_503="${VIBE_HAPROXY_503:-${VIBE_HAPROXY_DIR}/503.http}"
VIBE_HAPROXY_IMAGE="${VIBE_HAPROXY_IMAGE:-haproxy:3.2-alpine}"
VIBE_HAPROXY_CONTAINER="${VIBE_HAPROXY_CONTAINER:-vibe-emergency-proxy}"
VIBE_STATE_FILE="${VIBE_STATE_FILE:-${VIBE_DIR}/state.json}"

render_haproxy() {
  local manifests_dir="${APPLIANCE_DIR}/console/manifests"
  local source_503="${APPLIANCE_DIR}/haproxy/503.http"

  # Fail explicitly on mkdir error rather than letting the subsequent
  # `cat > "$VIBE_HAPROXY_CFG"` redirect fail with a confusing message.
  # Common causes: read-only fs, permission denied, mountpoint missing.
  mkdir -p "$VIBE_HAPROXY_DIR" || \
    die "render_haproxy: cannot create $VIBE_HAPROXY_DIR — check filesystem permissions and mount status."

  # Phase 8.5 W-D defensive seed. If haproxy.cfg or 503.http don't yet
  # exist on disk and `docker compose up -d` runs (phase_core_up), Docker
  # creates a *directory* at the bind-mount path and HAProxy fails to
  # read its config. To avoid that pathology in any failure scenario
  # downstream (python missing, validation error, Ctrl-C), seed the
  # files NOW with a minimal valid stats-only config that HAProxy will
  # at least parse and serve. The full python render below atomically
  # overwrites this seed via mv on success; on failure, the seed remains
  # and the operator gets a working stats-only proxy with a clear log
  # entry to investigate.
  if [[ ! -f "$VIBE_HAPROXY_CFG" ]]; then
    cat >"$VIBE_HAPROXY_CFG" <<'STUB'
# Seed config written by lib/render-haproxy.sh — stats-only fallback if
# the full render fails. Replaced atomically on the next successful run.
global
  daemon
  maxconn 200
  log stdout format raw local0
defaults
  mode http
  log global
  option dontlognull
  timeout connect 5s
  timeout client 30s
  timeout server 30s
frontend stats
  bind *:5199
  stats enable
  stats uri /
  stats refresh 10s
STUB
    chmod 644 "$VIBE_HAPROXY_CFG"
    log_info "seeded stats-only haproxy.cfg fallback at $VIBE_HAPROXY_CFG"
  fi

  # Deploy the static 503 page (idempotent — only copies if differs).
  if [[ -f "$source_503" ]]; then
    if ! cmp -s "$source_503" "$VIBE_HAPROXY_503" 2>/dev/null; then
      cp "$source_503" "$VIBE_HAPROXY_503"
      chmod 644 "$VIBE_HAPROXY_503"
      log_info "deployed 503.http to $VIBE_HAPROXY_503"
    fi
  else
    # Repo source missing — write a minimal 503 stub so the bind-mount
    # finds a file rather than creating a directory. HAProxy's errorfile
    # directive will load this if any backend goes down.
    if [[ ! -f "$VIBE_HAPROXY_503" ]]; then
      printf 'HTTP/1.0 503 Service Unavailable\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\nApp not running. See /admin.\n' > "$VIBE_HAPROXY_503"
      chmod 644 "$VIBE_HAPROXY_503"
      log_warn "haproxy/503.http source missing; wrote a minimal 503 stub at $VIBE_HAPROXY_503"
    fi
  fi

  if ! command -v python3 >/dev/null 2>&1; then
    log_warn "python3 not available; skipping full haproxy.cfg render — stats-only seed remains in place. Re-run after installing python3."
    return 0
  fi

  log_step "rendering haproxy.cfg"

  local tmp
  tmp="$(mktemp "${VIBE_HAPROXY_CFG}.XXXXXX")"
  # mktemp defaults to mode 600 (owner-only). The downstream validation
  # step bind-mounts this file into a one-shot haproxy:3.2-alpine
  # container that runs as the unprivileged `haproxy` user — which
  # cannot read mode-600 root-owned files. Flipping to 644 (matching
  # the eventual final-file mode) lets validation actually work.
  # haproxy.cfg contains routing config, no secrets — 644 is safe.
  chmod 644 "$tmp"

  python3 - "$manifests_dir" "$VIBE_STATE_FILE" "$tmp" <<'PYEOF'
import json, os, re, sys
from pathlib import Path

(manifests_dir, state_path, out_path) = sys.argv[1:4]

# Load state — may not exist on a brand-new bootstrap, in which case no
# apps are enabled and we render a stats-only config.
state = {}
try:
    with open(state_path) as f:
        state = json.load(f)
except (FileNotFoundError, json.JSONDecodeError):
    pass

# Render a frontend for every manifest-declared emergencyPort,
# regardless of whether the app is currently enabled. The
# docker-compose.yml publishes the ports unconditionally (one publish
# line per port — see the explicit list in the compose file); if
# HAProxy doesn't have a frontend bound on a published port, the host's
# docker-proxy accepts the TCP connection but then RST's it the moment
# the container has nothing listening. The client sees
# "connection reset by peer" with no helpful indication of what's
# wrong. By always emitting a frontend, disabled apps get the friendly
# 503 ("App not running — enable from admin console") that the panel
# was designed to show. HAProxy's `init-addr none` lets the server
# stay DOWN at start-up if the upstream container doesn't exist yet, so
# this is safe. NOT `last,libc,none`: the libc step is a blocking
# getaddrinfo per server before HAProxy listens on anything, and with
# ~30 catalog hostnames that don't exist (plus a tailnet search domain)
# the first LAN box took minutes to come up after every restart — every
# emergency port refused, doctor red — while `none` listens in a second
# and the `resolvers docker` block picks each upstream up at runtime.
all_app_slugs = []
for fname in sorted(Path(manifests_dir).iterdir() if Path(manifests_dir).is_dir() else []):
    if not fname.name.endswith(".json") or fname.name.startswith("_"):
        continue
    all_app_slugs.append(fname.name[:-len(".json")])

frontends = []
# Track ports across ALL manifests too — two apps declaring the same
# port (e.g. typo) would emit duplicate `bind *:N` lines and HAProxy
# would refuse to start. First-declarer wins; the rest get a stderr
# warning. The 5199 stats port is internally bound by the global config
# (not via candidates) so doesn't conflict here.
seen_ports_global = set()
for slug in all_app_slugs:
    mpath = Path(manifests_dir) / f"{slug}.json"
    if not mpath.exists():
        continue
    try:
        with open(mpath) as f:
            m = json.load(f)
    except (json.JSONDecodeError, OSError):
        continue
    # userFacing=false used to bail here. Wrong: that flag controls
    # CUSTOMER-landing visibility (server.js filters those out of
    # /api/v1/public/apps), not whether STAFF get emergency access.
    # The emergency proxy is UFW-gated to RFC1918 + Tailscale CGNAT
    # (lib/ufw-rules.sh) — it's intrinsically staff-only regardless of
    # what the app is. Apps like vibe-shield (staff-admin UI, NOT
    # customer-facing) need a fallback path when Caddy / TLS is broken
    # just as much as customer-facing apps do. The remaining gate is
    # the emergencyPort declaration itself: apps that don't declare
    # one (or any subdomains[].emergencyPort) produce an empty
    # candidates list below and emit no frontend. Truly headless
    # server-to-server services like vibe-glm-ocr have no port to
    # declare and stay out automatically.
    # Another orchestrator's unit gets no emergency frontend here. A Sentinel
    # module publishes its own host ports (manifest hostPorts) on the mesh or
    # loopback and is reached there; binding a second listener for it in this
    # proxy would either collide with that publish or proxy to a container
    # that is not on vibe_net.
    if m.get("runtime", "appliance") != "appliance":
        continue
    upstream = m.get("routing", {}).get("default_upstream")
    if not upstream:
        continue

    # Phase 8.5 v1.2 — multi-subdomain support. If the manifest declares
    # a subdomains[] array, emit one frontend per item that has an
    # emergencyPort. Otherwise fall back to the single top-level
    # emergencyPort (v1.1 path). Vibe-Connect uses subdomains[] to expose
    # both the staff portal (5181) and client portal (5182) separately
    # while still pointing at the same default_upstream until the
    # upstream Vibe-Connect repo splits its client container.
    candidates = []
    subdomains = m.get("subdomains") or []
    if subdomains:
        for sd in subdomains:
            if not isinstance(sd, dict):
                continue
            sd_port = sd.get("emergencyPort")
            if sd_port is None:
                continue
            # Build a label suffix when this subdomain has a distinct
            # audience or name from the entry's own name. Comparing to
            # the per-subdomain `name` (not the manifest top-level
            # `subdomain`) — the prior comparison was semantically off
            # because audience is per-subdomain metadata, not app-wide.
            label_suffix = ""
            audience = sd.get("audience")
            if audience and audience != sd.get("name"):
                label_suffix = f" — {audience}"
            elif sd.get("name") and sd["name"] != m.get("subdomain"):
                label_suffix = f" — {sd['name']}"
            candidates.append({
                "port":  sd_port,
                "name_suffix": "_" + sd.get("name", "").replace("-", "_"),
                "label_suffix": label_suffix,
                "note":  sd.get("emergencyNote") or m.get("emergencyNote") or "",
                # Per-subdomain backend. The Caddy renderer's extra-subdomain
                # vhosts already honor `target` (entry.get("target") or
                # default_upstream); without the same here every emergency
                # port pointed at default_upstream, so a client-portal port
                # (vibe-connect's 5182, vibe-time-billing's portal listener)
                # served the STAFF app instead of the surface its label
                # promised.
                "target": sd.get("target") or "",
            })
    else:
        port = m.get("emergencyPort")
        if port is not None:
            candidates.append({
                "port":  port,
                "name_suffix": "",
                "label_suffix": "",
                "note":  m.get("emergencyNote", ""),
            })

    # Belt-and-suspenders: detect duplicate ports within this manifest's
    # subdomains[]. JSON Schema can't express "unique emergencyPort
    # across array items"; if two items share a port, HAProxy refuses
    # to bind the second. Catch it here with a clear stderr warning
    # rather than letting HAProxy fail at runtime.
    seen_ports_local = set()
    for c in candidates:
        port = c["port"]
        if port in seen_ports_local:
            sys.stderr.write(
              f"render-haproxy: duplicate emergencyPort={port} in {slug} "
              f"manifest's subdomains[]; skipping the second declaration\n")
            continue
        seen_ports_local.add(port)
        # Belt-and-suspenders type + range check. The schema enforces
        # `"type": "integer"` and the 5171-5198 range at validation time,
        # but a hand-edited manifest could bypass that. Reject anything
        # that's not a plain int (refuse strings, floats, bools — bool is
        # technically an int subclass in Python so check explicitly).
        if (not isinstance(port, int)
                or isinstance(port, bool)
                or not (5171 <= port <= 5198)):
            sys.stderr.write(
              f"render-haproxy: refusing emergencyPort={port!r} in {slug} "
              f"manifest (must be integer in 5171-5198)\n")
            continue
        if port in seen_ports_global:
            sys.stderr.write(
              f"render-haproxy: emergencyPort={port} in {slug} clashes with "
              f"a port already claimed by an earlier manifest; skipping\n")
            continue
        seen_ports_global.add(port)
        frontends.append({
            "slug":       slug,
            "name":       slug.replace("-", "_") + c["name_suffix"],
            "port":       port,
            "upstream":   c.get("target") or upstream,
            "label":      m.get("displayName", slug) + c["label_suffix"],
            "note":       c["note"],
            "health":     "/api/v1/ping",
            "kind":       "app",
            # manifest.routing.root_redirect - an app that serves nothing
            # at `/`. The emergency frontend is root-served by definition
            # (there is no path to mount under on a bare port), so without
            # this the fallback URL printed in CREDENTIALS.txt and the
            # Emergency Access panel lands on the app's own 404.
            "root_redirect": (m.get("routing", {}) or {}).get("root_redirect") or "",
            # manifest.routing.matchers — the path-based splits the app
            # declares. render-caddyfile.sh has always honored these; this
            # renderer read only `default_upstream`, so every emergency
            # frontend sent /api/* to the app's STATIC web tier.
            #
            # PRIMARY SURFACE ONLY. A matcher's `upstream` is wired for the
            # manifest's default_upstream; on a subdomains[] entry that
            # overrides `target` it names the wrong container port. Applying
            # vibe-connect's `/socket.io/* -> vibe-connect-client:80` to the
            # client-portal frontend (target :8080) would send client
            # WebSocket traffic to the STAFF surface. render-caddyfile.sh
            # ignores matcher upstreams on secondary subdomain vhosts for
            # exactly this reason (see its extra-subdomain vhost block);
            # emergency frontends follow the same rule.
            "matchers": ((m.get("routing", {}) or {}).get("matchers") or [])
                        if (c.get("target") or upstream) == upstream else [],
        })

# Phase 8.5 v1.2 — fallback ports for infra services. Same pattern as
# the per-app frontends: HAProxy proxies the appliance's own admin
# tools (Duplicati, Portainer) on a dedicated port so they're reachable
# when Caddy / DNS / certs are broken. Cockpit is intentionally absent
# from this list — it already binds :9090 on the host (its own port is
# its emergency port), and it can't be path-prefix routed for use as a
# Caddy backend either way. Health checks use `/` since these tools
# don't expose a Vibe-style `/api/v1/ping` endpoint.
INFRA_FRONTENDS = [
    {
        "name":     "duplicati",
        "port":     5198,
        "upstream": "vibe-duplicati:8200",
        "label":    "Duplicati (backup)",
        "note":     "",
        "health":   "/",
        "kind":     "infra",
    },
    {
        "name":     "portainer",
        "port":     5197,
        "upstream": "vibe-portainer:9000",
        "label":    "Portainer (containers)",
        "note":     "",
        "health":   "/",
        "kind":     "infra",
    },
]
for fe in INFRA_FRONTENDS:
    if fe["port"] in seen_ports_global:
        sys.stderr.write(
          f"render-haproxy: emergencyPort={fe['port']} for {fe['name']} clashes "
          f"with an app manifest's port; skipping the infra frontend\n")
        continue
    seen_ports_global.add(fe["port"])
    frontends.append(fe)

# ---- Emit haproxy.cfg ----------------------------------------------------
lines = []
lines.append("# /opt/vibe/data/emergency-proxy/haproxy.cfg — generated by lib/render-haproxy.sh.")
lines.append("# Manual edits will be overwritten on the next render. To extend, modify")
lines.append("# the renderer or add an emergencyPort to a manifest.")
lines.append("")
lines.append("global")
lines.append("  daemon")
lines.append("  maxconn 200")
lines.append("  log stdout format raw local0")
# /tmp not /var/run: haproxy:3.2-alpine runs as the unprivileged
# `haproxy` user (uid 99), which can't write to /var/run (root-owned).
# /tmp is always writable by all users. The socket is currently only
# referenced for ad-hoc diagnostics ("docker exec ... socat - /tmp/...");
# reload uses `docker kill -s HUP` so the socket path being non-canonical
# is harmless. NB: `haproxy -c -f` validates config syntax WITHOUT
# binding any sockets, which is why /var/run mistakes pass validation
# but kill the live container — caught only at runtime.
lines.append("  stats socket /tmp/haproxy.sock mode 600 level admin")
lines.append("")
# Resolvers section — HAProxy resolves backend hostnames at config-parse
# time by default. During phase_caddy (Phase 6) the upstream containers
# don't exist yet (phase_core_up brings them up in Phase 7) and config
# validation fails with "could not resolve address vibe-duplicati". The
# resolvers block + per-server `init-addr none` lets HAProxy
# start with the backend marked DOWN if DNS isn't yet answering, then
# re-resolve at runtime against Docker's embedded DNS (127.0.0.11)
# inside the vibe_net network.
lines.append("# Docker's embedded DNS for re-resolution at runtime. Combined with")
lines.append("# `init-addr none` on each server, lets HAProxy start before")
lines.append("# upstream containers exist (Phase 6 validation, Phase 7 startup race).")
lines.append("resolvers docker")
lines.append("  nameserver dns 127.0.0.11:53")
lines.append("  resolve_retries 3")
lines.append("  timeout resolve 1s")
lines.append("  timeout retry 1s")
lines.append("  hold valid 10s")
lines.append("  hold other 10s")
lines.append("  hold refused 10s")
lines.append("  hold nx 10s")
lines.append("  hold timeout 10s")
lines.append("  hold obsolete 10s")
lines.append("")
lines.append("defaults")
lines.append("  mode http")
lines.append("  log global")
lines.append("  option httplog")
lines.append("  option dontlognull")
lines.append("  option forwardfor")
lines.append("  option http-server-close")
lines.append("  timeout connect 5s")
lines.append("  timeout client 30s")
lines.append("  timeout server 30s")
lines.append("  retries 2")
lines.append("  errorfile 503 /usr/local/etc/haproxy/503.http")
lines.append("")
lines.append("# Stats UI — bound to loopback only via the compose port mapping")
lines.append("# (127.0.0.1:5199:5199). SSH-tunnel to access for diagnostics.")
lines.append("frontend stats")
lines.append("  bind *:5199")
lines.append("  stats enable")
lines.append("  stats uri /")
lines.append("  stats refresh 10s")
lines.append("  stats admin if TRUE")
lines.append("")

if not frontends:
    lines.append("# No apps with emergencyPort enabled — stats-only config. Frontends")
    lines.append("# will be appended here by lib/render-haproxy.sh as apps get toggled on.")
else:
    lines.append("# Emergency-access frontends. Each has a per-IP rate limit of")
    lines.append("# 30 req/sec via stick-table to prevent accidental DoS from a")
    lines.append("# misbehaving LAN client. Backends health-check via GET / and")
    lines.append("# accept any non-5xx as 'alive' — apps' web tiers serve the SPA")
    lines.append("# at root (200), infra services redirect (3xx), and the prior")
    lines.append("# strict /api/v1/ping + 200-only check marked apps DOWN whose")
    lines.append("# web tier doesn't proxy /api/* internally (Vibe-Tax-Research's")
    lines.append("# web tier returns 404 for /api/v1/ping → permanently DOWN).")
    for fe in frontends:
        lines.append("")
        lines.append(f"# [{fe.get('kind', 'app')}] {fe['label']}" + (f" — {fe['note']}" if fe['note'] else ""))
        lines.append(f"frontend fe_{fe['name']}")
        lines.append(f"  bind *:{fe['port']}")
        lines.append(f"  stick-table type ip size 1m expire 60s store http_req_rate(10s)")
        lines.append(f"  http-request track-sc0 src")
        lines.append(f"  http-request deny deny_status 429 if {{ sc_http_req_rate(0) gt 300 }}")
        # Drop the client's own X-Forwarded-For. `option forwardfor` ADDS a
        # header with the connecting address and leaves the client's in front,
        # so an app that trusts two hops (Vibe 1099) read the made-up one.
        lines.append(f"  http-request del-header X-Forwarded-For")
        # Exact-path match on `/` only: everything else still reaches the
        # backend. Emitted after the rate-limit deny so a flood can't be
        # cheaply amplified into redirects.
        if fe.get("root_redirect"):
            lines.append(
                f"  http-request redirect location {fe['root_redirect']} code 308 "
                "if { path / }")
        # Path-based splits from manifest.routing.matchers. Without these
        # the app's static web tier answered /api/* itself: an SPA
        # try_files fallback returns index.html with 200 for a GET and 405
        # for a POST, so `POST /api/auth/login` could never reach the API
        # and sign-in was impossible on every emergency port — the ONLY
        # LAN/Tailscale path for a rootServedOnly app.
        matcher_backends = []          # [(suffix, upstream)] in first-seen order
        upstream_to_suffix = {}        # dedupe: /api, /healthz, /readyz share one
        for mt in fe.get("matchers") or []:
            if not isinstance(mt, dict):
                continue
            m_path = (mt.get("path") or "").strip()
            m_up   = (mt.get("upstream") or "").strip()
            m_name = (mt.get("name") or "").strip()
            if not m_path or not m_up or not m_name:
                continue
            # A matcher pointing at the frontend's own upstream needs no split.
            if m_up == fe["upstream"]:
                continue
            safe = re.sub(r"[^A-Za-z0-9_]", "_", m_name)
            suffix = upstream_to_suffix.get(m_up)
            if suffix is None:
                suffix = safe
                upstream_to_suffix[m_up] = suffix
                matcher_backends.append((suffix, m_up))
            acl_name = f"acl_{fe['name']}_{safe}"
            if m_path.endswith("/*"):
                # Caddy's `/api/*` matches /api and everything beneath it.
                # Two acl lines sharing a name OR together in HAProxy.
                prefix = m_path[:-2]
                lines.append(f"  acl {acl_name} path_beg {prefix}/")
                lines.append(f"  acl {acl_name} path {prefix}")
            else:
                lines.append(f"  acl {acl_name} path {m_path}")
            lines.append(f"  use_backend be_{fe['name']}_{suffix} if {acl_name}")
        lines.append(f"  default_backend be_{fe['name']}")
        lines.append(f"backend be_{fe['name']}")
        lines.append(f"  option httpchk GET /")
        lines.append(f"  http-check expect status 100-499")
        lines.append(f"  server {fe['name']} {fe['upstream']} check inter 30s fall 3 rise 1 resolvers docker init-addr none")
        for suffix, m_up in matcher_backends:
            lines.append(f"backend be_{fe['name']}_{suffix}")
            lines.append(f"  option httpchk GET /")
            lines.append(f"  http-check expect status 100-499")
            lines.append(f"  server {fe['name']}_{suffix} {m_up} check inter 30s fall 3 rise 1 resolvers docker init-addr none")

# encoding pinned explicitly: several emitted comment lines contain
# non-ASCII (em-dashes, an arrow), and manifest displayName / note values
# are interpolated into the frontend headers. Python picks the write
# encoding from the locale, so on a host running under a non-UTF-8
# locale (LC_ALL=C in a cron/systemd context that escapes PEP 538's
# coercion) this write raises UnicodeEncodeError and the render dies —
# leaving the stats-only seed config in place with no frontends.
with open(out_path, "w", encoding="utf-8") as f:
    f.write("\n".join(lines) + "\n")

print(f"rendered {len(frontends)} frontend(s)")
PYEOF
  # Callers run this function under `if !` / `|| log_warn`, which
  # suspends errexit for the whole body — without an explicit check a
  # python exception would fall through and install $tmp, still the
  # EMPTY mktemp file, wiping every emergency frontend while reporting
  # success (validation is skipped when the haproxy image isn't pulled).
  local render_rc=$?
  if [[ $render_rc -ne 0 ]]; then
    rm -f "$tmp"
    log_error "haproxy.cfg renderer exited non-zero (rc=$render_rc). Live config unchanged."
    log_error "Common causes: a malformed console/manifests/<slug>.json, or a non-UTF-8 locale."
    log_error "Diagnose: sudo python3 -m json.tool /opt/vibe/state.json; then each enabled manifest."
    return 1
  fi
  if [[ ! -s "$tmp" ]]; then
    rm -f "$tmp"
    log_error "haproxy.cfg renderer produced an empty file. Live config unchanged."
    return 1
  fi

  # Validate via a one-shot haproxy container if the image is available
  # locally. On first bootstrap, phase_pull runs before phase_caddy so
  # the image will be present.
  if docker image inspect "$VIBE_HAPROXY_IMAGE" >/dev/null 2>&1; then
    if ! docker run --rm \
          -v "${tmp}:/usr/local/etc/haproxy/haproxy.cfg:ro" \
          -v "${VIBE_HAPROXY_503}:/usr/local/etc/haproxy/503.http:ro" \
          "$VIBE_HAPROXY_IMAGE" haproxy -c -f /usr/local/etc/haproxy/haproxy.cfg \
          >>"$VIBE_LOG_FILE" 2>&1; then
      rm -f "$tmp"
      die "haproxy.cfg validation failed; live config untouched. See $VIBE_LOG_FILE."
    fi
  else
    log_warn "haproxy image not yet pulled; skipping config validation"
  fi

  # Atomic install.
  mv "$tmp" "$VIBE_HAPROXY_CFG"
  chmod 644 "$VIBE_HAPROXY_CFG"
  log_info "haproxy.cfg installed at $VIBE_HAPROXY_CFG"

  # Reload if running. SIGHUP is HAProxy's hitless reload.
  if docker ps --filter "name=^${VIBE_HAPROXY_CONTAINER}$" --filter status=running -q 2>/dev/null | grep -q .; then
    if docker kill -s HUP "$VIBE_HAPROXY_CONTAINER" >>"$VIBE_LOG_FILE" 2>&1; then
      log_ok "emergency-proxy reloaded (SIGHUP)"
    else
      log_warn "could not signal $VIBE_HAPROXY_CONTAINER; new config takes effect on next restart"
    fi
  fi
}

# Standalone invocation: source siblings, then render.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  set -euo pipefail
  _self_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  APPLIANCE_DIR="${APPLIANCE_DIR:-$(cd "${_self_dir}/.." && pwd)}"
  export APPLIANCE_DIR
  # shellcheck source=/dev/null
  . "${APPLIANCE_DIR}/lib/log.sh"
  log_init
  log_set_phase "haproxy"
  render_haproxy
fi
