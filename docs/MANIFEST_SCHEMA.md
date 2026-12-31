# Vibe-Appliance — Per-App Manifest Schema

Every Vibe app that the appliance composes ships a single
`.appliance/manifest.json` in its repo. The appliance reads these
manifests at install time (currently from `console/manifests/<slug>.json`
in this repo, until each upstream app's manifest lands; see
`docs/PHASES.md` Phase 5) and bakes them into the console's app
registry.

The manifest is the **only** way the appliance learns about an app. The
console must never contain `if (slug === "vibe-tb")` branches; if a piece
of behaviour is app-specific, encode it as a manifest field, not as
code. Adding the seventh app must be a one-file change.

The canonical JSON Schema lives at `console/manifest.schema.json`; this
document is the human-readable companion.

---

## Top-level shape

```jsonc
{
  "schemaVersion": 1,                       // integer, required
  "slug": "vibe-tb",                        // [a-z][a-z0-9-]+, required
  "displayName": "Vibe Trial Balance",      // string, required
  "description": "Tax preparation and ...", // string, required
  "logo": "tb.svg",                         // optional, asset under console/ui/static/logos/

  "image":      { ... },                    // required, see below
  "subdomain":  "tb",                       // required for domain mode; the DEFAULT host label (see "Host labels")
  "ports":      { ... },                    // required for routing
  "routing":    { ... },                    // required, how Caddy splits traffic
  "depends":    ["postgres", "redis"],      // optional, hard deps the appliance must run
  "optionalDepends": ["vibe-glm-ocr"],      // optional, soft deps; appliance does not block
  "requiredApps": ["vibe-ai-router"],       // optional, HARD app deps; pre-flight refuses without them
  "dataOwner":  "10001:10001",              // optional, uid:gid for /opt/vibe/data/apps/<slug>/

  // --- federation: units another orchestrator installs -------------------
  "runtime":    "appliance",                // "appliance" (default) | "sentinel"
  "hostPorts":  [ ... ],                    // ports published on the HOST
  "ownsInfra":  ["postgres", "redis"],      // brings its own, not the shared instance
  "bootOrder":  30,                         // ascending start order within a runtime
  "resources":  { "cores": 4, "ramMb": 8192 },
  "hostPrereqs": ["sysctl:vm.max_map_count>=262144"],
  "ingress":    { "via": "tunnel", "access": "protect" },
  "harnessGate": { "family": "wazuh" },     // upgrade gated on a harness run
  "disableRequires": "compensating-control",
  "preUninstallExport": { "command": [...] },
  "license":    { "name": "PolyForm Internal Use 1.0.0" },

  "env":        { ... },                    // required envelope, see below
  "database":   { ... },                    // optional; omit for stateless apps
  "requiredExtensions": ["vector"],         // optional; PG extensions the app's migrations need

  "firstLogin": { ... },                    // optional, default credentials surfaced in admin
  "adminActions": [ ... ],                  // optional, fixed in-container commands behind console buttons
  "health":     "/api/v1/health",           // required, path that returns 200 only when fully up
  "migrations": { ... }                     // optional; how the appliance runs migrations
}

### `requiredExtensions`

Optional array of Postgres extension names (lowercase, e.g. `vector`,
`pg_search`) that the app's migrations will `CREATE EXTENSION`.
`enable-app.sh`'s pre-flight queries `pg_available_extensions` on
`vibe-postgres` and refuses to enable the app if any are missing —
turning the would-be confusing mid-migration failure ("extension X
is not available") into a clean, actionable error before the app
container ever starts.

The shared Postgres image declared in this repo's `docker-compose.yml`
is `paradedb/paradedb:0.23.2-pg16`, which provides `vector` and
`pg_search`. If you override that image, the override must ship every
`requiredExtensions` value used by every enabled app.
```

### `requiredApps`

Optional array of app slugs that must already be **enabled and
answering their health endpoint** before this app can be enabled.

`optionalDepends` is a note to the reader; this is a gate.
`enable-app.sh`'s pre-flight reads `state.apps.<slug>.enabled` for each
entry and then probes that app's health endpoint, and refuses the enable
naming the app to turn on first. Reserve it for a dependency the app
itself treats as fatal.

Vibe-1040 is the case it exists for. It holds no provider credentials at
all, so its config schema requires a non-empty `VIBE_AI_TOKEN`, and the
appliance can only mint one by calling a running `vibe-ai-router`
console. With the router down, the api, the worker, and the migration
one-shot all throw at import time — three crash loops and nothing that
says why. The pre-flight turns that into one sentence.

Both halves of the check matter and are reported separately: `enabled`
alone is a stale claim after a crash, and a health probe alone cannot
tell "never installed" from "installed and briefly restarting".

### `dataOwner`

Optional `"<uid>:<gid>"` that overrides the ownership
`enable-app.sh` would otherwise derive from the server image's `USER`
directive when it chowns `/opt/vibe/data/apps/<slug>/`.

Needed only when an app's containers do **not** all run as the same user
but **do** share one bind-mounted data directory. Vibe-1040 is the case:
a Node api and worker from `node:24-alpine`, a Python rasterizer from
`python:3.12-slim`, different baked-in uids, and all three reading and
writing the same encrypted blob store. Reading the api image's `USER`
would lock the sidecar out of a directory it has to write.

Declaring it is half a decision: the app's overlay must also pin every
one of those services to the same uid with a compose `user:` key. Change
one without the other and the chown and the containers disagree, which
surfaces as `EACCES` on first write. Omit the field whenever the
image-derived uid is right, which is every other app.

---

## Federation: `runtime` and the fields that follow it

The appliance is not the only thing that installs software on a firm's host.
Vibe Sentinel ships its own installer, its own compose project, its own
Postgres and Redis, and its own ingress — and a firm should still see **one**
catalog. `runtime` is how one manifest schema describes both.

```jsonc
"runtime": "appliance"   // default; installed by lib/enable-app.sh
"runtime": "sentinel"    // installed by vibe-sentinel-installer
```

**`appliance` is the default, and an absent `runtime` means exactly that.** The
schema's conditional-required branch keys on `runtime === "appliance"`, and an
absent property satisfies a `properties` subschema — so every manifest written
before this field existed matches that branch and validates precisely as it did
before. Nothing about the existing apps changed.

### What the appliance does with a foreign runtime: nothing

This is the load-bearing part. A unit with `runtime != "appliance"` is **read**
by the console so it can appear in the catalog, and **skipped** everywhere else:

