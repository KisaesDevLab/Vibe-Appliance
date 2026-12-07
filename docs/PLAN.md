# Vibe Appliance — Deployment Plan v1

A meta-installer for Kurt's Vibe products that runs on Ubuntu 24.04 LTS (DigitalOcean droplet or bare metal/VM, equally), composes existing Vibe apps without forking them, and is built first for **novice-safe failure recovery**, second for the happy path.

---

## 0. Design philosophy

Five rules that govern every decision below. If a future change violates one of these, push back on the change, not the rule.

1. **Recoverability over polish.** Past attempts failed on cascading novice failures. Therefore: idempotent scripts, fail-fast pre-flight, structured logs, a doctor command, and recovery hints in every error message. The happy path is the easy half.
2. **Additive, never replacing.** Each Vibe app's standalone install (`scripts/install.sh`, its own compose) keeps working unchanged. The appliance composes the same GHCR images those apps already publish. Standalone and appliance are two harnesses around one set of images.
3. **Manifest-driven, not hardcoded.** The appliance does not contain per-app knowledge in code. Per-app data lives in each app's `.appliance/manifest.json`.
4. **Click-to-execute for routine, copy-paste for surgical.** Toggle/start/stop/update apps → click. Edit env, rotate secrets, force-recreate volumes → copy-paste so the human sees what's happening.
5. **State is reversible.** Every install action has an explicit reverse. Re-running bootstrap from any partial-failure state recovers cleanly.

---

## 1. Repo layout

A single new repo: `KisaesDevLab/Vibe-Appliance`.

```
Vibe-Appliance/
├── README.md
├── bootstrap.sh                 # one-line installer entry point
├── doctor.sh                    # diagnostics; called by bootstrap and console
├── update.sh                    # update orchestrator (deliberate, not automatic)
├── uninstall.sh                 # reversible teardown
├── docker-compose.yml           # core: Caddy, Postgres, Redis, Console
├── apps/
│   ├── vibe-tb.yml              # per-app compose overlay (uses GHCR images)
│   ├── vibe-mybooks.yml
│   ├── vibe-tax-research.yml
│   ├── vibe-payroll.yml
│   ├── vibe-calculators.yml
│   ├── vibe-tx-converter.yml
│   ├── vibe-1099.yml
│   ├── vibe-1040.yml            # api + worker + python sidecar + migrate one-shot
│   ├── vibe-ai-router.yml       # two services from one image (ROUTER_ROLE)
│   └── vibe-printer.yml         # single container; own SQLite, no shared PG/Redis
├── lib/
│   ├── vibe_hosts.py            # the ONE hostname resolver (module + CLI):
│   │                            # tag, per-host labels, apex ownership
│   ├── cf_guard.py              # read-only ownership checks for the
│   │                            # Cloudflare Tunnel provisioner
│   └── sentinel-module.sh       # lifecycle for runtime:"sentinel" units;
│                                # delegates to vibe-sentinel-installer
├── caddy/
│   ├── Caddyfile.tmpl           # rendered by bootstrap from CONFIG_MODE
│   └── snippets/
│       ├── domain.conf
│       ├── lan.conf
│       └── tailscale.conf
├── console/
│   ├── Dockerfile
│   ├── server.js                # tiny Node/Express; SQLite for state
│   ├── manifest.schema.json
│   └── ui/                      # static landing + admin pages
├── env-templates/
│   ├── shared.env.tmpl
│   └── per-app/                 # one .env.tmpl per Vibe app
├── duplicati/
│   └── backup-config.json       # default sources; destination unconfigured
└── infra/
    ├── tailscale-up.sh
    ├── portainer-up.sh
    ├── cockpit-install.sh
    └── duplicati-up.sh
```

`/opt/vibe/` on the host is the runtime layout:

```
/opt/vibe/
├── appliance/                   # cloned from this repo
├── data/                        # everything backupable lives here
│   ├── postgres/
│   ├── redis/
│   ├── caddy/
│   ├── console.sqlite
│   ├── emergency-proxy/         # haproxy.cfg + 503.http (Phase 8.5 W-D)
│   ├── env-history/             # timestamped env snapshots from settings saves (Phase 8.5 W-C)
│   └── apps/<app-slug>/         # uploads, backups, app-specific volumes
├── env/
│   ├── shared.env               # crypto material (POSTGRES_PASSWORD, JWT, etc.)
│   ├── appliance.env            # Tier 1 inline-editable settings (Phase 8.5 W-C)
│   └── <app-slug>.env           # generated from templates
├── state.json                   # current desired/actual state
├── CREDENTIALS.txt              # generated on first boot, mode 600
├── SUPPORT.md                   # operator hint, dropped by --with-claude-code (Phase 8.5 W-B)
└── logs/                        # all bootstrap/doctor/update logs
```

This separation matters: a future migration to a new host is `tar -czf vibe-data.tgz /opt/vibe/data /opt/vibe/env` plus a fresh `bootstrap.sh` on the new host.

---

## 1a. Private app images (GitHub access)

*Added 2026-10-01; the plan previously treated private images as out of scope.*