| Component | Behaviour |
|---|---|
| `lib/render-caddyfile.sh` | `list_enabled_apps()` drops it — no vhost, no path handler, in either routing mode |
| `lib/render-haproxy.sh` | no emergency frontend, enabled or not |
| `infra/cloudflared-up.sh` | no ingress rule and no CNAME; naming one in `CLOUDFLARE_TUNNEL_PUBLISH` is refused with a reason |
| `lib/enable-app.sh` / `lib/disable-app.sh` | refuse outright, naming the installer that owns it |
| `doctor.sh` | reports it as managed elsewhere; does not probe it or check its DNS and certificates |

Each of those is a failure that would otherwise be quiet and confusing. A Caddy
vhost would point this appliance's edge at a container that is not on
`vibe_net`. A CNAME would claim a hostname Sentinel's own provisioner also
writes, and the two would overwrite each other on every re-run. `doctor` would
compare a Sentinel hostname against this host's IP and report every module down.

### `hostPorts`

Ports published on the **host**. Appliance apps never set this — only Caddy and
the emergency proxy publish, which is the appliance's own standing rule. It
exists because a Sentinel module cannot avoid it: Wazuh agents dial 1514/1515,
printers speak IPP on 631, an MFP scanning to a share needs 445. None of those
can be reverse-proxied.

```jsonc
"hostPorts": [
  { "port": 1514, "proto": "tcp", "bind": "mesh",     "label": "Wazuh agent events" },
  { "port": 9200, "proto": "tcp", "bind": "loopback", "label": "OpenSearch" },
  { "port": 30000, "portEnd": 30009, "bind": "mesh",  "label": "FTPS passive" },
  { "port": 3478, "proto": "udp", "bind": "any", "optional": true, "label": "NetBird relay" }
]
```

`bind` is `mesh` | `loopback` | `lan` | `any`. Conflict detection treats `any`
as colliding with everything on that port and two different specific binds as
compatible. `optional: true` marks a publish that only happens behind an opt-in.

`when` marks a publish that depends on the owning installer's own settings:

```jsonc
{ "port": 443, "proto": "tcp", "bind": "mesh",
  "label": "Vaultwarden - the published endpoint in mesh_only mode",
  "when": { "config": ".modules.keys.vaultwarden_mode", "equals": "mesh_only" } }
```

`config` is a dot path into that installer's config file (for `runtime:
"sentinel"`, `/etc/vibe-sentinel/config.json`); `equals` is a string, boolean or
number. A conflict check skips the entry when the value there is absent or
different. The installer merges the compose file that publishes such a port only
when the condition holds, and its CI fails a `when` port that the module's base
compose publishes unconditionally.

Declaring them is what lets **either** installer catch a conflict before a
container fails to bind. The motivating case: the appliance's Caddy binds
`0.0.0.0:443` and Sentinel's Vaultwarden binds `<mesh-ip>:443` in `mesh_only`
mode. Sentinel's `preflight/ports.sh` checks it in that mode and skips it in
tunnel mode, where Vaultwarden publishes nothing. This appliance does not run a
host-port conflict check of its own; the declarations and the tests below are
what it holds.

Two constraints are enforced by tests: host ports are globally unique across
every manifest, and none may fall inside `5171–5198`, which belongs to the
emergency proxy — the thing that is supposed to still work when nothing else
does.

### `ownsInfra`

Infrastructure this unit brings its **own** copy of rather than sharing the
appliance's. Values: `postgres`, `redis`, `ingress`, `identity`, `backup`.
Anything listed is skipped by DB bootstrap and by the shared-URL env renderers.

Sentinel's `core` owns all five. Its Postgres carries the `authentik` and
`vaultwarden` schemas, and Vaultwarden migrates one-way over the firm's entire
credential set — so pointing it at a shared instance is not a decision to make
casually, and this field is how a manifest states the rule does not apply.

### `bootOrder`

Ascending start order **within one runtime**, for a stack whose units come up in
sequence with a health gate between each. `requiredApps` already expresses the
hard edges; this expresses ordering within a tier that has no dependency edge to
hang it on — Wazuh's indexer, manager and dashboard refuse mixed versions and
must move in that order.

A test asserts `bootOrder` never contradicts `requiredApps`. Appliance apps omit
it: they are independent by design and any subset is a valid stack.

### `resources` and `hostPrereqs`

```jsonc
"resources":   { "cores": 4, "ramMb": 8192, "diskFormula": "agents x retention x 1.3" },
"hostPrereqs": ["sysctl:vm.max_map_count>=262144", "kernel:>=5.8+btf", "pkg:auditd", "timesync"]
```

`resources` is a floor checked as **free** capacity, not installed capacity. The
console runs it before the Enable button is live: the appliance's reference host
is a 1vcpu/2GB droplet and Sentinel's core alone wants 4 cores and 8 GB, so on
most firm hosts the honest answer is a second host — and saying so up front
beats a failed install.

`hostPrereqs` entries are real failures that are otherwise discovered late and
cryptically: OpenSearch simply will not start below the `vm.max_map_count`
floor, and Falco's modern eBPF probe needs a kernel with BTF or it silently
falls back to privileged mode.

### `ingress`

**Describes** where a unit is published, for a runtime that owns its own ingress.
The appliance never renders from it.

```jsonc
"ingress": { "via": "tunnel", "access": "protect", "origin": "http2", "hostname": "nb" }
```

`origin: "http2"` means an h2c origin (`http2Origin` in the tunnel config), which
NetBird's gRPC requires and without which it does not work at all.
`access: "bypass"` is for machine-facing endpoints that cannot complete an
interactive Cloudflare Access login — NetBird's agent traffic, and the Bitwarden
clients that talk to Vaultwarden.

This field is what lets the console link to a Sentinel module correctly **without**
the appliance having to learn Access policies, gRPC origins, WAF rate limits and
ACME DNS-01 wildcards, all of which Sentinel's ingress already implements.

### `harnessGate`, `disableRequires`, `preUninstallExport`

The three lifecycle gates a compliance product cannot ship without.

`harnessGate` marks a unit whose upgrade is gated on a detection/integration
harness having been run against the target version. The console **surfaces** the
state; the gate itself stays in `vibe-sentinel-installer`'s `upgrade.sh`, where
it was designed and tested and where there is deliberately no `--force`. Five
families are gated because a break in them does not look like an outage: Uptime
Kuma's socket.io API is unversioned, Vaultwarden migrates one-way over the whole
vault, NetBird is every agent's only path home, Authentik is the IdP, and Wazuh
*is* the detection engine — a broken decoder set reads as "quiet".

`disableRequires: "compensating-control"` means turning the unit off leaves a
hole something else must fill, and the console must collect what that something
is before proceeding. Set on Sentinel's Security Six modules: a firm may
legitimately use Tailscale instead of NetBird or 1Password instead of
Vaultwarden, but the compliance scorecard still needs an answer, so "off"
without a recorded reason is refused rather than silently accepted.

`preUninstallExport` is the command that exports the unit's records before its
teardown. The appliance never runs it; `uninstall.sh --full` refuses until the
unit's own uninstaller has run. Incident records, reports,
attestations and evidence are the firm's compliance artifacts, retained
indefinitely, and several of them have to outlive the tool that produced them by
years.

### `license`

Surfaced in the console catalog so an operator sees the terms before installing.
**Never enforced** — the appliance does not gate installs on an entitlement
check, and gating a security and compliance tool behind a network call is the
wrong trade.

### `sameProductAs`

Slug of another catalog unit that is the **same product shipped by a different
installer** — `vibe-printer` and `sentinel-print` both run
`ghcr.io/kisaesdevlab/vibe-printer`, one packaging of one gateway. The console
renders "one product, two installers — enable one, not both" on both cards and
asks for confirmation before enabling the second copy while the first is
running.

Two invariants, enforced by `tests/manifests/validate-manifests.test.js`:
the link is **symmetric** (each twin names the other, so neither card warns
alone) and the pair spans **different runtimes** (a same-runtime twin is a
duplicate manifest, not a packaging variant).

### Coexisting on one host

`docs/addenda/sentinel-federation.md` records what actually collides when both
appliances share a box, and what does not: `:443` is a real conflict (this
appliance's Caddy binds `0.0.0.0:443`, Sentinel's Vaultwarden binds
`<mesh-ip>:443` in mesh_only mode), while two Cloudflare Tunnels on one zone are
safe because the stale-CNAME pruning in `infra/cloudflared-up.sh` filters on
records pointing at **its own** tunnel id.

### Where the contract lives

`console/manifest.schema.json` in this repo is the single source of truth.
`vibe-sentinel-installer` vendors a pinned copy at `.schema/manifest.schema.json`
and fails CI on drift. Changing the schema is changing a contract two repos
depend on; the test suite here asserts the conditional-required branch keeps its
shape for exactly that reason.

---

## Host labels and operator overrides

`subdomain` and `subdomains[].name` are *default* host labels, not the
final hostname. `lib/vibe_hosts.py` resolves what is actually served:

| Surface | Default | Operator override (used verbatim) |
|---|---|---|
| App primary | `subdomain`, plus `-<HOST_TAG>` when the appliance has a tag | `VIBE_APP_SUBDOMAIN` in `<slug>.env` |
| Extra surface (`subdomains[]` entry that is not the primary and not `internal`) | its `name`, plus the tag | `VIBE_APP_SUBDOMAIN_<NAME>` in `<slug>.env` |

`<NAME>` is the surface name upper-cased with every non-alphanumeric
character replaced by `_`: `client` → `VIBE_APP_SUBDOMAIN_CLIENT`,
`gateway.shield` → `VIBE_APP_SUBDOMAIN_GATEWAY_SHIELD`. A dotted name is
tagged on the label next to the domain (`gateway.shield-office2`).

An app makes a label editable in the console by declaring the key as a
Tier-1 field — nothing in the appliance lists apps or surfaces:

```jsonc
{
  "name": "VIBE_APP_SUBDOMAIN_CLIENT",
  "ui": {
    "tier": 1, "category": "Network", "label": "Client portal subdomain",
    "input": "text", "appliance": "per-app",
    "validate": "regex:^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)?$",
    "postSaveJob": "routing-reconcile"
  }
}
```

`postSaveJob: "routing-reconcile"` is what makes a save re-render the
app's env file, Caddy and the Cloudflare Tunnel; `lib/settings-save.sh`
reads it from the manifest. `tests/routing/hostnames.test.js` fails if an
app declares a public surface without the matching field.

An app learns an extra surface's public URL from its env template: the
marker `@SURFACE_URL_<NAME>@` (same `<NAME>` derivation) becomes
`https://<label>.<domain>` in domain mode and is blanked in LAN and
Tailscale modes, where extra surfaces have no hostname. Vibe-Recap's
`watch` surface reaches it as `SHARE_PUBLIC_URL=@SURFACE_URL_WATCH@`.
`@CLIENT_PORTAL_URL@` remains for the `client` surface Vibe Connect and
Vibe Time & Billing read. `tests/enable/surface-urls.test.js` fails if a
template asks for a surface its manifest does not declare.

No schema change is involved: these are ordinary `env` entries, so
`console/manifest.schema.json` (the contract `vibe-sentinel-installer`
vendors) is untouched. Units with `runtime` other than `appliance` are
never tagged or renamed here.

## `image`

```jsonc
"image": {
  "server":      "ghcr.io/kisaesdevlab/vibe-tb-server",  // required if app has a server tier
  "client":      "ghcr.io/kisaesdevlab/vibe-tb-client",  // optional; many apps are server-only
  "defaultTag":  "latest"                                 // pinned at toggle time, recorded in state.json
}
```

Single-image apps use only `server`. Two-tier apps (front-end + back-end)
use both.

`defaultTag` is what the appliance pulls if the operator doesn't pin a
version. The currently-running tag is recorded in
`state.apps.<slug>.image_server_tag` and `image_client_tag` so updates
have a known rollback target.

---

## `ports`

```jsonc
"ports": {
  "server": 3001,    // container-internal port for the server tier
  "client": 80       // container-internal port for the client tier (omit for server-only)
}
```

These are **container-internal** ports. Nothing in the appliance ever
publishes app ports to the host — Caddy is the only port-publishing
service.

---

## `routing`

How Caddy carves up incoming requests for this subdomain. The render
script translates this into a Caddy site block.

```jsonc
"routing": {
  "default_upstream": "vibe-tb-client:80",   // required; everything not matched below goes here
  "matchers": [
    {
      "name":     "api",                     // arbitrary identifier, used as Caddy matcher name
      "path":     "/api/*",                  // path pattern (Caddy syntax)
      "upstream": "vibe-tb-server:3001"      // service:port inside vibe_net
    },
    {
      "name":      "mcp",
      "path":      "/mcp/*",
      "upstream":  "vibe-tb-server:3001",
      "streaming": true                       // long read_timeout + flush_interval -1 for SSE / MCP
    }
  ]
}
```