App images on `ghcr.io/kisaesdevlab` may be private. The vendor issues each customer one read-only GitHub token (a classic personal access token with only `read:packages`, ideally on a per-customer machine account); revoking it is the licence switch. The operator pastes it in **Configuration → System → GitHub access**.

- **Storage.** `lib/registry-auth.sh` writes it to a Docker client config, `/opt/vibe/docker/config.json` (directory 700, file 600). It is deliberately not in `/opt/vibe/env/*.env`, which every app container loads, and not in `state.json` (only the GitHub login and save time are), a log line, argv or an API response. `/opt/vibe/docker` is outside the Duplicati sources, so a restored appliance needs the token entered again.
- **Use.** Docker reads registry credentials on the CLI side. `registry_auth_env` (in `lib/compose-files.sh`, so every compose call gets it, and called by `enable_app` and `update.sh`) exports `DOCKER_CONFIG=/opt/vibe/docker` when the file exists. That covers pulls run inside the console container and on the host (bootstrap, `vibe`). With no token saved nothing changes.
- **Verification.** `lib/ghcr_access.py` asks GitHub whether the token is valid and carries `read:packages`, then checks every `image.server` / `image.client` / `image.extras[]` the manifests name on ghcr.io: public, private-and-pullable, needs a token, or not available to this token. GHCR answers "does not exist" and "not yours" alike, so the last two also cover an unpublished image. The console refuses to save a rejected token. The same report drives the app-card badges (replacing the anonymous "image not published" probe), `update.sh`'s digest check, and `doctor.sh`.
- **Rule 4.** Entering the token is the same documented exception as the Cloudflare and Tailscale tokens: the browser chooses an action, a fixed script in the repo runs it; nothing the browser sends becomes shell.
- **Scope.** Images only. This repo stays public so the one-line installer and self-update need no credential.

## 2. Bootstrap flow

`bootstrap.sh` is the single entry. The intended invocation is one line:

```
curl -fsSL https://install.kisaes.com/vibe.sh | sudo bash
```

…optionally with flags:

```
curl -fsSL https://install.kisaes.com/vibe.sh | sudo bash -s -- \
  --mode domain --domain firm.com --email admin@firm.com \
  --tailscale --tailscale-authkey tskey-auth-...
```

It runs eight phases. Each phase is idempotent, prints a `[PHASE 3/8] …` banner, ends with a health check, writes its result to `/opt/vibe/state.json`. If a phase fails, the script exits non-zero with a recovery hint and a log path. Re-running picks up at the first incomplete phase.

| # | Phase | What it does | Fail recovery |
|---|---|---|---|
| 1 | Pre-flight | OS, RAM, disk, ports 80/443 free, hostname set, DNS works, can reach `ghcr.io` and `letsencrypt.org` | Print specific failure + fix command, exit |
| 2 | Install Docker | apt install docker-ce + compose plugin, skip if present and version ≥ 24 | Common cause: existing Docker from snap. Print remove-snap-docker command |
| 3 | Install Tailscale | optional; apt install + `tailscale up` with authkey | Auth failure: print URL to generate new authkey |
| 4 | Generate secrets | random 32-hex for each `JWT_SECRET`, `ENCRYPTION_KEY`, `DB_PASSWORD`, console admin pw; idempotent — won't overwrite existing `/opt/vibe/env/*.env` | If env files corrupt, print `--reset-env` flag |
| 5 | Pull images | `docker compose pull` for core; per-app pulls deferred to first toggle-on | Network: retry 3× with backoff. Auth: core images are public. Private app images are pulled with the GitHub token saved in the console (§1a) |
| 6 | Render Caddyfile | template + CONFIG_MODE → `/opt/vibe/data/caddy/Caddyfile` | Validation runs; if invalid, restore previous and exit |
| 7 | Bring up core | Caddy + Postgres + Redis + Console; wait until Console `/health` responds | Per-container failure: `docker compose logs <svc>` printed, exit |
| 8 | Print credentials | Cat `/opt/vibe/CREDENTIALS.txt`; print URLs for landing, admin, optional Tailscale URL | n/a |

**The pre-flight phase is where most novice installs would die today.** Examples of what it catches:

- Port 80 or 443 already bound (Apache, Nginx, Plesk, an old install) — error message tells them how to find what's bound and a one-liner to disable it
- Hostname is `localhost` (DO defaults aren't always sane) — tells them to `hostnamectl set-hostname …`
- Docker exists but is the snap version — tells them snap docker is broken for this use case and how to remove
- Disk has < 20 GB free — tells them the minimum and what's eating space
- Outbound HTTPS to `ghcr.io` blocked — tells them to check their DO firewall or VPC egress

**The single greatest leverage point** in this plan is making pre-flight ruthless. Most failures happen because something on the host was unexpected and the install script didn't notice until step 5 when a misleading error rolled out.

---

## 2a. Release channel (where appliance code comes from)

*Added 2026-11-22. Reality changed: the source repo is going private, and every box used to `git clone`/`git fetch` it anonymously, for install, self-update, the standby's version sync and the Sentinel installer.*

Customer boxes get appliance code from a public **release channel**: GitHub Releases on `KisaesDevLab/vibe-appliance-releases`. That repo holds only `bootstrap.sh` (for the one-liner), a README and a LICENSE. Each release has fixed asset names, so `…/releases/latest/download/<asset>` always resolves and no GitHub API call (or rate limit) is involved:

| Asset | Contents |
|---|---|
| `vibe-appliance.tar.gz` | `git archive` of one commit minus `export-ignore` paths (build plan, tests, CI), plus `RELEASE`, `RELEASE.files.sha256`, the operator `CLAUDE.md` and `vendor/vibe-sentinel-installer.tar.gz` |
| `vibe-appliance.tar.gz.sha256` | `sha256sum -c` format |
| `release.json` | `RELEASE` plus the tarball's `sha256` |

Built by `tools/release.sh` (wrapping `tools/release-build.py`) from git objects, reproducibly; it prints the publish commands and runs none (see `docs/RELEASING.md`). The appliance version is the top-level `VERSION` file.

On the box (`lib/release-channel.sh`, shared by bootstrap, self-update and standby follow-version):

- `/opt/vibe/appliance/RELEASE` replaces `.git` as the version source; `RELEASE.files.sha256` replaces `git status` as the "hand-edited?" check.
- An update downloads into `appliance.next.tmp`, checks the tarball sha256 and every file, renames to `appliance.next`, copies across every file no release ships (`.env`, `*.override.yml`), then swaps: live → `appliance.prev`, next → live. One `.prev` is kept; `release-channel.sh rollback` swaps it back. `rc_recover` converges a swap interrupted between its two renames.
- `latest` is resolved to a version once per run, and the tarball fetched by that pinned version.
- A box whose tree is still a git checkout converts on its next bootstrap (by hand, from the Update button, or from a standby sync), keeping the checkout at `appliance.git-backup.<ts>`. An unreachable channel leaves it on git with a warning.
- **Git channel** for developer boxes: `bootstrap.sh --channel=git`, persisted as `state.config.appliance_channel`, keeps clone/fetch/rebase. It needs access to the private repo.
- Knobs: `VIBE_APPLIANCE_RELEASE_BASE` (move hosting, e.g. to `install.kisaes.com`, without touching the fleet) and `VIBE_APPLIANCE_VERSION` (pin).
- The standby follows the primary by **release version** (`applianceVersion` next to `applianceCommit` in the console's `/version` and the snapshot manifest). A release-channel standby refuses a bare commit from a primary still on git, telling the admin to update the primary.

Not hidden by going private: the shipped code itself (bash, Python and a Node console built on the box). Every customer box holds readable copies. Going private hides history, issues, CI, tests and the build plan.

Not yet: signed releases. A `.sha256` fetched from the same place as the tarball only catches corruption; signing `release.json` (minisign or cosign) with the public key embedded in `bootstrap.sh` and `self-update.sh` is the planned next step, and must ship before the source repo is made private.

---

## 3. Toggling apps

The console UI (admin section) shows each app from the manifest registry with an on/off toggle. Toggle ON does:

1. Console writes desired state to `/opt/vibe/state.json`.
2. Console invokes `enable-app.sh <slug>`, which:
   a. Runs `docker compose -f docker-compose.yml -f apps/<slug>.yml pull`
   b. Generates the app's `.env` from template (idempotent — preserves existing values)
   c. Creates the app's database in shared Postgres if not present (`CREATE DATABASE …`)
   d. Runs migrations explicitly (with `MIGRATIONS_AUTO=false` set in env — see §8)
   e. Runs `docker compose … up -d` for that app's services
   f. Re-renders Caddyfile with the new vhost block, `caddy reload`
   g. Polls the app's `/health` until 200, with a 60-second timeout
   h. Marks state as `running` or `failed` with reason
3. Console UI refreshes.

Toggle OFF does the same in reverse: stop containers, remove vhost, leave data volumes (data is never destroyed by a toggle). A separate "Remove app data" button in admin handles destructive removal with a confirm.

The Caddyfile re-render + reload pattern is the trick that makes this clean. Every change to enabled-app set is "render template, validate, atomic-replace, reload." Caddy reloads are zero-downtime.

---

## 4. DNS and TLS strategy

Three deployment modes, set by `CONFIG_MODE` at install. **As of 2026-05-12**, domain mode routes every app through a single hostname `${tunnel_subdomain}.${domain}` with path-prefix routing (mirroring LAN); LAN keeps its path-prefix model; Tailscale unchanged. The path prefix is the slug with the redundant leading `vibe-` stripped (`vibe-tb` → `/tb/`, `vibe-tax-research` → `/tax-research/`); the slug stays the internal identifier for state, container names, and env files. Per-app subdomain routing was removed in domain mode because the bundled SPAs (built with a path-shaped base) couldn't serve from a subdomain root without a catch-all 302, and 302 downgrades login POST→GET — see `docs/PHASES.md` (entry dated 2026-05-12) for the full history and `docs/addenda/mode-change-env-rerender.md` for the automatic env reconciliation that goes with it.

**As of 2026-07-23**, per-app subdomain routing is available again in domain mode as an **opt-in setting**, done the way that avoids the original breakage. `DOMAIN_ROUTING_MODE` (appliance.env, Settings → Network → "App routing layout") selects the layout:

- `single-host` (**default**, unchanged): every app path-mounted under `${tunnel_subdomain}.${domain}`. One cert, one tunnel CNAME. Pre-existing installs stay here on upgrade — the field is absent from their `appliance.env`, and blank/unknown resolves to single-host everywhere.
- `subdomain-per-app`: each app served at the **root** of its own `${subdomain}.${domain}` (e.g. `tb.firm.com/`), with the console on `${tunnel_subdomain}.${domain}`. The Cloudflare Tunnel provisions one CNAME + ingress rule per enabled app. The 302 that broke logins is gone: `lib/enable-app.sh` sets `VITE_BASE_PATH=/` (so the SPA serves at root with no redirect) and always `--force-recreate`s so the new base is baked into the bundle. Each app's subdomain is operator-editable per app in Settings → Network ("Subdomain" field, `VIBE_APP_SUBDOMAIN` in the per-app env), defaulting to the manifest's built-in value. Saving `DOMAIN_ROUTING_MODE` or any per-app subdomain runs the `routing-reconcile` post-save job (re-render each enabled app's env, force-recreate, re-render Caddy, re-provision the tunnel).

**As of 2026-10-01**, every hostname is decided in one place and is operator-nameable, so more than one appliance can run under one domain (the reason: a firm with two offices, or a test box beside production, both under one Cloudflare zone — until now every appliance claimed the same `vibe`, `cockpit`, `client`, … names).

- **One resolver.** `lib/vibe_hosts.py` builds the host map from `state.json`, the manifests and `appliance.env`. `lib/render-caddyfile.sh`, `infra/cloudflared-up.sh`, `lib/enable-app.sh`, `doctor.sh`, `lib/secrets.sh`, `bootstrap.sh` and the console all read it (the console by running its CLI). The seven hand-written copies of the rule are gone; adding a consumer means calling the resolver, not re-deriving `<label>.<domain>`.
- **Hostname tag.** `HOST_TAG` (appliance.env; Settings → Network → "Hostname tag"; `bootstrap.sh --host-tag`) turns every built-in label into `<label>-<tag>`: `vibe-office2`, `tb-office2`, `client-office2`, `cockpit-office2`. Empty (the default) changes nothing.
- **Per-host labels, used verbatim.** The main host (`state.config.tunnel_subdomain`; `--tunnel-subdomain`; the Network mode panel), the infra hosts (`INFRA_SUBDOMAIN_COCKPIT|PORTAINER|BACKUP`), each app's primary host (`VIBE_APP_SUBDOMAIN`) and each extra surface (`VIBE_APP_SUBDOMAIN_<NAME>`, e.g. `_CLIENT`). An explicit label is never tagged. The main-host default `vibe` counts as "not chosen" and takes the tag.
- **Admin tools follow a chosen main host label (2026-11-18).** With no tag, a main host label chosen or changed from now on also names the infra hosts: `vibe2` gives `vibe2-cockpit`, `vibe2-portainer`, `vibe2-backup`. The reason: a second appliance told apart only by its main host label (a Vibe Standby box before pairing) otherwise shares the three admin names with the first. `state.config.infra_follow_main_label` records it; bootstrap and the network-mode route set it when the label changes, so an appliance that already had its own label keeps its names on update. App hosts never follow the label, and a main label equal to `cockpit`, `portainer` or `backup` is refused.
- **Apex ownership.** `APEX_DOMAIN_OWNED=false` (`--no-apex`) drops the `<domain>, www.<domain>` site block and the `@`/`www` DDNS records. Only one appliance per domain can own the apex.
- **Applied labels.** `enable-app.sh` records the labels it rendered an app's env file for in `state.apps.<slug>.subdomain` and `.subdomains`; the resolver serves those, so Caddy, the tunnel and the app's `ALLOWED_ORIGIN` cannot disagree even if a re-enable fails half-way. A tag change therefore reaches an app when it is re-enabled — the `routing-reconcile` job does that for every enabled app, identity providers first.
- **Pre-flight.** `vibe_hosts.py validate` rejects a malformed or over-long label, the reserved `www`, and two hosts on one name; bootstrap and the console's save routes call it before anything is written. The renderer independently refuses to emit two site blocks for one hostname.
- **Cloudflare collision guards** (`lib/cf_guard.py`, `infra/cloudflared-up.sh`). The appliance finds its tunnel by recorded id (`state.config.cloudflare_tunnel_id`, else the id inside the connector token), never by name alone; a tunnel found by name is adopted only if it is empty or already serves one of this appliance's hostnames; and before any ingress push or DNS write every wanted hostname is checked — a CNAME that another live tunnel answers, or a non-tunnel record, stops the run with nothing changed.
- **Vibe Auth** needs broker ≥ 1.0.9 to be served at anything other than `auth.<domain>` in `subdomain-per-app` mode (older brokers hardcode the label); `lib/identity.sh` refuses the combination rather than registering apps against a hostname nothing serves.

This revises §4.1 below wherever it says `${tunnel_subdomain}.${domain}`: read that as "the main host as resolved by `lib/vibe_hosts.py`".

**As of 2026-10-05**, the console's public landing (the "client portal" at `/`, its `/api/v1/public/*` card list and `/tools/*`) can require a Vibe Auth sign-in: `LANDING_REQUIRE_VIBE_AUTH` (Settings → Landing page). The landing registers with the broker as the edge-only pseudo-product `vibe-portal` (`lib/identity.sh portal-gate`), Caddy puts authentik `forward_auth` inside the console's catch-all `handle` on the main host (`console_handle_lines` in `lib/render-caddyfile.sh`), and the console itself refuses those routes without the outpost's identity header, so the portal fails closed whenever the gate is missing. Vibe Auth accounts are firm accounts (Vibe-Auth D5), so a gated portal is staff-only; the apps' own client portals are not affected. `/admin` keeps HTTP Basic. Not available in Tailscale mode.

The effective subdomain is persisted to `state.apps.<slug>.subdomain` by `enable-app.sh`. **Caveat:** `subdomain-per-app` requires each app's web image to serve at a root base path (the `40-base-path.sh` entrypoint rewriting the bundle base to `/`); the same requirement the pre-2026-05-12 design relied on. Apps whose image can't serve at root need an upstream fix — not a workaround in the appliance (per CLAUDE.md "additive, never replacing").

### 4.1 Domain mode (`CONFIG_MODE=domain`)

**Required:** A real domain the customer owns, ONE A/CNAME record at `${tunnel_subdomain}.${domain}` pointing at the server (or at the Cloudflare Tunnel CNAME target), and **either** inbound TCP/80 reachable from the internet (Caddy uses HTTP-01 to issue/renew) **or** Cloudflare Tunnel (port 80 not needed; Cloudflare's edge handles public TLS, Caddy uses its internal CA).

**Default path: HTTP-01 for one hostname.** The appliance ships the official `caddy:2-alpine` image — no custom build, no DNS provider plugin to maintain. Customer creates ONE A record at `${tunnel_subdomain}.${domain}` (`vibe.firm.com` by default). Caddy issues a single Let's Encrypt cert covering that host; apps live at `/<prefix>/` underneath, where `<prefix>` is the slug with the redundant `vibe-` stripped (e.g. `/tb/`, `/mybooks/`). The bare apex (`firm.com`) gets a redirect vhost to the tunnel host so accidental hits land somewhere useful.

**Opt-in path: DNS-01 wildcard via Cloudflare.** For operators behind a firewall that can't expose :80, or who want a single `*.firm.com` cert, the repo ships `caddy/Dockerfile.cloudflare` — an xcaddy build with the Cloudflare DNS plugin baked in. See that file's header for the build-and-switch-image steps. This path is opt-in because it adds a custom-image maintenance burden (upstream Go-module drift has bitten the appliance twice), and most installs don't need wildcard certs.

**Caddyfile sketch (domain mode, one host fronting all apps):**

```
vibe.firm.com {
    encode gzip
    # vibe-tb mounted at /tb/ (slug stripped of redundant `vibe-`)
    @vibe_tb_bare path /tb
    redir @vibe_tb_bare /tb/ permanent
    handle /tb/* {
        uri strip_prefix /tb
        @api path /api/*
        @mcp path /mcp/*
        handle @api  { reverse_proxy vibe-tb-server:3001 }
        handle @mcp  {
            reverse_proxy vibe-tb-server:3001 {
                flush_interval -1
                transport http { read_timeout 3600s }
            }
        }
        handle { reverse_proxy vibe-tb-client:80 }
    }
    # … additional `handle /<prefix>/*` blocks per enabled app …
    handle { reverse_proxy console:3000 }   # / and /admin
}
```

The global block carries the ACME contact email; HTTP-01 is the implicit default:

```
{
    email {$ACME_EMAIL}
}
```

For the opt-in DNS-01 path, the operator appends one line manually after switching to the custom image:

```
{
    email {$ACME_EMAIL}
    acme_dns cloudflare {env.CLOUDFLARE_API_TOKEN}
}
```

### 4.2 LAN mode (`CONFIG_MODE=lan`)

**Required:** Nothing beyond a sensible hostname.

Bootstrap installs Avahi (`apt install avahi-daemon`). Caddy serves on port 80 only. Apps are reachable as `tb.<hostname>.local`, `mybooks.<hostname>.local` etc., resolved via mDNS by any modern client on the LAN. No HTTPS; tell customers to access via Tailscale if they want HTTPS off-LAN.

This is the right mode for accountants installing a NUC under their desk who never need outside access. Zero DNS configuration. Browsers will warn about HTTP, but all traffic is on the LAN.

### 4.3 Tailscale mode (`CONFIG_MODE=tailscale`)

**Required:** Tailscale account, authkey passed to bootstrap.

Bootstrap installs Tailscale on the host (apt, not container — this is the documented safe path), brings it up, then uses Tailscale's `tailscale serve` to publish each app under `tb.<tailnet>.ts.net` etc. with HTTPS provided automatically by Tailscale's CA. Free, no configuration.

The clever combo: domain mode + Tailscale mode at the same time. Public URLs for the staff app (over real HTTPS), tailnet-only URLs for admin and Cockpit and Portainer (private and HTTPS-on-tailnet). Bootstrap supports this; it's an env-flag combination, not a third mode.

### 4.4 The mode-switch failure case

Past failure mode #1 had to bite somewhere; this is one place it commonly does. If a customer chose `domain` mode but DNS isn't actually pointing at the server, every app toggle fails the cert issuance, and the customer sees confusing logs. Mitigation:

- Pre-flight in domain mode does a *real* DNS check: resolves `<domain>` and `*.<domain>` (or a sample subdomain) and verifies the returned IP is the server's public IP. If not, fails with explicit "Add this record at your registrar" output.
- Doctor command re-runs this check on demand.
- The console admin "DNS Status" panel shows live results for every enabled subdomain.

---

## 5. Console design

The console is one container running a small Node/Express server with SQLite for state. No Postgres dependency for the console itself — keeps the failure surface smaller.

### 5.1 Routes

- `/` — **Public landing page.** Shows enabled apps as cards: logo, name, one-line description, "Open" button. No auth required to view (each app handles its own auth on the destination subdomain). Customer-facing. This is the page CPAs send to their clients if applicable. Visual style reuses the warm editorial tokens from the Vibe-TB landing page (typography, color, spacing) so the appliance feels like part of the same product family rather than a generic admin shell.
- `/admin` — **Admin page.** Basic auth, username `admin`, password from `/opt/vibe/CREDENTIALS.txt`. Sections:
  - **Status.** Docker version, host RAM/disk, container health for everything, time since last update, uptime.
  - **Apps.** Per app: enabled toggle, version, status, "Update available" badge, "Open admin docs" link.
  - **DNS.** Live cert and DNS status per subdomain. Re-test buttons.
  - **First-login info.** Per-enabled-app block showing the bootstrapped admin username/password and a link to the app's admin login. Marks credentials as "still default" or "changed" based on whether the customer has logged in once.
  - **Env files.** Shows path to each env file and a copy-paste snippet to edit it (`sudo nano /opt/vibe/env/vibe-tb.env`). Doesn't edit env in-browser — env edits are surgical, copy-paste only.
  - **Logs.** Tails the most recent bootstrap/doctor/update log inline.
  - **Doctor.** Runs `doctor.sh` and shows colored output.
  - **Backup.** Status from Duplicati's API, "Configure destination" link out to Duplicati's UI on its own subdomain.
- `/api/v1/state` — JSON, used by the UI and external tooling.
- `/api/v1/enable/<slug>` and `/api/v1/disable/<slug>` — POST, requires admin basic auth, drives the app toggle flow.
- `/api/v1/doctor` — GET, runs doctor and streams results.

### 5.2 Manifest schema

Each Vibe app contains `.appliance/manifest.json` like this. The console reads them at install time and bakes them into its registry:

```json
{
  "slug": "vibe-tb",
  "displayName": "Vibe Trial Balance",
  "description": "Tax preparation and trial balance workpaper application",
  "logo": "tb.svg",
  "image": {
    "server": "ghcr.io/kisaesdevlab/vibe-tb-server",
    "client": "ghcr.io/kisaesdevlab/vibe-tb-client",
    "defaultTag": "latest"
  },
  "ports": { "server": 3001, "client": 80 },
  "subdomain": "tb",
  "depends": ["postgres", "redis"],
  "optionalDepends": ["vibe-glm-ocr"],
  "env": {
    "required": [
      { "name": "JWT_SECRET", "generate": "hex32" },
      { "name": "ENCRYPTION_KEY", "generate": "hex32" },
      { "name": "ALLOWED_ORIGIN", "from": "subdomain-url" },
      { "name": "DB_PASSWORD", "from": "shared-postgres-password" }
    ],
    "optional": [
      { "name": "ANTHROPIC_API_KEY", "secret": true, "doc": "Claude API key for AI features" }
    ]
  },
  "database": { "name": "vibe_tb_db", "user": "vibetb" },
  "firstLogin": {
    "type": "default-credentials-forced-reset",
    "username": "admin",
    "password": "admin",
    "url": "/login"
  },
  "health": "/api/v1/health",
  "migrations": {
    "command": ["node", "dist/migrate.js"],
    "autoEnvVar": "MIGRATIONS_AUTO"
  }
}
```

The console's per-app rendering becomes 100% data-driven from this. Adding the seventh Vibe app is: write its manifest, add a `apps/<slug>.yml` overlay, ship.

---

## 6. Failure-recovery surface (the heart of this plan)

This is where answer #1 — cascading novice failures — gets its real treatment.

### 6.1 Bootstrap is idempotent

Re-running `bootstrap.sh` from any partial-failure state continues from the first incomplete phase. State lives in `/opt/vibe/state.json` and looks like:

```json
{
  "schemaVersion": 1,
  "config": { "mode": "domain", "domain": "firm.com" },
  "phases": {
    "preflight":   { "status": "ok",     "at": "2026-04-29T15:01:00Z" },
    "docker":      { "status": "ok",     "at": "2026-04-29T15:01:42Z" },
    "tailscale":   { "status": "skipped" },
    "secrets":     { "status": "ok",     "at": "2026-04-29T15:01:43Z" },
    "pull":        { "status": "failed", "at": "2026-04-29T15:02:11Z",
                     "error": "ghcr.io rate limited" }
  },
  "apps": {
    "vibe-tb":     { "enabled": true,  "status": "running", "version": "v1.2.3" },
    "vibe-mybooks":{ "enabled": false, "status": "not-installed" }
  }
}
```

### 6.2 Pre-flight is ruthless and helpful

Each pre-flight check has the form:

```
[CHECK] Outbound HTTPS to ghcr.io ... FAIL
        ghcr.io is unreachable from this server.

        Common causes:
          1. DigitalOcean firewall blocks egress on 443
          2. Corporate proxy not configured
          3. DNS resolver broken

        Diagnose:
          curl -v https://ghcr.io 2>&1 | head -20
          dig ghcr.io

        Fix:
          DigitalOcean: open egress in your droplet's firewall
          Corporate:    set HTTPS_PROXY in /etc/environment

        Re-run bootstrap when fixed.
```

Every error message has this shape: what failed, common causes, a diagnose command, a fix command, what to do next. This is the actual moat against novice cascading-failures. Most installers fail with "ERROR: pull failed exit 1" and the user is left guessing.

### 6.3 The doctor command

`vibe doctor` (a wrapper around `/opt/vibe/appliance/doctor.sh`) runs:

- Every pre-flight check (some take new meaning after install — disk usage trends matter once apps are running)
- Container health: `docker compose ps` parsed, expected containers verified
- Per-app `/health` endpoint reachable from inside the Docker network and from outside via Caddy
- Cert expiry on each enabled subdomain (warns at 14 days, errors at 3)
- Postgres connectivity from each app container (`pg_isready -h postgres`)
- Disk usage trend (compare to 24h ago)
- Recent error log scrape across all containers
- DNS status per enabled subdomain

Output is structured (PASS/WARN/FAIL with hints) and printed colored. JSON form available at `/api/v1/doctor`.

The console "Doctor" button runs this and shows the output. When a customer reports "it's broken," your support flow is "click Doctor and screenshot it."

### 6.4 Logs are structured and centralized

Every script writes JSONL to `/opt/vibe/logs/<phase>.log`. Container logs go through Docker's default driver (so `docker logs` works) but are also tailed into `/opt/vibe/logs/containers.log` via a tiny sidecar. Console exposes a "Logs" tab.

When a customer reports failure, your support workflow is: "Send me `/opt/vibe/logs/bootstrap.log`." You instantly have phase-by-phase, structured, timestamped data.

### 6.5 State is reversible

```
vibe uninstall                  # stops everything, leaves data
vibe uninstall --keep-data      # alias, default
vibe uninstall --remove-data    # nukes /opt/vibe/data — confirms twice
vibe disable <app>              # stops one app, leaves data
vibe purge <app>                # removes one app's data — confirms twice
```

Re-running `bootstrap.sh` after `uninstall --keep-data` restores everything.

---

## 7. Backup with Duplicati

Default source: `/opt/vibe/data` and `/opt/vibe/env` (everything backupable lives there).

Default destination: **unconfigured.** Bootstrap doesn't pick — it leaves Duplicati at `https://backup.firm.com` with a guided setup pointing to: S3, Backblaze B2, local USB/path, or rsync.net. Console admin shows "Backup destination not configured" until set.

Encryption: Duplicati handles AES-256 with a passphrase. Bootstrap generates a passphrase, prints it once in `CREDENTIALS.txt`, and configures Duplicati to use it. Customer is told in big letters: *if you lose this passphrase, your backups are unrecoverable.*

This separation — automated source, manual destination — is a deliberate concession to safety. Picking a backup destination is a one-time deliberate decision, not something to default-into wrong.

---

## 8. What I need each Vibe app repo to do

To make this plan work without code-vendoring, every Vibe app needs these six things. Most are already done in Vibe-TB; audit the others.

1. **All infra config from env vars.** No hardcoded `db:5432`, no localhost assumptions in code paths that run in production.
2. **`ALLOWED_ORIGIN` accepts a comma-separated list.** Vibe-TB's single-value enforcement is the most fragile spot — fix it to `ALLOWED_ORIGIN="https://tb.firm.com,http://localhost:5173"` so one image works in standalone and appliance modes.
3. **GHCR multi-arch images** with `latest`, `vN.M.K`, and `sha-<sha>` tags. Vibe-TB does this; audit Vibe-MyBooks, Vibe-Connect, Vibe-Tax-Research-Chat, Vibe-Payroll-Time, Vibe-GLM-OCR.
4. **A standardized `/health` endpoint** that returns 200 only when the app is fully ready (DB migrated, dependencies healthy). Vibe-TB has `/api/v1/health` — adopt that pattern everywhere.
5. **`MIGRATIONS_AUTO` env var.** Default `true` for solo standalone installs (current behavior preserved). Appliance overrides to `false` and the appliance's enable-app.sh runs migrations explicitly. Auto-migrate-in-prod is how silent breakage happens at update time.
6. **`.appliance/manifest.json`** per the schema in §5.2. This is the single biggest leverage point — the console becomes manifest-driven instead of containing per-app code.

These changes are also good for each app's standalone deployability. Nothing here makes Vibe-MyBooks worse as a single-product install; most of it makes it better.

---

## 9. Update flow

Updates are deliberate, never automatic. Auto-updates in a CPA appliance are a footgun — silent breakage at the worst possible moment (April 14, 11pm).

Flow:

1. Console nightly cron runs `update.sh --check`. Compares running image tags vs `latest` from GHCR. Marks "Update available" badges.
2. Customer clicks "Update" on an app.
3. Update flow per app:
   a. Pull new image
   b. Backup the app's database (`pg_dump` to `/opt/vibe/data/apps/<slug>/pre-update-backup.sql.gz`)
   c. Stop app containers
   d. Run migrations container with new image
   e. If migrations fail, restore DB from backup, restart old image, mark update as failed, surface error
   f. If migrations succeed, start new image
   g. Health-check new image; if it fails to come up in 60 seconds, roll back
4. UI shows update progress + result.

The pre-update DB backup is the safety net. Every novice-broken update I've seen would have been recoverable if the installer kept a 60-second-old DB snapshot.

---

## 10. Decisions recorded

The five forks-in-the-road from earlier, now resolved:

1. *(Resolved; Vibe-Connect was removed from the appliance 2026-12-06, and Vibe Practice Management (vibe-time-billing) the same day when its development halted. Kept for history.)* **Vibe-Connect license: ELv2.** Same as Vibe-MyBooks, for consistency. Requires a one-PR change to the Vibe-Connect repo (replace "Proprietary, internal use" wording in the README, add a `LICENSE` file with the Elastic License 2.0 text). This is the only external blocker on the appliance shipping with Vibe-Connect included; the rest of the appliance work doesn't depend on it.

2. **HTTP-01 per-subdomain is the default cert path; DNS-01 is opt-in.** Reversed from an earlier draft. The DNS-01 wildcard story required maintaining a custom xcaddy build with the Cloudflare plugin baked in, and that build broke the appliance twice on upstream Go-module drift (`zapslog.HandlerOptions` rename in zap; vanished `caddy:2.8-builder-alpine` tag). The official `caddy:2-alpine` image plus HTTP-01 covers the common case (5–7 subdomains, well under LE rate limits) with zero custom-image maintenance. Operators who genuinely need wildcard certs (firewalled :80, many subdomains) opt into `caddy/Dockerfile.cloudflare` — preserved but not bootstrapped. See §4.1.

3. **Console branding: warm editorial.** Reuses the typography/color/spacing tokens from the existing Vibe-TB landing page so the appliance reads as part of the same product family. See §5.1.

4. **License key surface disabled for v1.** No Licenses tab in the console. The manifest schema has no `supportsLicense` field. When the licensing layer is re-enabled, this is a clean additive change to manifest + console — no architecture rework needed.

5. **Webmin dropped.** Cockpit covers host-OS administration, Portainer covers containers. Two admin UIs is enough; three was confusing.

---

## 11. Out of scope (for now)

- **SSO across Vibe apps.** Each app keeps its own auth. SSO is a v2 conversation that involves changes inside each app, not just the appliance.
- **Multi-host clustering.** Single host only. If a customer outgrows one box, they migrate to a bigger box.
- **Auto-updates.** Deliberate only.
- **Windows host.** Linux only. Vibe-MyBooks ships a Windows installer for *its own* standalone use, but the appliance is Linux.
- **Air-gap installs.** LAN mode is online-fetch-once-then-offline; full air-gap with bundled images is a v2 conversation.

---

## 12. What I'd build next (after sign-off)

If you sign off on this plan, the build order is:

1. **Repo scaffold + bootstrap.sh + pre-flight phase** (1 day). Most leverage, smallest scope. Test on a fresh DO droplet.
2. **Core compose + Caddy templating + Console skeleton** (2 days). Just enough to render the landing page over Caddy with no apps installed.
3. **Manifest schema + first app integration (Vibe-TB)** (1 day). Get the manifest-driven flow working end-to-end on one app.
4. **Remaining 5 apps** (~half a day each, depending on the audit results from §8).
5. **Tailscale + LAN mode** (1 day each).
6. **Doctor + structured logging + recovery hint surface** (2 days, but should be folded into every prior step).
7. **Update flow with rollback** (2 days).
8. **Duplicati + Portainer + Cockpit integration** (1 day).
9. **End-to-end test on three different fresh hosts** (DO droplet, Hetzner VM, bare-metal NUC).

About 2–3 weeks of focused work for a v1 that you'd be willing to point a real CPA at.