`streaming: true` produces:

```
reverse_proxy <upstream> {
    flush_interval -1
    transport http { read_timeout 3600s }
}
```

Apps with a single tier use just `default_upstream` and omit `matchers`.

### `routing.root_redirect`

```jsonc
"routing": {
  "default_upstream": "vibe-printer:8080",
  "root_redirect":    "/admin/"
}
```

A path to 308-redirect the bare `/` to, for an app that serves nothing
at its own root. Emitted only on **root-served surfaces** — the per-app
Caddy vhost (subdomain-per-app mode, and `rootServedOnly` apps in
single-host mode) and the app's emergency-proxy frontend. Path-mounted
apps are unaffected: their prefix handler already lands inside the app.

Vibe-Print is the motivating case: its API is at `/v1` and its admin SPA
is mounted at `/admin`, so `/` is a bare 404 — and `/` is exactly what
the console advertises for a `rootServedOnly` app and all an operator can
type at an emergency port. Without this every URL the appliance printed
for it would be broken.

Both renderers emit an **exact-path** match on `/` only, placed ahead of
the app's own handlers (Caddy `handle` blocks and HAProxy `http-request`
rules are both first-match-wins) so it beats the catch-all proxy, and in
HAProxy after the rate-limit deny so a flood cannot be amplified into
redirects.

Prefer fixing the app to serve something useful at its root; this exists
so an app that cannot is still openable.

### `routing.stripPrefix`

```jsonc
"routing": {
  "default_upstream": "vibe-auth:8080",
  "stripPrefix": false
}
```

Default `true`: in path-mounted modes Caddy strips `/<prefix>` so the
app sees `/api/...` and serves itself at its own root. Set `false` for
an app that mounts itself **under** the prefix (it reads the prefix from
an env var and serves `/<prefix>/...`), so the upstream receives the path
unchanged. vibe-auth is the case: the broker serves `/vibe-auth/setup`
and `/vibe-auth/admin` from `VIBE_AUTH_BASE_PATH`. Ignored in
subdomain-per-app mode (root-served, no prefix).

### `routing.clientIpHeader` and `routing.logRedact`

```jsonc
"routing": {
  "default_upstream": "vibe-files-portal:3101",
  "clientIpHeader":   "CF-Connecting-IP",
  "logRedact": { "query": ["name", "note"], "headers": ["X-Vibe-Name", "X-Vibe-Note"] }
}
```

`clientIpHeader` applies to the app's **root-served** vhost only (`render_vhost`).

`clientIpHeader` names the header the app reads the visitor's address from
(for per-address sign-in limits). Caddy overwrites it with the connecting
address, so a client cannot choose it. With the Cloudflare Tunnel on,
requests from vibe_net (the `vibe-cloudflared` connector) keep the header
Cloudflare set. The renderer reads vibe_net's subnet from docker and falls
back to Docker's default pool `172.16.0.0/12`, with a warning. An app that
declares it must have **no** `emergencyPort`, because HAProxy proxies
straight to the app and would pass a client's own header through. A test
enforces this, and such an app is reachable in domain mode only.

`routing.tunnelClientAddress: true` is the other way to give an app its
visitors' addresses, for one that reads `X-Forwarded-For` and trusts exactly
**two** hops (Vibe 1099: Express `trust proxy` 2). Behind the tunnel, Caddy
normally replaces `X-Forwarded-For` with the connector's address, so every
visitor looks the same. With this set, a request from vibe_net keeps the list
Cloudflare wrote, and Caddy adds the connector to the end. A visitor can put
an address of their own at the front of the list, so never set it for an app
that trusts every hop or reads the first entry. Other clients cannot choose
the header: Caddy still replaces it, and it drops the one sent from vibe_net's
gateway (docker's port proxy). `X-Forwarded-Host` and `-Proto` are always
Caddy's own. It works with an
`emergencyPort`: HAProxy drops the client's `X-Forwarded-For` and writes the
connecting address. If the renderer cannot read
vibe_net from docker, it warns and leaves the setting off.

Every site's access log already keeps only the path of a URL: the query
and fragment of the request URI, the `Referer` and the `Location` response
header become `?[REDACTED]` / `#[REDACTED]` (OIDC codes, magic-link
tokens, the SSO hand-off's `#sso_token=`), on all vhosts and for all apps,
with no manifest key. `logRedact.headers` adds request headers to delete
from the app's vhost logs (its root-served vhost, its extra subdomains,
the shared single-host vhost, and the global log that carries error
lines), for values that carry client data or credentials (file names,
Payroll's kiosk tokens). `logRedact.query` is still accepted but has no effect: the
whole query is already dropped, and Caddy takes one filter per field.

### `routing.consoleKey`

```jsonc
"routing": {
  "default_upstream": "vibe-backup:4000",
  "consoleKey": "VIBE_BACKUP_CONSOLE_KEY"
}
```

For a console-proxied app (`userFacing: false`, no `subdomains[]`), whose only
door is the console's login. Every container on `vibe_net` can still reach it
directly. This names the app's env var that holds a key. The console sends its
value as `X-Vibe-Console-Key` with every request, and the app refuses requests
without it (all but its health check). Declare the variable in `env` with
`"from": "generated:hex32"`. While the app's env file has no value, the console
sends nothing, so an install from before the key works as it did.

### `summaryReader` (top level)

`"summaryReader": "LINK_APPLIANCE_KEY"` lets an app read
`GET http://vibe-console:3009/api/qms-summary` with `Authorization: Bearer <key>`.
It names the app's own env var that holds the key, declared with
`"from": "generated:hex32"`. The answer holds counts, dates, yes or no, and
names from fixed lists (`console/lib/qms-summary.js`). The port serves nothing
else and is on `vibe_net` only. If one fact cannot be read the answer is a 503,
never a guess. Vibe QMS is the one reader, and its
`docs/wisp/OTHER-APPS.md` holds the form of the answer.

### `routing.logSkip`

```jsonc
"routing": {
  "default_upstream": "vibe-qms:8250",
  "logSkip": { "paths": ["/api/concerns"] }
}
```

For a request that no log may tie to a visitor (Vibe QMS lets staff report a
concern without being identified). Each entry is a Caddy path matcher. On the
app's **root-served** vhost those requests are left out of the access log.
Handler errors (a 502 while the app restarts) are written regardless of that,
so all of this vhost's error lines go to a separate logger that drops the
visitor's address, the headers and the path, and keeps the status and the
cause. Path-mounted modes share one log between apps, so the setting does
nothing there: an app that depends on it should be reachable in domain mode
only.

### `routing.mounts`

```jsonc
"routing": {
  "default_upstream": "vibe-auth:8080",
  "mounts": [
    { "path": "/auth", "upstream": "vibe-auth-authentik-server:9000" }
  ]
}
```

An absolute path the app owns at the **host** level, proxied **without**
prefix stripping — for an upstream that serves itself under that path
(authentik with `AUTHENTIK_WEB__PATH=/auth/`). Emitted as a top-level
`handle /auth/*` in every path-mounted mode (LAN, Tailscale, single-host
domain) and as a handle inside the app's own vhost in subdomain-per-app
mode, so `<host>/auth/...` works identically everywhere. Paths must be
unique across enabled apps; the renderer refuses a collision.

---

## `provides` / `requires` (Vibe Auth)

```jsonc
"provides": ["identity"]          // vibe-auth only
"requires": ["identity"]          // any product that embeds @kisaesdevlab/vibe-auth
```

`requires` is **soft**: it only orders install/boot so the provider comes
up first. A product installs and runs on local sign-in when no provider
is enabled (Vibe Auth D11). Contrast `requiredApps`, which refuses the
enable.

## `sso` (Vibe Auth integration contract)

```jsonc
"sso": {
  "capable":          true,
  "redirectPaths":    ["/auth/oidc/callback"],
  "logoutPaths":      ["/auth/oidc/backchannel"],
  "publicPaths":      ["/api/v1/health", "/api/v1/ping", "/mcp/*"],
  "edgeGate":         false,
  "internalUrl":      "http://vibe-tb-server:3001",
  "breakglassService": "vibe-tb-server",
  "breakglassCommand": ["npx", "vibe-auth", "breakglass", "ensure", "--json"],
  "breakglassIdentifier":    "vibe-breakglass@vibe-1099.local",   // optional
  "breakglassProvided":      true,                                // optional; false = none by design
  "breakglassStatusCommand": ["node", "dist/auth/breakglass-status.js"], // optional
  "recreate":                ["vibe-tb-server"],                  // optional
  "minBroker":               "1.0.4",                             // optional
  "authViaDefaultUpstream":  false                                // optional
}
```

`authViaDefaultUpstream: true` says the product's OWN web tier proxies the
engine routes (`/auth/oidc/*`, `/auth/status`, `/auth/settings*`, `/auth/me`)
to its api tier inside the image, so the appliance adds no `/auth/*` matcher
even though `sso.internalUrl` names a different service than
`routing.default_upstream`. `vibe-time-billing` is the case it exists for: it
serves `/auth/login`, `/auth/verify` and `/auth/reset-password` from its own
SPA, so a blanket `/auth/*` matcher would break those pages. Set it only when
the image really does that proxying — without it and without a matcher, the
OIDC callback lands on the SPA and sign-in fails.

A third layout exists for a product whose SPA owns some `/auth/*` pages but
whose image does NOT proxy the engine routes itself: route the engine's paths
to the api tier **one matcher at a time** — `/auth/oidc/*`, `/auth/status`,
`/auth/me`, `/auth/settings`, `/auth/settings/*` — and leave the SPA's own
pages (`/auth/magic`, `/auth/reset`, …) on the default upstream.
`vibe-payroll` does this. The rules the manifest test enforces for it: every
`sso.redirectPaths` / `logoutPaths` entry AND each engine route above is
covered by some matcher; every matcher under `/auth` names the same upstream;
and that upstream is the one `sso.internalUrl` names. `lib/identity.sh`
resolves the auth tier from `sso.internalUrl` first, then from the first
matcher under `/auth` (the path itself or a sub-path), then from
`routing.default_upstream` — so matcher order never matters. Document the
reason in the manifest's top-level `_doc`: `routing` and `sso` are closed
objects in the schema and take no `_doc` of their own.

When `vibe-auth` is enabled, `lib/identity.sh register <slug>` (run by
`enable-app.sh` and by the console's Identity panel) registers the product
with the broker, writes the returned `VIBE_OIDC_*` block into
`/opt/vibe/env/<slug>.env`, recreates the product and provisions its
`vibe-breakglass` local admin (password stored once as
`VIBE_BREAKGLASS_PASSWORD_<SLUG>` in `vibe-auth.env` and printed to
CREDENTIALS.txt). `VIBE_AUTH_MODE` is **never** written by registration —
the firm flips `local → both → oidc_only` from the Identity panel
(`identity.sh mode`). `edgeGate` adds Caddy `forward_auth` in front of the
whole app (D10, off by default); `publicPaths` bypass it.

**The appliance manages sign-in; it does not trust strings in env files.**

- **Break-glass is verified, not assumed.** A stored password proves
  nothing: the account lives in the product's database and the two drift
  apart after a database restore, a rollback, or an admin disabling the
  account in the product. `identity.sh breakglass-status <slug>` asks the
  product (`breakglassCommand` with `ensure` swapped for `status`, plus
  `breakglassStatusCommand` when the product has rules of its own, such as
  Vibe 1040's mandatory second factor) and pipes the stored password to
  `… verify` on stdin (package ≥ 1.0.6) to confirm it still signs in. The
  panel's pill, `vibe identity status <slug>` (its `breakglassCheck`; the
  console passes `--no-verify` and loads the same answer lazily) and the
  `oidc_only` switch use that answer. Its `state` is `verified` (the product
  confirmed the stored password signs in), `unverified` (ready, but the
  password could not be checked: a product on an older package, an adapter
  without `verifyLocalPassword`, or a verify command that did not answer —
  `oidc_only` is still allowed then, with a warning in `identity mode`, the
  console's confirm dialog and the pill — owner 2026-12-06), `not_ready`, or
  `not_provided` (both refuse `oidc_only`).
- **Re-checked after a restore.** A product already in `oidc_only` never
  passes the mode guard again, so `identity.sh recheck-breakglass [slug]
  [reason]` re-tests every product in `oidc_only` after each database
  restore the appliance performs: `update.sh <slug> --rollback --with-db`,
  the automatic restore after a failed update, and a standby promote
  (`standby-host.sh place`). Anything not `verified` gets a red alert
  (`breakglass-alerts`; `breakglassAlert` in `identity status`; the Single
  sign-on panel) and an error in the log. **The mode is never changed.** The
  alert clears when a later check is `verified` or the product leaves
  `oidc_only`. Vibe Backup restores run inside its own sidecar with no
  appliance hook; run `sudo vibe identity recheck-breakglass` after one.
- **`breakglassProvided: false`** says the product has no break-glass account
  by design (Vibe MyBooks keeps its own sign-in as the backup to single
  sign-on). Nothing is provisioned, rotated or exec'd for it; it is reported
  as "not provided", never as a failure; and `oidc_only` stays refused,
  because nobody could get in if single sign-on went down.
- **`breakglassIdentifier`** is what the operator types at `/login/local`.
  Default `vibe-breakglass`. A product that validates the login field as an
  email names its full address (a dotted domain, never `@localhost`). It is
  printed in the break-glass banner, in CREDENTIALS.txt and on the panel.
- **`recreate`** lists the compose services that read the identity settings,
  normally just the tier serving `/auth/*`. Register, rotate, mode, disable
  and rebase recreate only those. Without it, every overlay service except
  one-shots (`restart: "no"`) is recreated: a secret rotation must not re-run
  a migration container or wipe a volume an init one-shot repopulates.
- **`minBroker`** is the lowest vibe-auth version the product can register
  against (the appliance-wide floor is 1.0.2). Use 1.0.4 for any product
  that requires MFA at the identity provider.
- **Declaring `sso.capable` is a statement about the release, not the running
  image.** First registration therefore probes `GET /auth/status` on the api
  tier and refuses, before writing anything, when the image has no Vibe Auth
  support yet.
- **Who may sign in.** `identity.sh access <slug> [open|restricted]
  [everyone|none]` (broker ≥ 1.0.5) restricts single sign-on for a product
  to the people ticked in Vibe Auth → Users plus `vibe-admin`. Enforced by
  the identity provider: no env change, no recreate. In `both` mode a local
  product password still works; `oidc_only` makes the restriction complete.
- **The sign-in mode and the registration block belong to the panel.**
  `VIBE_AUTH_MODE` and the broker-written `VIBE_OIDC_*` keys keep their
  existing value across every env re-render, whatever a template says.
- **Address changes.** In LAN mode a DHCP move leaves every registered
  redirect URI on the old address. `identity.sh address-drift` detects it
  (the panel shows a banner); `reapply-address` re-renders and re-registers
  vibe-auth and each registered product at the current address.
- **Tailscale mode** is refused for registration for now: app origins render
  as `http://<ip>` there while browsers use the https tailnet name, so every
  sign-in would fail on a redirect mismatch.
- Updating the identity provider warns, by name, which `oidc_only` products
  will be reachable only through break-glass while it restarts.

An sso-capable product's env template must render `ALLOWED_ORIGIN`
(`identity.sh` derives the registered base URL from it); the manifest tests
check this.

---

## `env`

```jsonc
"env": {
  "required": [
    { "name": "JWT_SECRET",      "from": "shared:JWT_SECRET" },
    { "name": "ENCRYPTION_KEY",  "from": "shared:ENCRYPTION_KEY" },
    { "name": "ALLOWED_ORIGIN",  "from": "subdomain-url" },
    { "name": "DATABASE_URL",    "from": "database-url" },
    { "name": "REDIS_URL",       "from": "redis-url" }
  ],
  "optional": [
    { "name": "ANTHROPIC_API_KEY", "secret": true,
      "doc":  "Claude API key for AI features. Set via env-templates/per-app/<slug>.env override or sudo nano /opt/vibe/env/<slug>.env." }
  ]
}
```

`from` values the appliance recognises:

| Value                         | Meaning                                                  |
|-------------------------------|----------------------------------------------------------|
| `shared:<KEY>`                | Pull the value from `/opt/vibe/env/shared.env`           |
| `appliance:<KEY>`             | Pull the value from `/opt/vibe/env/appliance.env` (Tier 1 inline-editable settings; see `ui` below) |
| `generated:hex32`             | Generate a fresh 64-char hex value once, then preserve   |
| `generated:hex16`             | Same, 32-char hex                                        |
| `generated:base64-32bytes`    | Generate 32 random bytes as base64 once, then preserve   |
| `app:<slug>:<KEY>`            | Copy the value from that app's `/opt/vibe/env/<slug>.env`, for calling it |
| `subdomain-url`               | `https://<slug-subdomain>.<domain>` (or LAN equivalent)  |
| `database-url`                | `postgresql://<user>:<pass>@postgres:5432/<dbname>`      |
| `redis-url`                   | `redis://:<password>@redis:6379/<db_index>`              |
| `static:<value>`              | Literal value from the manifest                          |

Optional entries are exposed in the admin "Env files" panel so the
operator knows what they can set, without surfacing them as required.

**`generated:*` and `app:*` are the two `from` values the renderer acts on.**
Everything else in the table above is descriptive metadata: `_render_app_env`
does literal `@MARKER@` substitution against the env template, so a
`shared:JWT_SECRET` entry documents where `@JWT_SECRET@` comes from but
does not cause anything. A `generated:<shape>` entry does: the renderer
fills `@<NAME>@` with a value it creates on first enable and then
**preserves verbatim** by reading it back out of the existing env file on
every later render.

That preservation is the point, not an optimisation. These are the values
that key material derives from — Vibe-1040's `TIN_HASH_SALT` salts the
client join key and its `STORAGE_ENCRYPTION_KEY` unwraps every stored page
image — and regenerating one during a routine re-enable would silently
orphan every record already written under it. If you add a shape, add it
to the `case` in `_render_app_env` and keep the same read-first contract.

An `app:<slug>:<KEY>` entry fills `@<NAME>@` with the other app's value. It
is copied on every render and never preserved, because the other app's file is
where the key is made. While that app is off the value is blank, so nothing
fails, and `vibe doctor` says when a copy is missing or out of date.

A few older markers (`MASTER_KEY`, `ROUTER_ADMIN_PASSWORD`,
`VIBE1099_ADMIN_PASSWORD`) are still filled by hand-written blocks in the
renderer that predate this. They keep working and they win for the names
they own; new apps should use `generated:` and add no code.

---

## `env[].ui` — Settings page surface (Phase 8.5)

Each env entry can declare a `ui` block that promotes it onto the admin
Settings page as an inline-editable form field. Absence of `ui` means
the env var is **Tier 3** — appliance-internal, not surfaced. See
`docs/addenda/admin-config-surface.md` for the full design.

```jsonc
"ui": {
  "tier":        1,                                  // 1 = inline-editable; 2 = read-only with rotation hint; 3 = not surfaced (default)
  "category":    "AI",                               // Settings page tab. Required for tier 1.
  "label":       "Anthropic API key",
  "helpText":    "Powers AI features across enabled apps.",
  "input":       "password",                         // form widget; see schema for full enum
  "appliance":   "both",                             // shared = lives in appliance.env; per-app = vibe-<slug>.env (default); both = appliance default + per-app override
  "restartRequired": true,                           // default true; false = SIGHUP-only (forward-compat)
  "validate":    "anthropic-api-key",                // server-side validator
  "testEndpoint": "/api/v1/admin/test/anthropic",    // POSTs current form values; never persists
  "dependsOnFields": ["EMAIL_PROVIDER"],             // optional, for client-side conditional render
  "showIf":      { "EMAIL_PROVIDER": "resend" },     // hide field unless predicate matches
  "postSaveJob": "corpus-sync",                      // optional background job after save
  "healthCheckTimeout": 180,                         // override the default 90s post-restart window
  "disabledImpacts": ["client-portal-in-vibe-connect"]  // strings naming features that break if this setting is disabled; surface as confirm dialog
}
```

`category` values: `Network`, `Email & SMS`, `Backup`, `AI`,
`Time & Logging`, `System`, `Application`, `Compliance`.

`input` values: `text`, `password`, `textarea`, `number`, `toggle`,
`dropdown`, `multi-select`, `time-zone`, `state-codes`, `password-change-flow`.

`appliance` values:
- `shared` — value lives in `/opt/vibe/env/appliance.env`. Cascades to every app whose manifest references this key (via `from: "appliance:<KEY>"`). One source of truth, no per-app override.
- `per-app` — value lives in `/opt/vibe/env/vibe-<slug>.env`. Default for fields without `appliance` set.
- `both` — declared at appliance level (default) AND per-app (override). Settings page renders "(inherited)" / "(overridden)" badges per addendum §4.4.

The Settings page reads/writes through `lib/settings-save.sh` with atomic
write + restart + rollback (Phase 8.5 Workstream C). Test buttons are
gated behind admin basic auth and rate-limited 10 req/min/endpoint.

### Settings before the first Enable, and `requiredBeforeEnable`

A per-app field can be saved before the app has ever been enabled. The
save starts `/opt/vibe/env/<slug>.env` (mode 600) holding just the saved
keys, and the first Enable renders the rest from the template and keeps
them (`_merge_env_render`: a Tier-1 per-app key keeps a saved non-empty
value). This works only for a slug with an appliance manifest. If a later
step of the same save rolls back, the file is removed again. Saving a
never-enabled or disabled app's subdomain does not enable it: the routing
reconcile re-enables enabled apps only, and the next Enable uses the new
name.

`"requiredBeforeEnable": true` marks a value the app cannot start without.
Enable's pre-flight (`lib/enable-app.sh`, step 8b) checks it against what
the app would start with: the dry-run render (template plus saved
values), then `appliance.env` for a `shared` / `both` field. While it is
empty, Enable refuses before any image pull or container start and names
the field and where to fill it in. A field its `showIf` / `hideIf` hides
is not required. Use it for settings whose absence makes the app exit at
boot (Vibe Portal's `SMTP_HOST` and `EMAIL_FROM`), not for settings an app
only needs later. `validate: "non-empty"` is separate: it governs what a
save accepts, not whether Enable may start.

---

## `adminActions`

Fixed commands the console may run inside one of the app's running
containers, each behind a button in an **Actions** section of Settings →
Apps → *app*. This is rule 4's click-to-execute: the operator picks from
this list and fills in the declared parameters, and nothing else reaches
the command line. Use it for routine operations an app ships as a CLI
inside its image. It is not for secret rotation, env edits or anything
that grants extra rights; those stay copy-paste.

```jsonc
"adminActions": [
  {
    "id":       "reset-staff",                       // ^[a-z][a-z0-9-]{1,39}$, unique per app
    "label":    "Reset a staff member's sign-in",    // button text and heading
    "helpText": "…",                                 // what it does, in the operator's words
    "service":  "vibe-files-portal",                 // container_name from apps/<slug>.yml
    "command":  ["node_modules/.bin/tsx", "src/scripts/staff-setup.ts", "reset", "{email}"],
    "params":   [ { "name": "email", "label": "Staff member's email", "placeholder": "name@yourfirm.com", "validate": "email" } ],
    "output":   "secret",                            // "text" (default) or "secret"
    "confirm":  "Reset this staff member's sign-in? …",  // optional question before running
    "timeoutSeconds": 60                             // 5..300, default 60
  }
]
```

- **How it runs.** The console runs `docker exec <service> <command…>`
  with no shell and no TTY. The button is disabled while the container
  isn't running. The run holds the app's lock, so it can't overlap an
  Enable, Update or Disable of the same app, and it is refused during
  appliance-wide operations. The route accepts JSON requests only, so a
  cross-site form cannot trigger an action. On timeout the console stops
  waiting, but `docker exec` does not stop the command inside the
  container. The operator is therefore told it may still have completed,
  and to run it again for a fresh result.
- **Parameters.** A command element that is exactly `"{name}"` is replaced
  by that parameter's value, as one argv element. A placeholder inside a
  longer string is a declaration error and is never expanded. Every
  parameter is required and is checked by its `validate` rule: `email`,
  `url`, `non-empty` or `regex:…`. It is limited to 254 characters and
  may not contain a line break or start with `-`, so the program cannot
  read it as an option. A request carrying an undeclared parameter is
  refused.
- **Output.** With `text`, stdout is shown on success and stderr on failure
  (the app's own plain-words reason). When the image lacks the command
  (an app older than the action), the operator sees "this version of the
  app does not have this command yet" instead of a stack trace. That
  covers exit 126/127 (no such program) and Node's
  a "not found" error naming a script file from the action's own
  `command`, such as Node's `ERR_MODULE_NOT_FOUND` (exit 1). A secret
  output that holds exactly one URL is shown as that URL alone, with any
  other stdout text shown as a note.
  With `secret` (a sign-in or
  reset link), stdout goes to the HTTP response only, with
  `Cache-Control: no-store`. The page shows it once, with a Copy button.
  It is never logged or stored in `state.json`, the audit table or a job
  file. For every action, the console log records the slug, action id
  and exit code only, never parameters or output.
- **Tests.** `tests/console/admin-actions.test.js` checks every shipped
  declaration: each placeholder is declared and used, and each `service`
  is a `container_name` in the app's own overlay.

This field is part of the schema contract `vibe-sentinel-installer`
vendors. It is optional, and a unit that doesn't declare it is unaffected.

---

## `database`

```jsonc
"database": {
  "name":  "vibe_tb_db",   // postgres database name
  "user":  "vibetb"        // postgres role; password generated once, stored in <slug>.env
}
```

Omit for stateless apps. The appliance creates the database and role
idempotently on the shared Postgres instance via `lib/db-bootstrap.sh`;
the role gets only the privileges it needs on its own database.

### `database.appUser` (optional)

`user` **owns** the database, so whatever runs as `user` can undo any
REVOKE or trigger on its tables. An app that must not be able to change its
own records (signed statements, an audit trail) declares a second role:

```jsonc
"database": { "name": "vibe_qms", "user": "vibeqms", "appUser": "vibeqms_app" }
```

The appliance creates `appUser` with permission to connect and nothing else,
and re-applies that on every enable. The database itself starts empty, without
the extensions and open schemas the ParadeDB image adds to every other app's,
so an app that also needs an extension creates it in its own migration (only
one its owner role may create, such as `vector`). The app does the rest:

- Its env template carries both `DATABASE_URL=@DATABASE_URL@` (the owner) and
  `APP_DATABASE_URL=@APP_DATABASE_URL@` (the restricted role).
- Its migrations run as the owner and grant `appUser` what it needs, table by
  table. A one-shot service in the overlay is the usual place (see
  `apps/vibe-1040.yml`), and `migrations.command` runs the same program.
- Its overlay sets `DATABASE_URL: ""` on every long-running service, because
  both URLs are in the one env file, and does not load `shared.env` there,
  because that holds the superuser's password.

`appUser` must differ from `user` and be unique across manifests. It limits
the app, not the host: root on the box, or any container that loads
`shared.env`, still has the superuser.

---

## `firstLogin`

```jsonc
"firstLogin": {
  "type":     "default-credentials-forced-reset",
  "username": "admin",
  "password": "admin1234",
  "url":      "/login",
  "note":     "Optional free-text override for the card's caveat line."
}
```

Surfaced in the admin "First Login Info" tab so a fresh customer knows
what to type. The console marks credentials as `still-default` /
`changed` (or `setup pending` / `set up` for wizard apps) based on
whether `state.apps.<slug>.first_login_completed` has been set (apps
can flip this flag via a webhook or by their own check).

`type` values (verified against upstream sources before declaring):

| Value                                 | Meaning                                                                                  |
|---------------------------------------|------------------------------------------------------------------------------------------|
| `default-credentials-forced-reset`    | App ships seed user. Operator logs in once with the displayed creds, then app forces rotation. Required fields: `username`, `password`, `url`. |
| `default-credentials-passive`         | App ships seed user with NO forced rotation — operator is responsible for changing the password. Required fields: `username`, `password`, `url`. |
| `setup-wizard`                        | No baked-in user. Operator visits `url` to run a first-run wizard that creates the account. Username/password fields ignored; the card shows "(set during setup)" instead. |
| `no-auth`                             | Internal service — no user model, no login. The appliance and other apps reach it server-to-server. Card hides credential rows entirely. |
| `none`                                | Legacy: app handles its own onboarding. Prefer `setup-wizard` or `no-auth` for new manifests so the card UI can render appropriately. |

**Verifying against upstream**: don't assert defaults from convention.
Look at the actual upstream source — seed scripts (`db/seeds/*.{js,ts}`,
`*/seeds.sql`), migrations that `INSERT INTO users`, and the README.
If the upstream uses a setup wizard, declare `setup-wizard`. If the
upstream's seed only runs in dev (e.g. `yarn db:seed` not part of the
container entrypoint), the appliance's container won't have the user
either — declare `setup-wizard` and use the `note` field to call out
that the dev-seed user does NOT exist in appliance mode.

---

## `health`

A path on the app that returns 200 **only** when the app is fully
ready: dependencies up, DB migrated, caches warm. Critical for the
toggle flow — the appliance polls this with a 60-second timeout before
declaring an enable successful.

A foreign runtime may declare a **script** instead:

```jsonc
"health": { "script": "healthcheck.sh" }
```

The path is relative to the unit's own directory in its installer's checkout,
and exit 0 means healthy. Sentinel modules use this because several of them have
no HTTP surface to probe at all, and because a probe of Uptime Kuma has to
assert the pinned build is the one running — not merely that something answered.

An appliance app must use the path form: nothing on the appliance path runs a
script from another installer's checkout, and both `doctor.sh` and
`lib/enable-app.sh` read this field as a string. A test enforces the split.

---

## `migrations`

```jsonc
"migrations": {
  "command":     ["node", "dist/migrate.js"],   // run inside the app's server image
  "autoEnvVar":  "MIGRATIONS_AUTO"              // env var the app uses to gate auto-migrate-at-boot
}
```

The appliance always sets `<autoEnvVar>=false` and runs the migration
command explicitly during enable / update. Auto-migrate-in-prod is how
silent breakage happens at the worst possible moment (April 14, 11pm).

---

## `seed`

```jsonc
"seed": {
  "command":     ["node", "dist/seed.js"],          // run inside the server container
  "description": "Inserts the default admin user."  // surfaced in enable-app logs
}
```

Optional. For apps that ship their admin-user seed as a separate
invocation from migrations (Vibe-TB does this — `node dist/migrate.js`
creates the schema, `node dist/seed.js` inserts the admin row). Without
this step the app starts with an empty users table and the operator
gets "invalid credentials" trying the password the First-login info
card displays.

The appliance runs this exactly once after `_wait_for_app_health`
returns. Subsequent enables check `state.apps.<slug>.seeded` and skip
when set. To force a re-seed (e.g. after wiping the per-app DB),
remove that key from `state.json` and re-enable, OR run the command
manually via `docker exec`.

Failure semantics: a non-zero exit from the seed command produces a
WARN, not a FAIL. The app stays running and the rest of the enable
completes. The operator gets a hint in the logs telling them how to
re-run the seed by hand.

---

## Validation

Manifests are validated against `console/manifest.schema.json` at:

1. Console startup — invalid manifests are logged and skipped.
2. Enable-time — the toggle endpoint returns 400 if the manifest fails validation.
3. CI for each upstream Vibe app repo (Phase 5+).

---

## Versioning

`schemaVersion` is an integer and must be present. v1 is the only
released version. Breaking changes bump the integer; the appliance will
support both N and N-1 for one release cycle to give upstream apps time
to migrate.
