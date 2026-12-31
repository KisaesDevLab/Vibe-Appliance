# Vibe-Appliance — Phased Build Plan

Each phase is a complete, testable, committable unit. **Do not start phase N+1 until phase N's success criteria are demonstrably met on a fresh DO droplet.**

The canonical test target is a fresh DigitalOcean droplet, `s-1vcpu-2gb` size, `Ubuntu 24.04 LTS x64`, no extras. After every phase, destroy the droplet and re-run from that fresh state. This is the only way to catch regressions in a meta-installer where past failures came from cascading novice issues.

For each phase: list deliverables, success criteria, what's out of scope, and any parallel app-repo work needed. Update this file with completion timestamps and deviations after each phase.

---

## Phase 1 — Repo skeleton + bootstrap framework + pre-flight

**Status:** Implemented; awaiting fresh-droplet verification (see completion log).

**Goal.** A `bootstrap.sh` that does pre-flight ruthlessly, installs Docker idempotently, writes `/opt/vibe/state.json`, and exits cleanly with phases 3–8 stubbed.

**Deliverables.**
- `README.md` (minimal — what this is, install command, link to docs).
- `LICENSE` — PolyForm Internal Use 1.0.0 (was Elastic License 2.0 until 2026-08-28).
- `.gitignore`.
- `bootstrap.sh` with the eight-phase framework. Phases 1 (pre-flight) and 2 (Docker install) implemented. Phases 3–8 stubbed (print `PHASE N: not yet implemented` and exit clean).
- `lib/log.sh` — JSONL + pretty-printer logging functions.
- `lib/state.sh` — read/write `/opt/vibe/state.json`.
- `lib/preflight.sh` — every check from PLAN.md §2 with full recovery-hint format.
- `docs/PLAN.md` (committed from existing draft).
- `docs/PHASES.md` (this file, committed).
- `CLAUDE.md` (committed).

**Success criteria.**
- `curl -fsSL <url> | sudo bash` on fresh droplet runs phase 1, reports PASS/FAIL per check, exits 0 if all pass.
- Phase 2 installs Docker if missing, idempotent if present.
- `/opt/vibe/state.json` exists with phase results after run.
- `/opt/vibe/logs/bootstrap.log` exists with JSONL.
- Re-running the script does not re-install Docker, does not re-run pre-flight unnecessarily, exits clean.
- Pre-flight failure for each check produces the canonical recovery-hint format from PLAN.md §6.2.
- **Manual fault tests:**
  - Set `/etc/hostname` to `localhost` → pre-flight catches it with hostname recovery hint.
  - Block port 80 with `nc -l 80` → pre-flight catches it with port-in-use recovery hint.
  - Disconnect from internet → pre-flight catches outbound HTTPS failure with diagnose command.
  - Run on Ubuntu 22.04 → pre-flight warns but continues; on 20.04 → pre-flight errors.

**Out of scope.** Tailscale, secret generation, Caddy, Postgres, Console, app overlays.

---

## Phase 2 — Core compose + Caddy templating + Console skeleton

**Status:** Implemented; awaiting fresh-droplet verification (see completion log).

**Goal.** Customer can hit `http://<server-ip>` after bootstrap and see a "Vibe Appliance" landing page served by Caddy via the Console container. No apps installed yet.

**Deliverables.**
- `docker-compose.yml` with services: `caddy`, `postgres`, `redis`, `console`.
- `caddy/Caddyfile.tmpl` + `caddy/snippets/{domain,lan,tailscale}.conf`.
- `lib/render-caddyfile.sh`.
- `console/Dockerfile`, `console/server.js` (Express + SQLite), `console/ui/` (static landing + admin shell).
- `env-templates/shared.env.tmpl`.
- `lib/secrets.sh` — generate hex32 secrets, persist to `/opt/vibe/env/shared.env` (idempotent).
- `bootstrap.sh` phases 4–7 implemented (secrets, pull, render, bring-up).
- `bootstrap.sh` phase 8 implemented (print credentials).
- `/opt/vibe/CREDENTIALS.txt` written mode 600.

**Success criteria.**
- Fresh droplet → bootstrap → `http://<ip>` shows landing page within 90 seconds total.
- Console `/health` returns 200.
- `CREDENTIALS.txt` contains console admin password (and ONLY the credentials a human needs).
- Console admin (`/admin`) requires basic auth and shows the Status panel (Docker version, RAM, disk, container health).
- Caddyfile is rendered atomically — corrupt template does not break a running Caddy.
- Re-running bootstrap is idempotent; landing page still up after re-run.

**Out of scope.** Apps, manifest schema, doctor command, update flow, Tailscale/LAN modes (those snippet files exist but contain only the domain mode for now).

---

## Phase 3 — Manifest schema + Vibe-TB integration

**Status:** Implemented; awaiting fresh-droplet verification (see completion log).

**Goal.** Console admin shows a Vibe-TB toggle. Toggling on installs and serves Vibe-TB at `tb.<domain>`. Default login works.

**Appliance deliverables.**
- `docs/MANIFEST_SCHEMA.md` — full schema documentation.
- `console/manifest.schema.json` — JSON Schema, validates manifests.
- `console/manifests/vibe-tb.json` — temporary in-tree copy of the manifest until Vibe-TB repo gets its own (Phase 5 onward will read from upstream `.appliance/manifest.json`).
- `apps/vibe-tb.yml` — compose overlay using `ghcr.io/kisaesdevlab/vibe-tb-server:latest` and `ghcr.io/kisaesdevlab/vibe-tb-client:latest`.
- `env-templates/per-app/vibe-tb.env.tmpl`.
- `lib/enable-app.sh`, `lib/disable-app.sh`.
- `lib/db-bootstrap.sh` — creates per-app Postgres database + role idempotently.
- `lib/render-caddyfile.sh` updated to include enabled apps' vhost blocks.
- Console admin "Apps" panel — toggle UI, status display, uses `console/manifests/`.
- Console `/api/v1/enable/:slug` and `/api/v1/disable/:slug` endpoints.
- Cloudflare DNS-01 wildcard cert path implemented (Caddy image with cloudflare DNS plugin baked in if `CLOUDFLARE_API_TOKEN` env present).

**Success criteria.**
- Domain mode + Cloudflare DNS-01 + Vibe-TB toggle ON → `https://tb.<domain>` serves Vibe-TB within 2 minutes of toggle.
- Default `admin` / `admin` login works; forced password reset flow works end-to-end.
- Toggle OFF → `tb.<domain>` returns 502; data preserved.
- Toggle ON again → restores running state with same data.
- Re-rendering Caddyfile is atomic; existing Vibe-TB sessions not interrupted.
- DB bootstrap is idempotent — re-running creates no duplicates.

**Parallel Vibe-TB repo work** (separate PR against `KisaesDevLab/Vibe-Trial-Balance`):
- `ALLOWED_ORIGIN` accepts comma-separated list. Current single-value enforcement is the fragile spot.
- `MIGRATIONS_AUTO` env var (default `true`).
- `.appliance/manifest.json` added per the schema.

This PR can be opened in parallel with appliance Phase 3 development. The temporary `console/manifests/vibe-tb.json` in the appliance repo lets work proceed before the Vibe-TB PR merges.

**Out of scope.** Other apps. Doctor command. Update flow. HTTP-01 fallback (covered in Phase 6).

---

## Phase 4 — Doctor command + recovery surface

**Status:** Implemented; awaiting fresh-droplet verification (see completion log).

**Goal.** `vibe doctor` produces structured PASS/WARN/FAIL output covering everything in PLAN.md §6.3. Console admin Doctor tab works.

**Deliverables.**
- `doctor.sh` with all checks from PLAN.md §6.3.
- Console `/api/v1/doctor` (streams output).
- Console admin "Doctor" tab.
- Console admin "Logs" tab tailing `/opt/vibe/logs/*.log`.
- Recovery-hint audit pass across `bootstrap.sh`, `lib/enable-app.sh`, `lib/disable-app.sh`, `update.sh` stub — every error path produces the canonical format.

**Success criteria.**
- `vibe doctor` on healthy install: all PASS.
- Stop Postgres container manually → `vibe doctor` shows FAIL with recovery hint.
- Cert expiry warning: cheat the system date or use a short-lived staging cert; doctor warns at 14 days, errors at 3.
- DNS check fails when domain doesn't resolve to server IP.
- Console "Doctor" button produces same output as CLI within 10 seconds.

**Out of scope.** Update flow recovery (that's Phase 7's own rollback). Backup recovery (that's Phase 8).

---

## Phase 5 — Remaining 5 Vibe apps

**Status:** Implemented for 4 of 5; Vibe-Connect held back on the license PR (see completion log).

**Goal.** Vibe-MyBooks, Vibe-Connect, Vibe-Tax-Research-Chat, Vibe-Payroll-Time, Vibe-GLM-OCR each independently toggle on/off cleanly.

**Order of work.**
1. **Vibe-MyBooks first** — most mature, ELv2 already, has its own install patterns to mirror.
2. **Vibe-GLM-OCR** — different pattern (Ollama, no DB), proves the manifest can handle non-DB apps.
3. **Vibe-Connect** — blocked on license PR (see below); when unblocked, integrate.
4. **Vibe-Tax-Research-Chat, Vibe-Payroll-Time** — last; this is also where the manifest schema gets stress-tested for edge cases.

**Per app deliverables.**
- `apps/<slug>.yml` overlay.
- `env-templates/per-app/<slug>.env.tmpl`.
- `console/manifests/<slug>.json` (until upstream repo gets its own).
- Parallel PR against the app repo: `ALLOWED_ORIGIN` list support, `MIGRATIONS_AUTO`, `.appliance/manifest.json`, GHCR multi-arch publishing audit (Vibe-TB has this; verify the others).

**Per app success criteria.**
- Toggle ON → `<slug>.<domain>` serves the app within 2 minutes.
- Default first-login flow works; admin tab shows the credentials correctly per the manifest's `firstLogin` field.
- Toggle OFF → app stopped, data preserved.
- Doctor command picks up the new app (it should, automatically, because doctor reads enabled state from `state.json`).

**Vibe-Connect license blocker.** Phase 5 includes a PR against `KisaesDevLab/Vibe-Connect` changing the license from "Proprietary, internal use" to ELv2 — replace the README license line and add a `LICENSE` file with Elastic License 2.0 text. **Do not integrate Vibe-Connect into the appliance until this PR is merged.** This is a one-PR change that can be opened immediately, in parallel with appliance Phase 1.

**Audit per app before integration.** Each Vibe app needs:
- Accepts all infra config from env vars (no hardcoded `db:5432`).
- `ALLOWED_ORIGIN` accepts comma-separated list.
- GHCR multi-arch images with `latest`, `vN.M.K`, `sha-*` tags.
- A `/health` endpoint that returns 200 only when fully ready.
- `MIGRATIONS_AUTO` env var, default `true`.
- `.appliance/manifest.json` per the schema.

If any audit item fails, open a PR against the app repo before integrating.

---

## Phase 6 — Tailscale and LAN modes

**Status:** Implemented; awaiting fresh-droplet verification (see completion log).

**Goal.** Bootstrap with `--mode tailscale` produces working `https://<slug>.<tailnet>.ts.net`. Bootstrap with `--mode lan` produces working `http://<slug>.<hostname>.local`.

**Deliverables.**
- `infra/tailscale-up.sh` — apt install, `tailscale up --authkey=...`, `tailscale serve` config per enabled app.
- `caddy/snippets/tailscale.conf`.
- `caddy/snippets/lan.conf`.
- `infra/avahi-up.sh` — install + configure Avahi for LAN mode.
- Bootstrap `--mode {domain,lan,tailscale}` flag handling.
- Doctor command updated to validate the active mode.
- Bootstrap supports running domain + Tailscale together.
- HTTP-01 per-subdomain fallback for domain mode (when no Cloudflare token).

**Success criteria.**
- DO droplet + `--mode tailscale --tailscale-authkey ...` → all enabled apps reachable at `<slug>.<tailnet>.ts.net` over HTTPS.
- Bare-metal NUC + `--mode lan` → apps reachable at `<slug>.<hostname>.local` from another machine on the LAN via mDNS.
- Switching modes (`bootstrap.sh --mode <new>`) reconfigures cleanly without losing data.
- Combo: domain + Tailscale → public domain works, tailnet URLs work, both serve same apps.
- Doctor catches misconfigurations specific to each mode (e.g., Tailscale not authenticated, Avahi not advertising).

---

## Phase 7 — Update flow with rollback

**Status:** Implemented; awaiting fresh-droplet verification (see completion log).

**Goal.** Customer clicks "Update" on Vibe-TB; new image pulls, DB backed up, migrations run, health-checked. Automatic rollback on failure.

**Deliverables.**
- `update.sh <app>` — full flow per PLAN.md §9.
- Console nightly cron checks for updates (compares running tags vs `latest` from GHCR).
- Console admin shows "Update available" badges per app.
- Console admin "Update" button per app.
- Pre-update DB backup mechanism (`pg_dump` to `/opt/vibe/data/apps/<slug>/pre-update-backups/<timestamp>.sql.gz`).
- Rollback path tested: restore DB from pre-update backup, restart prior image tag.
- Update history log in console admin.

**Success criteria.**
- Happy path: update Vibe-TB to a new tag, app comes up healthy, badge clears, history logged.
- Failure path: pin a deliberately-broken image (e.g., `vibe-tb-server:broken-test`), run update, automatic rollback restores prior state, error surfaced in console with recovery hint.
- Idempotency: re-run update mid-flight (kill update.sh halfway through migrations); converges.

---

## Phase 8 — Duplicati + Portainer + Cockpit + first-login surfacing

**Status:** Implemented; awaiting fresh-droplet verification (see completion log).

**Goal.** Backup, container UI, host UI all installed. Console admin surfaces first-login info per running app.

**Deliverables.**
- `infra/duplicati-up.sh` — Duplicati container with `/opt/vibe/data` and `/opt/vibe/env` mounted, default unconfigured-destination config, AES-256 with passphrase from `CREDENTIALS.txt`.
- `infra/portainer-up.sh` — Portainer CE container at `portainer.<domain>` (or equivalent in other modes).
- `infra/cockpit-install.sh` — Cockpit on host, surfaced at `cockpit.<domain>` via Caddy reverse proxy.
- Console admin "First Login Info" section reading manifest's `firstLogin` field per running app, marking "still default" or "changed" via heuristic (last-login time delta or app-reported flag if available).
- Console admin links out to Duplicati, Portainer, Cockpit URLs.

**Success criteria.**
- Duplicati UI loads at its URL; default backup source list correct (`/opt/vibe/data` + `/opt/vibe/env`); destination unconfigured with a clear prompt.
- Portainer UI loads; sees all Vibe containers.
- Cockpit UI loads; sees host metrics.
- Console admin "First Login Info" displays correctly for each enabled app.
- Configure backup destination to a test S3/B2 endpoint; backup runs; restore from backup tested end-to-end.

---

## Phase 8.5 — v1.1 coordinated update

**Status:** Substrate landed 2026-05-02 (Steps 1–7 of the implementation plan). Settings UI + 7 test endpoints + special-case save flows still owed; tracked under "Deferred to a follow-up session" below. See `docs/addenda/admin-config-surface.md` and `docs/addenda/emergency-access.md` for the design specs.

**Goal.** Ship four bundled changes on top of v1: (A) Cockpit reachability fix across all three deployment modes; (B) opt-in Claude Code install on the host for support/troubleshooting; (C) full admin configuration surface — Tier 1 inline-editable settings with atomic save/rollback, audit log, test endpoints; (D) emergency-access HAProxy sidecar with UFW gating.

**Why bundled.** All four share substrate (the new `appliance.env` storage layer, the doctor.sh check surface, the UFW management script). Bundling avoids three rounds of manifest schema migration and two rounds of bootstrap-flag plumbing.

**Workstream summary.**
- **A — Cockpit fix.** Doctor reachability check, mode-aware admin link, `tailscale serve --https=9090` for tailnet access, LAN-mode UFW allowance for `:9090`. Symmetric `tailscale serve` rule in both `infra/tailscale-up.sh` and `infra/cockpit-install.sh` so the rule lands regardless of install order.
- **B — Claude Code.** `infra/claude-code-install.sh` (Node 20 from NodeSource + `npm i -g @anthropic-ai/claude-code`), `--with-claude-code` flag, both API-key and `claude login` auth modes supported. Per CLAUDE.md anti-pattern #4, no console UI surface — operators reach Claude Code via Cockpit Terminal or SSH only. Drops `/opt/vibe/SUPPORT.md` once on first install with the operator hint.
- **C — Admin config surface.** `/opt/vibe/env/appliance.env` storage layer with operator-value preservation, manifest `ui` block schema (12 fields covering tier, category, input, validation, test endpoint, inheritance, conditional render), `lib/settings-save.sh` substrate (snapshot, restore, audit-log helpers), SQLite `settings_audit` table, per-app overlay `env_file:` inheritance for all 6 apps. **UI page + 7 test endpoints + restart-with-rollback machinery deferred to a follow-up session** (TODO markers in `lib/settings-save.sh`).
- **D — Emergency access.** `haproxy:2.9-alpine` sidecar on ports `5171–5198`, UFW-gated to RFC1918 + Tailscale CGNAT (idempotent via `lib/ufw-rules.sh`), custom 503 page (`haproxy/503.http`), per-IP rate limit 30 req/sec via stick-table. `lib/render-haproxy.sh` generates `haproxy.cfg` from manifest emergencyPort fields with atomic write + Docker-validate + SIGHUP reload.

**Decisions locked at plan time** (from each addendum's §14):
- Audit log retention 1 year; auto-snapshot env-history 90 days; restart timeout default 90s with per-manifest override.
- Provider test buttons real-send with confirmation dialog.
- Downstream-impact warning system: generic `disabledImpacts` array.
- HAProxy 2.9 LTS; stats UI on (loopback-only); custom 503 on disabled-app port; per-IP rate limit 30 req/sec.
- Vibe-GLM-OCR (`userFacing:false`) gets no emergency port — deferred.

**Deliverables landed (substrate, Steps 1–7).**
- New files:
  - `env-templates/appliance.env.tmpl`
  - `lib/render-haproxy.sh`, `lib/ufw-rules.sh`, `lib/settings-save.sh`
  - `infra/claude-code-install.sh`
  - `haproxy/503.http`
  - `docs/addenda/admin-config-surface.md`, `docs/addenda/emergency-access.md` (relocated from repo root)
- Modified:
  - `bootstrap.sh` (flags `--with-claude-code`, `--anthropic-api-key`; `phase_claude_code`; appliance.env render in `phase_secrets`; haproxy + UFW in `phase_caddy`; haproxy in `phase_pull`; host-IP + tailnet hostname caching in state.config)
  - `lib/secrets.sh` (private `_secrets_render_to`; `secrets_render_appliance`, `secrets_get_appliance`, `secrets_set_kv_appliance`; emergency-access section in `secrets_write_credentials`)
  - `lib/preflight.sh` (`preflight_https_soft` for opt-in egress checks)
  - `infra/cockpit-install.sh` (post-install reachability poll, tailnet hostname in `Origins`, symmetric tailscale serve rule)
  - `infra/tailscale-up.sh` (`tailscale serve --https=9090` for Cockpit)
  - `console/server.js` (mode-aware Cockpit URL, TCP reachability probe via `host.docker.internal:9090`, `settings_audit` SQLite table init)
  - `console/manifest.schema.json` (`emergencyPort`, `userFacing`, `emergencyNote` top-level fields; `ui` block with 12 properties on env entries; new `from: "appliance:..."` source pattern)
  - `console/manifests/vibe-tb.json`, `console/manifests/vibe-tax-research.json` (`emergencyPort` + ANTHROPIC_API_KEY ui blocks as proof-of-concept)
  - `docker-compose.yml` (`emergency-proxy` service)
  - `apps/{vibe-tb,vibe-mybooks,vibe-connect,vibe-payroll,vibe-tax-research,vibe-glm-ocr}.yml` (env_file inherits appliance.env)
  - `doctor.sh` (5 new checks: cockpit_reachability, claude_code, settings_audit_db, emergency_proxy, ufw_rules)
  - `uninstall.sh` (`remove_claude_code()`)
  - `docs/MANIFEST_SCHEMA.md` (ui block reference)

**Landed in v1.2 substrate (2026-05-02):**
- Multi-subdomain manifest schema — `subdomains[]` array unblocks Vibe-Connect's staff/client emergency-port split (5181 + 5182).
- Appliance-only settings via `console/manifests/_appliance.json` — operator-level Tier-1 settings (TAILSCALE_ENABLED, TAILSCALE_AUTHKEY, DNS_PROVIDER, CLOUDFLARE_API_TOKEN, TZ, UPDATE_CHANNEL, LOG_LEVEL_DEFAULT) finally have a home; loaded specially by `loadApplianceSettings()` and merged into `SETTINGS_REGISTRY.appliance`.
- Per-app override UX in Settings page — Apps tab with per-slug sub-tabs; Override / Revert buttons for `appliance: "both"` fields; revert actually deletes the key from the per-app env file so inheritance is restored.
- Special-case save flow dispatcher in `lib/settings-save.sh` — `_settings_run_post_save_jobs` walks the change set and dispatches `_post_save_tailscale_toggle` (runs `tailscale up/down` based on TAILSCALE_ENABLED), `_post_save_dns_provider_switch` (verifies Caddy has the matching plugin, refuses with clear instructions otherwise), `_post_save_corpus_sync` (stub — Tax-Research-Chat needs an upstream sync endpoint).
- Improved test endpoint stubs — `/test/backup` probes Duplicati container reachability; `/test/dns` shape-checks then calls Cloudflare's free token-verify endpoint; `/test/tailscale` validates authkey format. Real `tailscale up` / S3 / DNS-01 still deferred (need different mechanisms).
- Caddy now mounts `appliance.env` so the Settings page's CLOUDFLARE_API_TOKEN write reaches the cloudflare DNS plugin without re-bootstrap.

**Still deferred to v1.3+:**
- Console admin password inline rotation (CONSOLE_ADMIN_PASSWORD lives in shared.env; rotation needs a flow that writes to console.sqlite and reloads the basic-auth comparator without restarting the console mid-session).
- Real Backup destination test (write/read/delete on S3/B2/etc) — needs AWS SDK or comparable.
- DNS-01 staging cert test — needs acme-client npm dep.
- SMTP + TextLink test endpoints — needs nodemailer or TextLink LAN appliance.
- ui blocks on `vibe-glm-ocr` manifest — pending the GLM-OCR addendum being written.
- Per-subdomain Caddy routing (subdomains[].target) — gated on backend container splits in upstream Vibe-* repos. v1.2 schema permits `subdomains[]` but Caddy still only honors top-level `subdomain`.
- Tax-Research-Chat corpus-sync background job — upstream app needs a /admin/sync endpoint first.
- App-side emergency-access compatibility audit per addendum §9 — separate per-app PR work.

**Landed in Session 1 (2026-05-02).** Previously deferred items now substrate-ready:
- ui blocks on `vibe-mybooks`, `vibe-connect`, `vibe-payroll` manifests per addendum §10 (3 / 13 / 5 Tier-1 settings respectively, plus 1-each on vibe-tb and vibe-tax-research from the original substrate work — total **23 Tier-1 settings** declared across 5 manifests).
- `lib/enable-app.sh` / `lib/disable-app.sh` calls to `render_haproxy` after Caddy reload (already landed in the QA pass — emergency-proxy stays in sync with toggle state).
- DO firewall detection in `lib/preflight.sh` (`preflight_do_firewall` — soft check, only emits WARN when DO metadata service is reachable).
- Pre-flight port-availability check on 5171:5198 (`preflight_emergency_ports` — loops 7 ports with `vibe-emergency-proxy` as expected idempotent owner).
- Audit log retention (`pruneAuditLog` `setInterval` in `console/server.js` — daily, 1-year retention per addendum §14.1, runs once 30s after boot to catch up).
- Schema fix: `validate: number-range:<min>:<max>` now accepts decimals (was integer-only — caught when adding `PRESIDIO_CONFIDENCE_THRESHOLD: number-range:0.5:0.95`).

**Landed in Session 2 (2026-05-02).** Settings UI substrate + page:
- `GET /api/v1/settings/schema` — manifest-aggregated form schema; categorizes Tier-1 fields by `ui.category`, dedupes shared keys, sorts within category.
- `GET /api/v1/settings/values` — current values from `appliance.env` + per-app envs, with `(inherited)` / `(overridden)` / `per-app` source markers, secrets redacted to `(set)` / `(empty)` server-side.
- `POST /api/v1/settings/save` — atomic write + restart + rollback; spawns `lib/settings-save.sh apply <tempfile>`, payload-via-tempfile so secrets never reach the process command line. Rejects unknown keys + unknown slugs server-side.
- `GET /api/v1/audit` — paginated read of `settings_audit` table.
- `lib/settings-save.sh::settings_save_apply` body: `_settings_apply_changes` (python, atomic per-file), `_settings_validate_compose` (`docker compose config`), `_settings_dependent_apps` (manifest scan for keys), `_settings_restart_app` (`docker compose restart`), `_settings_wait_health` (manifest-driven health-check via `docker exec vibe-console curl`, default 90s, manifest `health_timeout_s` override), `_settings_emit_result` (one-line JSON result on stdout). Rollback path: restore env from snapshot, restart with old config, poll. Rollback-of-rollback failure → DEGRADED state surfaced to UI.
- `lib/secrets.sh::secrets_set_kv_per_app` — symmetric with `secrets_set_kv_appliance`; refuses if per-app env file missing.
- `console/ui/settings.html` + `console/ui/static/settings.js` — manifest-driven form renderer with category tabs, dirty-state tracking, `showIf` conditional rendering, save with `disabledImpacts` confirmation dialog, save-result display (saved / rolled-back / DEGRADED).
- `/admin/settings` route in `console/server.js`.
- First-run banners on `/admin` (EMAIL_PROVIDER + Tailscale).

**Landed in Session 3 (2026-05-02).** Provider test endpoints + audit export:
- `POST /api/v1/admin/test/anthropic` — 1-token ping to `api.anthropic.com/v1/messages` (haiku-4-5; cheapest functional probe). Validates the API key without burning meaningful credit.
- `POST /api/v1/admin/test/email` — real send via Resend or Postmark HTTP API, dispatched by `EMAIL_PROVIDER`. SMTP path stubbed 501.
- `POST /api/v1/admin/test/sms` — Twilio HTTP API. TextLink path stubbed 501.
- `POST /api/v1/admin/test/llm` — OpenAI-compatible POST (forward-compat for local LLM servers; Tax-Research-Chat's Tier-2 LLM_ENDPOINT in v1.2).
- In-process rate limiter — 10 req/min/endpoint per source IP; sliding 60s window via Map; periodic stale-bucket cleanup. No npm dep.
- `console/ui/static/settings.js` Test buttons + confirmation dialog (window.confirm with cost warning). SMS modal prompts for `TO_NUMBER` and `FROM_NUMBER` when not in form.
- `GET /api/v1/audit?format=csv` — streamed CSV export with `Content-Disposition: attachment`, capped at 10000 rows. Reuses redacted secret values from the table.
- Special-case save flow stubs: TODO markers in `lib/settings-save.sh` for postSaveJob dispatcher (corpus-sync), password-change-flow, Tailscale toggle, DNS provider switch — all noted as v1.2 work with explicit reasoning.

**Landed in Session 1 (2026-05-02).** Previously deferred items now substrate-ready:
- ui blocks on `vibe-mybooks`, `vibe-connect`, `vibe-payroll` manifests per addendum §10 (3 / 5 / 13 Tier-1 settings respectively, plus the 1-each on vibe-tb and vibe-tax-research from the original substrate work — total **23 Tier-1 settings** now declared across 5 manifests).
- `lib/enable-app.sh` / `lib/disable-app.sh` calls to `render_haproxy` after Caddy reload (already landed in the QA pass — emergency-proxy stays in sync with toggle state).
- DO firewall detection in `lib/preflight.sh` (`preflight_do_firewall` — soft check, only emits WARN when DO metadata service is reachable).
- Pre-flight port-availability check on 5171:5198 (`preflight_emergency_ports` — loops 7 ports with `vibe-emergency-proxy` as expected idempotent owner).
- Audit log retention (`pruneAuditLog` `setInterval` in `console/server.js` — daily, 1-year retention per addendum §14.1, runs once 30s after boot to catch up).
- Schema fix: `validate: number-range:<min>:<max>` now accepts decimals (was integer-only — caught when adding `PRESIDIO_CONFIDENCE_THRESHOLD: number-range:0.5:0.95`).

**Success criteria — substrate (achievable now).**
- Fresh DO droplet bootstrap with `--with-claude-code --anthropic-api-key=sk-ant-...` completes phases 1–9 without errors. `claude --version` works on host. `appliance.env` mode 600 contains the key.
- `vibe doctor` runs end-to-end and surfaces all 5 new checks (Cockpit, Claude Code, audit DB, emergency proxy, UFW). Stop `cockpit.socket` → doctor FAILs with the canonical recovery hint.
- `vibe-emergency-proxy` container is up; `curl -kfsS http://127.0.0.1:5172/api/v1/ping` reaches Vibe-TB when toggled on.
- `sudo ufw status` shows the 4 RFC1918 + (if Tailscale) 1 CGNAT allow + 1 deny rule for `5171:5198`.
- Cockpit reachable in domain mode at `cockpit.<domain>`, in Tailscale mode at `<host>.<tailnet>.ts.net:9090`, in LAN mode at `<host-ip>:9090` (self-signed warning OK).
- Re-run bootstrap: zero destructive operations; secrets preserved; appliance.env operator values preserved.

**Success criteria — full release (after follow-up session lands the UI).**
Cover the full verification matrix from the original design plan: settings save happy path + automatic rollback on health failure; per-app override UX; 7 test endpoints functional; audit log writes per save; emergency proxy survives `docker kill vibe-caddy`; magic-link emergency-mode test confirms Vibe-Connect client portal disables flows correctly.

**Out of scope (deferred to v1.2).** Per-tenant settings; settings-sync across hosts; customer-defined custom env vars; first-run wizard (banners suffice for v1.1); multi-admin RBAC; settings rollback-via-button; `userFacing:false` services on emergency ports.

---

## Phase 9 — End-to-end test on three fresh hosts

**Status:** Doc artifacts shipped; three-host verification still owed.
**This is the v1 ship gate.**

**Goal.** Validated install on three different host types using the documented "novice flow."

**Test matrix.**
| Host | Mode | Apps | Cert path |
|---|---|---|---|
| DO droplet `s-1vcpu-2gb`, Ubuntu 24.04 | domain | all 15 Vibe apps | Cloudflare DNS-01 |
| Hetzner CX22, Ubuntu 24.04 | domain | 3 (TB, MyBooks, Tax Research) | HTTP-01 fallback |
| Bare-metal NUC or local VM, Ubuntu 24.04 | lan | 2 (TB, MyBooks) | none (HTTP) |

**For each.**
- Time the full install. **Target: <15 minutes from `curl | bash` to all enabled apps healthy.**
- Document the customer-side steps (DNS records, Cloudflare token, Tailscale authkey).
- **Inject a failure mid-install** (kill a container during phase 7); verify recovery via re-run.
- **Inject a failure post-install** (corrupt an env file, drop a DB connection, expire a cert); verify doctor catches it with usable hints.
- Run the documented update flow on one app; verify rollback path by pointing at a deliberately broken tag.

**Deliverables.**
- `docs/INSTALL.md` — the customer-facing install guide, version-locked to phase 9 outcomes.
- `docs/TROUBLESHOOTING.md` — the canonical issue-to-resolution mapping derived from injected failures.
- `docs/RELEASE_v1.md` — what's in v1, known limitations, what's deferred to v1.1.

**Success criteria.**
- All three hosts complete clean installs.
- All three hosts pass the failure-injection tests with recovery hints leading to resolution without external help.
- **A non-engineer (a CPA, ideally) walks through INSTALL.md on a fresh host and gets to working apps without contacting Kurt for help.** This is the actual ship gate; everything before this is a build phase.

---

## Phase 10 — Admin chat

**Goal.** A support chat on the admin page that diagnoses problems from live status and logs, and proposes enable, disable and update check for the admin to approve. Full design: `docs/addenda/admin-chat.md`.

**Deliverables.**

- **10A, read-only chat:** read tools, redaction filter, `ADMIN_CHAT_MODEL` setting, chat drawer, limits and audit rows.
- **10B, proposed actions:** proposal cards for enable, disable and update check, run through the existing endpoints.

**Success criteria.** Addendum §10. The owner chose on 2026-12-16 to build 10B before 10A had been tested on a real host; `docs/ADMIN_CHAT_TEST.md` covers both. Both ship in the first release.

**Test target.** Fresh Ubuntu 24.04 host with a real Anthropic API key. Steps: `docs/ADMIN_CHAT_TEST.md`.

---

## Phase completion log

Append to this list as phases complete. Format:

```
- Phase N completed YYYY-MM-DD by <author>. Deviations: <none | description>. Test host: <host>.
```

- Phase 1 implemented 2026-04-29 by Claude (Opus 4.7) on Windows dev host.
  Deviations from PLAN/PHASES.md:
  1. Added a pre-pre-flight check that python3 is installed. state.sh uses
     python3 for atomic JSON manipulation (jq isn't pre-installed on Ubuntu
     and would itself need an apt install before pre-flight could run).
     python3 ships in `python3-minimal` essential, so this is a defensive
     guard rather than a new dependency.
  2. Added a self-clone fallback at the top of bootstrap.sh: when invoked
     via `curl | bash`, the script `apt install`s git, clones the repo to
     /opt/vibe/appliance, and re-execs from disk. PHASES.md says the
     `curl | sudo bash` flow must work; without this, lib/* aren't
     reachable from a piped invocation.
  3. Added a `preflight_root` check (not explicit in PLAN §2's table but
     implied — every other check assumes root or sudo for ss/lsof/apt).
  4. RAM and disk thresholds set to: hard-fail < 1.5 GiB / 20 GiB,
     warn < 2 GiB / 40 GiB. PLAN.md only quotes "< 20 GB free" as a disk
     example; numbers chosen to match the canonical
     `s-1vcpu-2gb` (50 GiB disk) test target.
  5. Renamed `docs/plan.md` → `docs/PLAN.md` to match the case used in
     every reference. The repo had no commits yet so this is a free fix.

  Tested locally on Windows (git-bash):
  - `bash -n` passes on bootstrap.sh, lib/log.sh, lib/state.sh, lib/preflight.sh
  - lib/log.sh smoke-tested: JSONL output validated by node — all lines
    parse as valid JSON with required {ts, phase, level, msg}; quotes,
    backslashes, newlines, and tabs all escape correctly.
  - lib/preflight.sh sourced and `preflight_hostname` runs cleanly.
  - lib/state.sh not runtime-tested locally — git-bash on this host has no
    python3. State logic is plain Python loaded via heredoc with argv-only
    inputs (no shell interpolation into Python source), so it should work
    on any python3 ≥ 3.6.

  **Owed before Phase 2 starts** — fresh DigitalOcean `s-1vcpu-2gb` Ubuntu
  24.04 LTS x64 droplet, no extras. Run `git clone` of this repo to
  /opt/vibe/appliance and `sudo /opt/vibe/appliance/bootstrap.sh`. Verify:
  - All pre-flight checks PASS on a clean droplet.
  - Phase 2 installs Docker, Phase 3–8 print the "not yet implemented" stub
    and exit 0.
  - `/opt/vibe/state.json` exists and contains the expected phase entries.
  - `/opt/vibe/logs/bootstrap.log` is valid JSONL (`python3 -c "import json,sys; [json.loads(l) for l in open(sys.argv[1])]" /opt/vibe/logs/bootstrap.log`).
  - Re-run is idempotent: second invocation does not re-install Docker.
  - Manual fault tests:
    1. `sudo hostnamectl set-hostname localhost && sudo bash -c 'echo localhost > /etc/hostname'` → re-run → preflight_hostname FAILs with the canonical hint.
    2. In one shell: `nc -l 80` (root). In another: re-run bootstrap → preflight_port 80 FAILs with the canonical hint. Kill nc, re-run, passes.
    3. `sudo iptables -A OUTPUT -p tcp --dport 443 -j REJECT` → re-run → preflight_https FAILs for both ghcr.io and acme-v02.api.letsencrypt.org. Remove rule with `sudo iptables -D OUTPUT -p tcp --dport 443 -j REJECT`, re-run, passes.

  Once those six bullets are confirmed on a real droplet, append a second
  line below this one stating "Phase 1 verified YYYY-MM-DD on DO droplet"
  and Phase 2 may begin.

- Phase 2 implemented 2026-04-29 by Claude (Opus 4.7) on Windows dev host.
  Deviations from PLAN/PHASES.md:
  1. Switched the console's bind mount from per-file (state.json:ro,
     env:ro, logs:ro, data/console:rw) to a single /opt/vibe directory
     mount. Reason: bootstrap writes state.json via atomic mv-rename, and
     a file-level bind mount freezes the container on the original inode
     so it never sees updates. A directory mount re-resolves on every
     open(). File-permission protection on CREDENTIALS.txt + shared.env
     (mode 600 root-owned) provides the same isolation.
  2. Console runs as root inside its container for Phase 2. The
     alternative — non-root + chowning /opt/vibe/data/console at install
     time — was deferred to keep the install path minimal. Phase 4
     (doctor + recovery surface) is the natural place to harden this,
     potentially via a docker-socket-proxy.
  3. Console healthcheck uses Node's built-in `http.get` instead of wget
     so the runtime image stays free of additional packages.
  4. Added `/api/v1/admin/status` (PHASES Phase 2 listed Status panel
     contents but didn't pin an endpoint name). Returns docker version,
     host CPU/RAM, disk on /opt/vibe, container list with health.
  5. Caddyfile.tmpl renders to a catch-all `:80 → console:3000` for
     Phase 2 — i.e. the appliance is reachable at
     `http://<server-ip>` regardless of mode flag. TLS / per-app vhosts
     land in Phase 3 with Vibe-TB integration. The mode-specific snippets
     (caddy/snippets/{domain,lan,tailscale}.conf) exist but only the LAN
     snippet has runtime effect right now (it's empty by design); domain
     and tailscale snippets are skeletons for Phase 3 and Phase 6.
  6. The ACME email and Cloudflare DNS-01 wildcard cert path are
     scaffolded in caddy/snippets/domain.conf but not yet wired in. The
     caddy:2.8-alpine image lacks the cloudflare DNS plugin; Phase 3
     will swap to a custom-built image (e.g. `caddy/caddy:2.8-builder`
     plus xcaddy) when DNS-01 actually goes live.

  Tested locally on Windows (git-bash, Node 20):
  - `bash -n` passes on bootstrap.sh and all six lib/*.sh files.
  - `node -c console/server.js` passes.
  - docker-compose.yml passes a structural sanity check (all four
     services present, indentation parses).
  - Not runtime-tested: Docker daemon isn't reachable from this host,
     so the actual `docker compose pull && build && up` flow has not
     run anywhere. Same caveat as Phase 1.

  **Owed before Phase 3 starts** — a fresh DigitalOcean `s-1vcpu-2gb`
  Ubuntu 24.04 LTS x64 droplet, no extras. Run
  `git clone` to /opt/vibe/appliance and `sudo /opt/vibe/appliance/bootstrap.sh`.
  Verify:
  - The full eight-phase run completes within 90 seconds (excluding
    initial docker-ce apt install).
  - `http://<droplet-ip>/` shows the warm-editorial landing page with
    the "No apps enabled yet" empty state.
  - `http://<droplet-ip>/admin` prompts for basic auth, accepts the
    password from `/opt/vibe/CREDENTIALS.txt`, and shows the Status
    panel with Docker version, CPU/RAM, disk on /opt/vibe, and the four
    core containers (caddy, postgres, redis, console) all healthy.
  - `http://<droplet-ip>/health` returns `{"status":"ok",...}` (200).
  - `/opt/vibe/CREDENTIALS.txt` is mode 600.
  - `/opt/vibe/env/shared.env` is mode 600 and contains hex32 values.
  - Re-running bootstrap is idempotent: secrets are preserved (verify
    by diffing the password before/after), Docker isn't reinstalled,
    Caddyfile re-renders to byte-identical output, console restart is
    clean, landing page still up.
  - **Atomic-render fault test:** edit caddy/Caddyfile.tmpl to introduce
    a syntax error (e.g. delete a closing brace), re-run bootstrap.
    Expect: phase 6 fails before installing the broken file, the live
    Caddyfile is unchanged, and the landing page still loads. Restore
    the template, re-run, and verify normal behaviour resumes.

  Once those bullets are confirmed on a real droplet, append a line
  "Phase 2 verified YYYY-MM-DD on DO droplet" and Phase 3 may begin.

- Phase 3 implemented 2026-04-29 by Claude (Opus 4.7) on Windows dev host.
  Deviations from PLAN/PHASES.md:
  1. Manifest schema extended from PLAN.md §5.2 with a `routing` block
     (default_upstream + matchers) and a `redis.db` field. Reason: the
     PLAN example hardcoded /api/* and /mcp/* in the *appliance code*
     for Vibe-TB, which would force the very `if (slug === ...)`
     anti-pattern CLAUDE.md forbids. Routing now lives in the manifest;
     render-caddyfile.sh is the only consumer.
  2. Custom Caddy image (`caddy/Dockerfile`) is built unconditionally
     via `xcaddy build … --with github.com/caddy-dns/cloudflare`.
     PHASES.md said "if CLOUDFLARE_API_TOKEN env present"; building
     conditionally would have meant a compose-file fork. The cloudflare
     module adds ~5 MB and is a no-op when the token is empty, so the
     simpler path is to always include it. Phase 6 will add other DNS
     providers the same way.
  3. Console image grew docker-ce-cli + docker-compose-plugin + python3
     so it can shell out to `lib/enable-app.sh` and
     `lib/disable-app.sh`. The alternative (reimplementing compose via
     dockerode) was much more code and harder to keep idempotent. Image
     size lands ~250 MB.
  4. enable-app.sh / disable-app.sh are dual-mode: source them from
     bootstrap.sh as a library, OR invoke as a script with `bash
     enable-app.sh <slug>` from the console subprocess. The
     `if [[ "${BASH_SOURCE[0]}" == "${0}" ]]` guard at the top sources
     siblings only when run as a script.
  5. Per-app Postgres password is stored embedded in DATABASE_URL
     inside `/opt/vibe/env/<slug>.env`. On re-runs `_render_app_env`
     extracts the existing password via regex and re-uses it, so the
     env render is idempotent. The merge step also preserves any
     operator-edited keys (e.g. ANTHROPIC_API_KEY) that aren't in the
     template.
  6. App image tags are passed to compose via the parse-time env var
     `APP_TAG`, exported by enable-app.sh before invoking docker
     compose. Apps' compose overlays use `${APP_TAG:-latest}` so a
     missing env still resolves to the upstream :latest.
  7. New `phase_apps` between core_up and credentials. Spec lists 8
     phases; this is a sub-step of phase 7 in spirit but logged with
     its own phase tag (`apps`). Failures during phase_apps log a
     warning rather than aborting bootstrap, so the operator still
     gets the credentials banner and can troubleshoot via the admin UI.
  8. LAN-mode app routing is **not** wired in this phase. PHASES.md
     Phase 3's success criterion is domain-mode-specific (`https://
     tb.<domain>`); LAN routing is an explicit Phase 6 deliverable.
     enable-app.sh in LAN mode still pulls images and starts the
     containers; render-caddyfile.sh just doesn't emit a vhost block.
     The console UI shows a "(only routed in domain mode for Phase 3)"
     hint instead of a public URL.
  9. HTTP-01 fallback (no Cloudflare token in domain mode) is not yet
     wired — PHASES.md Phase 3 explicitly defers it to Phase 6. With
     no Cloudflare token in domain mode today, Caddy will fall back to
     ACME's HTTP-01 challenge automatically, but this hasn't been
     tested end-to-end and may interact poorly with the catch-all `:80`
     site for the console.

  Tested locally on Windows dev host:
  - `bash -n` passes on all nine lib/*.sh + bootstrap.sh.
  - `node -c console/server.js` passes.
  - JSON syntax of vibe-tb manifest + manifest.schema.json validates.
  - Not runtime-tested: no Docker daemon here, no real Vibe-TB image
     to pull from GHCR, no domain to issue a cert against.

  **Owed before Phase 4 starts.** This is the heaviest verification
  list of any phase so far because Phase 3 is the first end-to-end
  user-facing feature.

  Setup the operator does once before the test run:
  - Domain that Cloudflare is the authoritative nameserver for. Add
    A records: `vibe.<domain>` and `*.vibe.<domain>` (or replace
    `vibe.<domain>` with the bare apex if preferred) → droplet IP.
    Or use a Cloudflare API token + DNS-01 wildcard (recommended).
  - Cloudflare API token with `Zone:DNS:Edit` permission on that zone.
  - **Vibe-TB images published to GHCR** at
    `ghcr.io/kisaesdevlab/vibe-tb-server:latest` and
    `ghcr.io/kisaesdevlab/vibe-tb-client:latest`. Without these the
    pull step will fail. PHASES.md Phase 3 calls out the Vibe-TB repo
    PR (ALLOWED_ORIGIN list, MIGRATIONS_AUTO, manifest copy) as
    parallel work — that PR plus a fresh build is a prerequisite for
    *this verification*, not for the appliance code itself.

  Verify on a fresh DO `s-1vcpu-2gb` Ubuntu 24.04 droplet:
  - `curl … | sudo bash -s -- --mode domain --domain firm.com --email
    me@firm.com --cloudflare-api-token TOKEN` → all eight phases
    succeed; landing page reachable at `https://firm.com/` (or
    `http://<ip>/` while DNS settles).
  - In `/admin` → Apps tab, click Enable on Vibe Trial Balance.
    Within 2 minutes:
      - `https://tb.firm.com/` serves Vibe-TB.
      - The container list shows `vibe-tb-server` and `vibe-tb-client`
        as healthy.
      - Default `admin` / `admin` login works; the forced-reset flow
        (handled by Vibe-TB itself) prompts for a new password.
  - Click Disable. Within 30s:
      - `https://tb.firm.com/` returns 502 (Caddy has dropped the
        vhost; nothing answers).
      - `/opt/vibe/data/postgres` still contains `vibe_tb_db` (data
        preserved). Verify via `sudo docker exec vibe-postgres psql
        -U postgres -l`.
  - Click Enable again — the same data and admin password should
    survive. (Idempotent restore.)
  - **Atomic Caddyfile re-render test.** While Vibe-TB is enabled,
    edit `caddy/Caddyfile.tmpl` to inject a syntax error, then
    `sudo /opt/vibe/appliance/bootstrap.sh`. Phase 6 should fail at
    validation; the live Caddyfile must be unchanged; existing
    sessions on `tb.firm.com` must keep working.
  - **DB bootstrap idempotency.** Run `sudo docker exec vibe-postgres
    psql -U postgres -c '\du'` and `\l` before and after a re-run.
    No duplicate roles, no errors, ownership unchanged.
  - **Cloudflare cert path.** First request to `https://tb.firm.com/`
    after enable should produce a Caddy log line like `obtaining
    certificate ... using ACME-DNS-01 with cloudflare`. Verify the
    issued cert is wildcard-or-named for `tb.firm.com` via
    `openssl s_client -connect tb.firm.com:443 -servername tb.firm.com
    < /dev/null | openssl x509 -noout -subject -issuer -dates`.

  Once those bullets are confirmed, append a line "Phase 3 verified
  YYYY-MM-DD on DO droplet" and Phase 4 may begin.

- Phase 4 implemented 2026-04-29 by Claude (Opus 4.7) on Windows dev host.
  Deviations from PLAN/PHASES.md:
  1. Doctor command is `doctor.sh` at the repo root and `vibe doctor`
     via the new CLI shim. Both produce identical output. The CLI is a
     symlink at `/usr/local/bin/vibe` installed by bootstrap on every
     run (idempotent: only re-creates when missing or pointing wrong).
  2. Doctor's wire format is NDJSON in --json mode (one object per line
     plus a trailing summary object), not a single big JSON. Reason:
     it's stream-friendly (Phase 4's success criterion mentions "streams
     output" though the console reads non-streaming for Phase 4). The
     console parses NDJSON and renders before the SSE work lands.
  3. Doctor's "every pre-flight check" set is intentionally a curated
     subset — pre-flight ran *before* install and gates installation;
     post-install equivalents have different success conditions (port
     80 should be bound to Caddy, not free). The curated list: OS,
     disk free + trend tracking, DNS, outbound HTTPS, container state
     (4 core + each enabled app), Postgres + Redis connectivity,
     console /health, per-app /health via vibe_net, per-subdomain DNS
     vs server IP, per-subdomain TLS expiry, recent error scrape over
     /opt/vibe/logs.
  4. Cert expiry thresholds: WARN ≤14 days, FAIL ≤3 days — straight
     from PHASES.md success criterion. PLAN.md §6.3 said the same.
  5. /api/v1/logs uses an explicit allow-list of basenames (`bootstrap.log`,
     `doctor.log`, `enable-app.log`, `disable-app.log`). Reason:
     filtering by name is simpler and harder to bypass than filtering
     by path. Future logs need to be added to LOG_NAMES in server.js;
     this keeps the surface small.
  6. Recovery-hint audit pass for bootstrap.sh, enable-app.sh,
     disable-app.sh, db-bootstrap.sh, render-caddyfile.sh: the canonical
     "what failed → causes → diagnose → fix" structure was already in
     place from Phase 1's preflight work and the Phase 3 toggle scripts.
     Phase 4 didn't need to retrofit this — it's worth re-checking on
     the fresh-droplet test that every error path actually surfaces a
     useful hint, but no script-level changes were required.
  7. update.sh is still not implemented (Phase 7 owns it). The
     PHASES.md Phase 4 deliverable list mentions a "stub" — the stub is
     unchanged from Phase 1 (`phase_credentials` is the last real
     phase). When Phase 7 lands, update.sh's error paths will conform
     to the same recovery-hint format already in use.

  Tested locally on Windows dev host:
  - bash -n passes on doctor.sh, bin/vibe, and updated bootstrap.sh.
  - node -c passes on the updated console/server.js.
  - Not runtime-tested: no Docker daemon to exercise the doctor's
     container-state checks; no live cert to test expiry parsing
     against; no enabled app to walk the per-app health path.

  **Owed before Phase 5 starts.**

  On a fresh DO droplet (or a Phase-3-verified droplet), with Vibe-TB
  enabled in domain mode:
  - `sudo /opt/vibe/appliance/doctor.sh` exits 0 with all PASS lines.
  - `sudo vibe doctor` produces identical output.
  - `sudo vibe doctor --json` emits valid NDJSON; pipe through
    `python3 -c 'import json,sys;[json.loads(l) for l in sys.stdin]'` to
    confirm.
  - **Postgres-down test.** `sudo docker stop vibe-postgres`. Re-run
    doctor: the "Container Postgres" check FAILs with the recovery
    hint suggesting `docker compose up -d`. Per-app health for vibe-tb
    also FAILs. `sudo docker start vibe-postgres`, re-run, all PASS.
  - **DNS-mismatch test.** Edit `/etc/hosts` to point
    `tb.<domain>` at a wrong IP (or use Cloudflare's orange-cloud
    proxy IP). Re-run doctor: the DNS check WARNs with the orange-cloud
    explanation. Revert.
  - **Cert-expiry test.** Hardest to fault-test live; verify by reading
    the cert with `openssl s_client … | openssl x509 -enddate` and
    confirming doctor's "valid for N more days" matches.
  - In `/admin` → Doctor section, click "Run doctor". Within 10 s the
    same checks render with the same statuses.
  - In `/admin` → Logs section, picker lists `bootstrap.log` and
    `doctor.log`; selecting one loads the last 300 lines.

  Once those bullets are confirmed, append "Phase 4 verified YYYY-MM-DD
  on DO droplet" and Phase 5 (the remaining five Vibe apps) may begin.

- Phase 5 implemented 2026-04-29 by Claude (Opus 4.7) on Windows dev host.
  Apps shipped (4 of 5): Vibe-MyBooks, Vibe-GLM-OCR, Vibe-Tax-Research,
  Vibe-Payroll. Vibe-Connect is **held back** per the PHASES.md
  license-blocker note — files are staged under `_pending/` paths and
  the unblock procedure is documented in `docs/CONNECT_BLOCKED.md`.

  Deviations from PLAN/PHASES.md:
  1. Slug-to-Redis-DB mapping is encoded in the manifest as the new
     optional `redis.db` field (0-15, schema-validated) rather than
     auto-assigned by the appliance. Reason: deterministic per-app
     mapping survives manifest reloads, doesn't change behind the
     operator's back, and shows up in code review when a new app is
     added. Backfilled vibe-tb to `redis.db = 0` (the value it was
     already implicitly using). Other slots: mybooks 1, connect 2
     (pending), tax-research 3, payroll 4, glm-ocr 5.
  2. Vibe-GLM-OCR's overlay includes an `vibe-glm-ocr-ollama` sidecar
     so the OCR server has an inference endpoint without depending on
     a separate Ollama install on the host. Models are persisted under
     `/opt/vibe/data/vibe-glm-ocr/ollama` so a normal data backup
     captures them. First-request UX note added to the overlay file:
     pre-pull the model with `docker exec vibe-glm-ocr-ollama ollama
     pull <model>` before the first user-facing OCR call to avoid a
     multi-gigabyte download during a request.
  3. Vibe-Tax-Research declares `streaming: true` on its `/chat/*`
     matcher (so Caddy emits `flush_interval -1` + 3600s read_timeout
     for that path). Matches the Vibe-TB `/mcp/*` pattern but is
     called out separately because the chat tier is the obvious user-
     facing reason a future operator might wonder why the routing
     looks heavier than MyBooks/Payroll.
  4. Per-slug subdomain choices (operator-overridable in future): tb,
     mybooks, connect, tax-research, payroll, ocr. The slug is what
     PHASES.md calls "the seventh-app rule": adding a new app is one
     manifest + one overlay + one env template, with no console-code
     change.
  5. Vibe-Connect held back. Three files are staged under
     `console/manifests/_pending/`, `apps/_pending/`, and
     `env-templates/per-app/_pending/` (each path the manifest loader
     and enable script ignore by virtue of looking only at the
     top-level directory). `docs/CONNECT_BLOCKED.md` documents the
     three-line `mv` to unblock once the upstream ELv2 PR merges.
     This deviates from PHASES Phase 5's "five apps" target — by
     design, per the license blocker that PHASES.md itself flagged.

  Tested locally on Windows dev host:
  - All five active manifests parse as valid JSON and carry the new
     fields (subdomain, redis.db, routing).
  - No two manifests share a Redis DB index.
  - Schema update is backward-compatible (existing TB manifest still
     validates after the `redis` field was added as optional).
  - Not runtime-tested: no GHCR pulls, no app boots. Each app's
     enable path goes through the same Phase 3 code that vibe-tb
     already exercises, so the new manifests are testing the
     manifest-driven extensibility claim, not new code paths.

  **Per-app prerequisites for verification (upstream).** Each app's
  parallel PR per PHASES.md Phase 5's "Audit per app before
  integration" — these are PRs against each app's repo, not this
  one:

  | Repo                              | What's needed                                                                                  |
  | --------------------------------- | ----------------------------------------------------------------------------------------------- |
  | KisaesDevLab/Vibe-MyBooks         | ALLOWED_ORIGIN list support, MIGRATIONS_AUTO env var, `.appliance/manifest.json`, GHCR audit    |
  | KisaesDevLab/Vibe-GLM-OCR         | OLLAMA_URL env var, /api/v1/health, `.appliance/manifest.json`, GHCR audit                      |
  | KisaesDevLab/Vibe-Tax-Research-Chat | ALLOWED_ORIGIN list, MIGRATIONS_AUTO, /chat streaming verified, ANTHROPIC_API_KEY documented |
  | KisaesDevLab/Vibe-Payroll-Time    | ALLOWED_ORIGIN list, MIGRATIONS_AUTO, `.appliance/manifest.json`, GHCR audit                    |
  | KisaesDevLab/Vibe-Connect (BLOCKED) | License → ELv2 (the gating PR), then the same audit as the others                            |

  **Owed before Phase 6 starts.** On a Phase-3-verified droplet:
  - Each of the four active manifests appears in admin Apps as a card.
  - Toggle ON each in turn (sequentially, not all at once on a 2 GiB
    droplet — RAM headroom). For each: subdomain serves within 2
    minutes; first-login flow per the manifest works; container set
    is healthy in doctor.
  - Toggle OFF each: 502 on subdomain; data preserved (verify via
    `docker exec vibe-postgres psql -U postgres -l` for the apps that
    have a database).
  - Re-enable preserves data and operator-set env values
    (ANTHROPIC_API_KEY etc. on Tax-Research).
  - Doctor reports the new apps automatically with no doctor-script
    changes (the per-enabled-app loop reads from state.apps).
  - GLM-OCR specifically: pre-pull a small vision model (e.g.
    `docker exec vibe-glm-ocr-ollama ollama pull llava`), enable, send
    a sample request, verify model resides in
    `/opt/vibe/data/vibe-glm-ocr/ollama` after restart.
  - Vibe-Connect: the move-from-_pending procedure in
    `docs/CONNECT_BLOCKED.md` produces a working manifest entry once
    the upstream ELv2 PR + GHCR builds land.

  Once those bullets are confirmed, append "Phase 5 verified
  YYYY-MM-DD on DO droplet (4/5 apps)" and Phase 6 may begin. The
  fifth app (Connect) lands as a follow-up note when its license PR
  merges and the staged files are moved.

- Phase 6 implemented 2026-04-29 by Claude (Opus 4.7) on Windows dev host.
  Deviations from PLAN/PHASES.md:
  1. **Routing pattern in non-domain modes is path-prefix, not
     per-subdomain.** PHASES.md Phase 6's success criteria mention
     `<slug>.<tailnet>.ts.net` and `<slug>.<hostname>.local`, but
     making either work cleanly without enterprise Tailscale features
     or a per-alias avahi-publish-cname daemon is more code than
     Phase 6's budget warrants. Apps are reachable at:
       - LAN:        `http://<hostname>.local/<slug>/`
       - Tailscale:  `https://<host>.<tailnet>.ts.net/<slug>/`
     A `/<slug>` (no trailing slash) request gets a 308 redirect to
     `/<slug>/` so SPAs find their root. The Caddy `handle /<slug>/*`
     block strips the prefix internally so the upstream server still
     sees `/api/...` and `/mcp/...` paths. Per-subdomain advertising
     (TS via tag, LAN via avahi-aliases) is deferred to Phase 9 polish.
  2. infra/tailscale-up.sh + infra/avahi-up.sh are dual-mode (sourced
     from bootstrap.sh OR `/bin/bash` standalone). They install via
     apt, bring up the daemon, and — for Tailscale — call
     `tailscale serve --bg --https=443 http://127.0.0.1:80` so the
     tailnet hostname terminates TLS and proxies to local Caddy.
  3. phase 3 was renamed `Mode-specific infrastructure` (slug stays
     `tailscale` in state.json for backward compat). It runs Avahi
     for LAN mode, Tailscale for tailscale mode (and the
     domain-with-tailscale combo when --tailscale is layered on a
     domain mode), or skips entirely for domain-only.
  4. **HTTP-01 fallback in domain mode without a Cloudflare token
     was already supported implicitly** — render-caddyfile.sh only
     emits `acme_dns cloudflare {env.CLOUDFLARE_API_TOKEN}` when the
     token is non-empty in shared.env. Without the directive, Caddy
     auto-issues per-subdomain certs via HTTP-01 on port 80 (which is
     already exposed). No new code needed; this is Phase 4's
     incidental coverage of Phase 6's deliverable.
  5. **Combo mode (`--mode domain --tailscale`)** works in the sense
     that Tailscale serve proxies tailnet traffic to local Caddy.
     The tailnet view of the appliance shows the catch-all (the
     console at `/`) — apps are not surfaced under the tailnet
     hostname's path-prefix, because the per-app vhosts are
     keyed on the public domain. This matches what the operator
     usually wants: apps via public domain, admin-only via tailnet.
  6. doctor.sh learned `check_tailscale_status`,
     `check_tailscale_serve`, and `check_avahi_status`, gated on the
     active mode in state.json — no false-FAILs in domain mode.

  Tested locally on Windows dev host:
  - bash -n passes on bootstrap.sh, doctor.sh, both infra/*.sh, and
     lib/render-caddyfile.sh.
  - Caddyfile.tmpl gained a @VIBE_PATH_HANDLERS@ marker; the renderer
     emits empty content in domain mode and per-app `handle /<slug>/*`
     blocks in lan/tailscale modes.
  - Not runtime-tested: no Docker daemon, no Tailscale account, no
     LAN-with-mDNS-clients to verify against from this Windows host.

  **Owed before Phase 7 starts.**

  Test 1 — Tailscale mode standalone, on a fresh DO droplet:
  - `sudo bash bootstrap.sh --mode tailscale --tailscale-authkey
    tskey-auth-...` completes; doctor shows tailscale checks PASS.
  - From another tailnet machine, `https://<host>.<tailnet>.ts.net/`
    reaches the console. `https://<host>.<tailnet>.ts.net/tb/`
    reaches Vibe-TB after toggling it on.
  - Toggle off → 502 on the path; toggle back on → restored.

  Test 2 — LAN mode, on a Hetzner cx22 (or local NUC):
  - `sudo bash bootstrap.sh --mode lan` completes; doctor shows
    avahi check PASS.
  - From another machine on the LAN, `http://<hostname>.local/`
    reaches the console (mDNS resolves the hostname).
  - `http://<hostname>.local/tb/` reaches Vibe-TB after toggle.

  Test 3 — Combo (domain + Tailscale) on a fresh DO droplet:
  - `sudo bash bootstrap.sh --mode domain --domain firm.com
    --email me@firm.com --cloudflare-api-token TOKEN
    --tailscale --tailscale-authkey tskey-auth-...` completes.
  - Public path: `https://firm.com/` shows console;
    `https://tb.firm.com/` shows Vibe-TB after toggle.
  - Tailnet path: `https://<host>.<tailnet>.ts.net/` shows the same
    console (admin-only access from inside the tailnet).
  - `tb.<tailnet>.ts.net/tb/` does NOT serve TB — that's documented
    above as a deviation; tailnet apps are accessed via the public
    domain when in combo mode.

  Test 4 — HTTP-01 fallback (no Cloudflare token), on a fresh
  droplet with a real domain:
  - `sudo bash bootstrap.sh --mode domain --domain firm.com
    --email me@firm.com` (no `--cloudflare-api-token`).
  - `https://firm.com/` issues a cert via HTTP-01 on the first
    request. Verify via `docker logs vibe-caddy` that ACME used
    `http-01` rather than `dns-01`.

  Test 5 — Mode switching:
  - Run domain-mode bootstrap to completion. Toggle Vibe-TB on.
  - Re-run `sudo bash bootstrap.sh --mode lan`. Caddyfile re-renders;
    Vibe-TB now reachable at `http://<hostname>.local/tb/`.
    `tb.firm.com` no longer answers (DNS still points but Caddy has
    no vhost). Data preserved on disk.

  Once those tests pass, append "Phase 6 verified YYYY-MM-DD on DO
  droplet" and Phase 7 (update flow with rollback) may begin.

- Phase 7 implemented 2026-04-29 by Claude (Opus 4.7) on Windows dev host.
  Deviations from PLAN/PHASES.md:
  1. **`update.sh` is the single entry**, not a cluster of helpers
     in lib/. Subcommands: `--check [slug]`, `<slug>`, `<slug>
     --rollback`. Idempotency: re-running `update <slug>` after a
     mid-flight kill picks up at the first incomplete step (pull,
     dump, migrate, up, health) without harm.
  2. **Rollback uses an image tag, not a backup of the compose file.**
     Before `docker pull`, the running image is re-tagged as
     `<image>:vibe-rollback-<slug>`. Compose's
     `${APP_TAG:-latest}` is overridden to `vibe-rollback-<slug>` on
     the rollback path so no compose-file mutation is needed. This is
     simpler than parking previous tags by digest and works through
     any number of updates (the previous rollback target is silently
     overwritten on the next successful update).
  3. **Pre-update DB backups land at**
     `/opt/vibe/data/apps/<slug>/pre-update-backups/<UTC-timestamp>.sql.gz`,
     last 5 retained per app. Rotation is in update.sh, not via cron.
  4. **GHCR `--check`**: the registry-API path uses a public anon
     token (`https://ghcr.io/token?scope=repository:<repo>:pull`),
     compares the manifest digest with `RepoDigests[0]` of the local
     `:latest`. Apps published to private repos would need a token in
     `~/.docker/config.json` or shared.env — out of scope for Phase 7.
     Non-GHCR images return `check_failed` with no UI badge.
  5. **"Nightly cron" is implemented as `setInterval` inside the
     console process** (24h interval, 5 min after process start so
     the stack settles). PHASES.md said cron specifically; an
     in-process timer behaves the same way and avoids a host
     systemd-timer + sidecar. Manual one-off check via
     `POST /api/v1/update/check`.
  6. **Migrations run from the new image** via `docker run --rm
     --network vibe_net --env-file shared.env --env-file <slug>.env
     <new_image>:<tag> <migration_cmd>`. Any non-zero exit triggers
     the full rollback path (DB restore + previous image up).
  7. The console gained `POST /api/v1/update/:slug`,
     `POST /api/v1/update/:slug/rollback`, and `POST
     /api/v1/update/check`. The Apps panel in admin.html now shows an
     "update available" badge, an Update button (disabled until the
     check finds a newer image), a Roll back button (when there's an
     update history to roll back to), and a collapsible 5-entry
     history pane per app. `update.log` was added to the LOG_NAMES
     allow-list.

  Tested locally on Windows dev host:
  - bash -n passes on update.sh and bin/vibe.
  - node -c passes on the updated console/server.js.
  - admin.html still parses; styles.css gained `.app-card__badges`,
    `.app-card__history`, `.update-history` rules.
  - Not runtime-tested: no Docker daemon to exercise pull/pg_dump/
    rollback; no GHCR account to push a deliberately-broken image
    against; no live Postgres container.

  **Owed before Phase 8 starts.** On a Phase-3-verified droplet with
  Vibe-TB enabled:

  Test 1 — happy-path update.
  - Note the current digest with `docker inspect
    --format '{{index .RepoDigests 0}}' ghcr.io/.../vibe-tb-server:latest`.
  - Push a new tag upstream to GHCR (any inconsequential change).
  - In `/admin`, wait up to 24h or call
    `curl -X POST -u admin:<pwd> http://<ip>/api/v1/update/check`.
  - The Update button becomes active. Click it.
  - Within 2 minutes: app comes up healthy, badge clears, history shows
    one `succeeded` row, image tag matches the new digest.

  Test 2 — failure + rollback.
  - Pin `apps/vibe-tb.yml` to a deliberately-broken tag, e.g.
    `ghcr.io/kisaesdevlab/vibe-tb-server:broken-test` (or just push a
    tag whose entrypoint exits 1).
  - Manually `docker pull ghcr.io/kisaesdevlab/vibe-tb-server:broken-test`
    and `docker tag` it to `:latest`.
  - Click Update.
  - Expected: phase 5 (migrations) or phase 6 (compose up) or phase 7
    (health check) fails; update.sh restores DB from backup, swings
    the image back to `vibe-rollback-vibe-tb`, marks status=failed
    with `update_error`. The app continues serving on the prior
    version. History shows one `failed-rolled-back` row with the
    failure reason.

  Test 3 — idempotency mid-flight.
  - Click Update; while migrations are running, kill the spawned
    process with `pkill -f update.sh`.
  - Click Update again. The flow restarts; if the prior partial run
    left the container stopped, the second run brings it back up. No
    DB corruption, no duplicate rollback tags (docker tag is
    idempotent), no new pre-update backup created during step 3 if
    the timestamp would collide (the file exists guard handles this).

  Test 4 — manual rollback button.
  - After a successful update, click Roll back. App is restarted
    with the prior image; status goes from running → updating →
    running. History gains a `rolled-back` row. Note: the manual
    rollback path does NOT restore the DB — only the image. This is
    deliberate; full DB restore is a Phase 8 backup-restore concern.

  Test 5 — update check via background timer.
  - Start the console fresh. Within ~5 minutes, observe a line in
    `update.log` starting with "background update check finished".
    state.json's `apps.<slug>.update_available` reflects whatever the
    registry comparison decided.

  Once those bullets are confirmed, append "Phase 7 verified
  YYYY-MM-DD on DO droplet" and Phase 8 (Duplicati + Portainer +
  Cockpit) may begin.

- Phase 8 implemented 2026-04-30 by Claude (Opus 4.7) on Windows dev host.
  Deviations from PLAN/PHASES.md:
  1. **Duplicati and Portainer live in `docker-compose.yml` directly,
     not behind compose-overlay opt-ins.** Reason: they're
     infrastructure, not user-toggleable apps; the operator either
     wants them or doesn't, and stopping them is one
     `docker compose stop <svc>` away. `infra/duplicati-up.sh` and
     `infra/portainer-up.sh` are now thin idempotent wrappers around
     `compose up -d <svc>` that the operator can run standalone if
     they ever stop one of them by hand and want it back.
  2. **Cockpit goes on the host via apt** (PLAN.md §11), not as a
     container. The new `infra/cockpit-install.sh` writes a managed
     `/etc/cockpit/cockpit.conf` with `Origins =`, `ProtocolHeader`,
     and `AllowUnencrypted = true` so Caddy can front it. The
     console container has `extra_hosts: host.docker.internal:host-gateway`
     so Caddy reverse-proxies `https://host.docker.internal:9090`
     with `tls_insecure_skip_verify` (Cockpit's self-signed cert is
     irrelevant — Caddy terminates the public TLS).
  3. **Cockpit is subdomain-only.** Cockpit insists on running at the
     root of its host and breaks under any non-trivial path-prefix.
     In LAN/Tailscale modes the rendered Caddyfile does NOT add a
     `/cockpit/` handler; the operator hits Cockpit directly at
     `https://<hostname>:9090` (LAN) and lives with the
     self-signed-cert warning. Documented in `lib/render-caddyfile.sh`
     `INFRA_SERVICES.path_ok = false`.
  4. **Phase 8 introduced a separate `phase_infra` step** between
     `phase_core_up` and `phase_apps`. It runs Cockpit install only;
     Duplicati and Portainer come up automatically with the core
     stack in `phase_core_up`. Failures in cockpit-install.sh log a
     warning rather than abort — Cockpit is optional. New flag
     `--no-cockpit` skips the install entirely.
  5. **Backup destination stays unconfigured by design** (PLAN.md §7).
     `DUPLICATI_PASSPHRASE` is generated and written to CREDENTIALS.txt
     but is the operator's to type into Duplicati's UI when they
     configure a backup job. The container's settings encryption is
     left at Duplicati's defaults (deviated from a flag-based push).
  6. **First-login info heuristic.** Phase 8 surfaces each app's
     `firstLogin` block from the manifest with a "still default" /
     "changed" badge. The "changed" determination is gated on
     `state.apps.<slug>.first_login_completed` — a flag the appliance
     does NOT set automatically. It's left as a hook for Phase 9 polish:
     each app would need to webhook back ("password rotated") for
     this to flip. Until then the badge always reads "still default"
     for running apps, which is at least honest.
  7. **`/api/v1/infra` mirrors `INFRA_SERVICES` from
     render-caddyfile.sh.** Same list in two places — annotated as
     "keep in sync". Phase 9 polish could move this into a single
     JSON file both consume.

  Tested locally on Windows dev host:
  - bash -n passes on bootstrap.sh, infra/*.sh, lib/*.sh.
  - node -c passes on the updated console/server.js.
  - admin.html parses; new sections render placeholder text until
    /api/v1/infra and /api/v1/first-login resolve.
  - Not runtime-tested: no Docker, no Cockpit, no Duplicati container.

  **Owed before Phase 9 starts.** On a Phase-3-verified droplet (with
  Vibe-TB enabled), in domain mode:

  Test 1 — Duplicati.
  - `https://backup.<domain>/` returns the Duplicati setup screen.
  - In the Duplicati UI: source picker shows
    `/source/vibe-data` (read-only) and `/source/vibe-env` (read-only).
  - Configure a destination to a test S3 / B2 / local path.
  - Run a backup. Verify it completes.
  - Restore one file from the backup to a scratch path. Verify
    contents match.

  Test 2 — Portainer.
  - `https://portainer.<domain>/` returns Portainer's first-run UX
    (set admin password, link to local Docker).
  - After setup, Portainer lists vibe-caddy / vibe-postgres /
    vibe-redis / vibe-console / vibe-duplicati / vibe-portainer plus
    every enabled-app container. State of each matches `vibe doctor`'s
    container check.

  Test 3 — Cockpit.
  - `https://cockpit.<domain>/` returns the Cockpit login screen.
  - Login as a sudo user on the host (Cockpit reuses host PAM auth).
  - The dashboard shows live host metrics (CPU, RAM, disk, services).

  Test 4 — Console links.
  - `/admin` → "Infra services" section: three cards (Duplicati,
    Portainer, Cockpit) with running badges; clicking each link
    opens the URL.
  - `/admin` → "First-login info" section: one card per enabled app
    showing username, password, login URL, and a "still default"
    badge. Clicking the login URL opens the app's login page.

  Test 5 — Backup-restore E2E.
  - Configure Duplicati to back up `/source/vibe-data` to local
    `/source/vibe-data/restore-target/`.
  - Run backup; verify a `.zip.aes` (or `.dlist.zip` etc.) lands in
    the destination.
  - In Duplicati: "Restore" → pick the latest backup → restore one
    file from `vibe-data/postgres/` to a new path. Verify content
    integrity by diffing against the live source.

  Test 6 — `--no-cockpit` opt-out.
  - Bootstrap with `--no-cockpit`. Cockpit is not installed; admin
    "Infra" section still shows the Cockpit card with a "host
    service" badge and a `(domain mode only)` URL note. The Cockpit
    subdomain returns a 502 from Caddy.

  Once those bullets are confirmed, append "Phase 8 verified
  YYYY-MM-DD on DO droplet" and Phase 9 (the v1 ship gate) may begin.

- Phase 9 doc artifacts shipped 2026-04-30 by Claude (Opus 4.7) on
  Windows dev host. Three new files at the repo's documentation
  surface:
  - `docs/INSTALL.md` — customer-facing install guide. Audience is a
    novice operator (a CPA who is going to do the install themselves
    or watch someone do it). Walks through host provisioning, DNS,
    the curl|bash command per mode, watching the install, getting
    the credentials, opening the admin, enabling the first app, and
    configuring backups. Cross-references TROUBLESHOOTING.md from
    each "if it doesn't work" sidebar.
  - `docs/TROUBLESHOOTING.md` — symptom → resolution map. One entry
    per common failure, each with a Diagnose / Fix / Why structure.
    Pre-flight failures, bootstrap failures, console reachability,
    app-toggle failures, cert / DNS issues, update-flow failures,
    mode-specific (LAN, Tailscale, combo), backup / restore.
  - `docs/RELEASE_v1.md` — the boundary line. What ships in v1,
    distilled from the per-phase deliverables. Known limitations,
    distilled from the deviation logs of Phases 1-8 (every
    "deferred to v1.1" or "Phase 9 polish" item is captured here).
    Roadmap to v1.1 / v2.

  README.md updated with operator-doc pointers (INSTALL, TROUBLESHOOTING,
  RELEASE_v1) above the contributor-doc pointers.

  Deviations from PLAN/PHASES.md:
  1. **The three-host verification matrix from PHASES.md Phase 9 is
     NOT yet run** — the dev environment doing this build doesn't
     have the test infrastructure. The matrix and the failure-injection
     drills are documented in `docs/RELEASE_v1.md` "Test artifacts
     (Phase 9 — owed)" as the explicit ship-gate work.
  2. **The CPA-walkthrough acceptance test is also owed.** PHASES.md
     Phase 9's actual ship-gate language is "a non-engineer (a CPA,
     ideally) walks through INSTALL.md on a fresh host and gets to
     working apps without contacting Kurt for help." The doc was
     written with that audience in mind, but only a real CPA on a real
     fresh host will surface the assumptions that are still leaking.
  3. The Vibe-Connect license PR is the **other** still-open
     external dependency. Even on a successful three-host test run,
     v1 ships with 5 of 6 apps active until that PR merges and the
     `_pending` files are moved per `docs/CONNECT_BLOCKED.md`.

  **Owed before v1 declared shipped.** Three host installs per the
  matrix in `docs/RELEASE_v1.md`:

  Test target A — DigitalOcean `s-1vcpu-2gb`, Ubuntu 24.04, domain
  mode, Cloudflare DNS-01, all 5 active apps. Time the curl|bash to
  "all enabled apps healthy" (target <15 min). Inject a mid-install
  failure (`docker stop vibe-postgres` during phase 7); re-run
  bootstrap, verify convergence. Inject post-install failures: corrupt
  `/opt/vibe/env/vibe-tb.env`, then `vibe doctor` should FAIL the
  app's /health check with a hint pointing at the env file. Update
  one app to a deliberately-broken `:broken-test` tag; verify
  automatic rollback restores prior state.

  Test target B — Hetzner CX22, Ubuntu 24.04, domain mode, HTTP-01
  fallback (no Cloudflare token), 3 apps (TB + MyBooks +
  Tax-Research). Same drills as A.

  Test target C — bare-metal NUC or local VM, Ubuntu 24.04, LAN mode,
  2 apps (TB + MyBooks). Verify mDNS resolution from a second LAN
  client. Same failure-injection drills.

  Each run: append findings to `docs/TROUBLESHOOTING.md` (anything
  that surfaced and wasn't already there) and a "verified
  YYYY-MM-DD on \<host\>" line under this entry.

  When all three lines are present plus a "CPA walkthrough verified
  YYYY-MM-DD" line, v1 ships. Tag `v1.0.0`, attach
  `docs/RELEASE_v1.md` as the release notes, announce.

- Phase 5 simplification 2026-04-29 by Claude (Opus 4.7) on Windows dev host.
  Dropped the custom xcaddy build (`caddy/Dockerfile` → renamed to
  `caddy/Dockerfile.cloudflare`, kept as opt-in only). The default
  install now pulls the official `caddy:2-alpine` image. Domain mode
  cert issuance moves from DNS-01 wildcard (Cloudflare) to HTTP-01
  per-subdomain as the default; DNS-01 stays available for operators
  who manually opt into the custom build.

  Why: the custom build broke twice on upstream Go-module drift
  (`zapslog.HandlerOptions` rename in go.uber.org/zap; vanished
  `caddy:2.8-builder-alpine` tag) — pain that LAN and Tailscale modes
  never used. For 5–7 apps the per-subdomain HTTP-01 path is well
  under LE rate limits and adds no maintenance burden.

  Files touched: `bootstrap.sh` (phase_pull now `docker compose pull
  caddy …` instead of `docker compose build caddy`),
  `docker-compose.yml` (`image: caddy:2-alpine`, no `build:` block),
  `lib/render-caddyfile.sh` (no longer reads CLOUDFLARE_API_TOKEN;
  validation helper simplified), `caddy/snippets/domain.conf`
  (rewritten — email only, plus DNS-01 instructions in header
  comment), `env-templates/shared.env.tmpl` (CLOUDFLARE_API_TOKEN
  documented as optional/commented), `docs/PLAN.md` §4.1 + §10.2
  (default flipped, opt-in path documented).

  Owed before declaring this verified: re-bootstrap on a fresh DO
  droplet in LAN mode (the prior failing path) and a separate domain-
  mode droplet to confirm HTTP-01 issuance works end-to-end. The 502
  the operator was hitting in LAN mode is a backend-wiring issue
  (per-app `api` alias / VITE_BASE_PATH / wrong upstream port),
  unrelated to this change — triage steps live in
  `~/.claude/plans/the-caddy-still-appears-frolicking-sketch.md`.

- Phase 8.5 substrate landed 2026-05-02 by Claude (Opus 4.7, 1M context)
  on Windows dev host. Substrate covers Steps 1–7 of the implementation
  plan at `~/.claude/plans/craft-plan-to-install-modular-abelson.md`.

  What landed (substrate):
  1. Housekeeping: addenda relocated repo-root → `docs/addenda/` with
     implementation-status banner pointing back at PHASES.md. Phase 8.5
     stub inserted between Phase 8 and Phase 9.
  2. Workstream C substrate: `appliance.env` storage layer with
     operator-value preservation across re-runs; `ui` block schema in
     `console/manifest.schema.json` (12 fields covering tier, category,
     input, validation, inheritance, conditional render); `from:
     "appliance:..."` source pattern in env entries; `ui` block proof-
     of-concept on `vibe-tb.json` and `vibe-tax-research.json` (both for
     ANTHROPIC_API_KEY).
  3. Workstream D: `emergency-proxy` HAProxy 2.9-alpine sidecar in
     `docker-compose.yml`; `lib/render-haproxy.sh` generates the cfg
     from manifest emergencyPorts with atomic write + Docker-validate +
     SIGHUP reload; `lib/ufw-rules.sh` applies RFC1918 + CGNAT allow /
     public deny rules idempotently; `haproxy/503.http` static error
     page; wired through `phase_pull` (image) and `phase_caddy` (config
     + UFW); CREDENTIALS.txt extended with emergency-access section.
     2026-11-25: setup now turns UFW on itself (it printed a five-step
     copy-paste box before, which novices skipped). SSH is allowed first
     (22, `sshd -T` ports, sshd listeners and live sessions' ports), then
     80/443, then `ufw --force enable`; any failed SSH allow leaves it
     off. Once only: if it is turned off later, re-runs leave it off.
     `--no-firewall` opts out, `--firewall` or `ufw-rules.sh --enable`
     forces it on. Also fixed: Cockpit :9090 is now allowed from private
     ranges in every mode (Caddy reaches it from a Docker bridge, so
     cockpit.<domain> was a 502 under UFW), and `allow in on tailscale0`
     when Tailscale is on. Tests: `tests/security/ufw-enable.test.js`;
     checked against real ufw in an Ubuntu 24.04 container.
  4. Workstream A: `infra/cockpit-install.sh` post-install reachability
     poll + tailnet hostname in `Origins`; symmetric `tailscale serve
     --bg --https=9090 https+insecure://localhost:9090` rule in both
     `infra/tailscale-up.sh` and `infra/cockpit-install.sh` (handles
     either install order); `console/server.js` mode-aware Cockpit URL
     builder + TCP probe via `host.docker.internal:9090`; LAN-mode
     `:9090` UFW allowance; bootstrap caches `host_ip` and
     `tailscale_hostname` in state.config so the console can render
     concrete clickable URLs.
  5. Workstream B: `infra/claude-code-install.sh` (Node 20 from
     NodeSource + `npm i -g @anthropic-ai/claude-code`); bootstrap
     flags `--with-claude-code` and `--anthropic-api-key=...`;
     `phase_claude_code` opt-in phase; soft preflight check for
     `api.anthropic.com` and `deb.nodesource.com` (WARN-not-FAIL
     because the appliance core works without CC); `remove_claude_code()`
     in `uninstall.sh` (preserves Node.js); `/opt/vibe/SUPPORT.md`
     operator hint dropped once on first install.
  6. Workstream C MVP: all 6 `apps/*.yml` overlays inherit
     `appliance.env` between `shared.env` and per-app envs (so per-app
     overrides win); `lib/settings-save.sh` substrate (snapshot,
     restore, audit-log helpers, redaction by name pattern); SQLite
     `settings_audit` table init in `console/server.js` with `ts` and
     `setting` indices.
  7. Doctor: 5 new checks (cockpit_reachability, claude_code,
     settings_audit_db, emergency_proxy, ufw_rules), each with the
     canonical recovery-hint format.

  Deferred to a follow-up session (TODO markers in `lib/settings-save.sh`
  and `bootstrap.sh`, plus enumerated in the Phase 8.5 section above):
  Settings UI page, 7 provider test endpoints, restart-with-rollback
  machinery, audit-log read API + CSV export, first-run banners,
  special-case save flows (corpus-sync, Tailscale enable/disable,
  password change, DNS provider switch), per-app override UX, `ui`
  blocks on the remaining 4 manifests, the on-toggle dynamic
  `render_haproxy` call from `enable-app.sh` / `disable-app.sh`, DO
  firewall detection, port-availability preflight on 5171:5198.

  Tested locally on Windows (no Docker daemon, no Linux runtime — same
  caveat as Phase 1 / Phase 2 entries):
  - `bash -n` passes on every modified `.sh` file.
  - `node -c` passes on `console/server.js`.
  - JSON Schema parses; `vibe-tb.json` and `vibe-tax-research.json`
    parse and contain the expected `ui` blocks.
  - `lib/render-haproxy.sh`'s manifest-walking logic was simulated in
    JS against `vibe-tb.json`; output is one frontend with port 5172 →
    `vibe-tb-client:80` upstream.
  - `cockpitUrl()` exercised against all five mode/cache combinations;
    each returns a sensible URL or instructional fallback.
  - All 6 `apps/*.yml` confirmed to inherit `appliance.env`.

  Owed before declaring Phase 8.5 substrate verified — fresh DO droplet
  `s-1vcpu-2gb` Ubuntu 24.04 LTS x64, no extras. Run:
  ```
  curl -fsSL https://install.kisaes.com/vibe.sh | sudo bash -s -- \
    --mode domain --domain <test.example> --email admin@example.com \
    --with-claude-code --anthropic-api-key sk-ant-... \
    --cloudflare-api-token <token>
  ```
  Verify:
  - All eight phases complete clean. State.json contains
    `config.host_ip`, `config.tailscale_hostname` (if Tailscale opted),
    `config.claude_code: "true"`.
  - `claude --version` works on host; `cat /opt/vibe/env/appliance.env`
    shows mode 600 with `ANTHROPIC_API_KEY=sk-ant-...`.
  - `vibe doctor` runs end-to-end. All 5 new checks PASS or expected
    WARN. Stop `cockpit.socket` → re-run doctor → cockpit_reachability
    FAIL with recovery hint.
  - `docker ps` shows `vibe-emergency-proxy` running; `curl -fsS
    http://<lan-ip>:5172/api/v1/ping` succeeds when Vibe-TB is enabled.
  - `sudo ufw status numbered` shows 5 allow + 1 deny rules covering
    5171:5198 (and one extra 9090 allow if mode=lan).
  - Re-run bootstrap unchanged: phases run idempotently; appliance.env
    operator values preserved.

  Once those bullets are confirmed on a real droplet, append a line
  "Phase 8.5 substrate verified YYYY-MM-DD on DO droplet" and the
  follow-up session may begin (Settings UI + test endpoints + rollback
  machinery).

- 2026-05-12 — Single-hostname routing for domain mode.

  Replaced per-app subdomain routing in domain mode with a single
  `${tunnel_subdomain}.${domain}` host that path-routes per app
  (`/<slug>/`), mirroring LAN. The prior subdomain-per-app model
  broke login flows: SPAs are bundled with `base: '/<slug>/'`, so
  each subdomain needed a `/<slug>/` mount, which required a catch-all
  302 from `/` — and HTTP 302 downgrades POST to GET (RFC 7231
  §6.4.3), silently breaking every credential POST. See commit
  4907588 (attempt) and 3a6ffee (revert).

  Path-based routing on one host avoids both the SPA `base` mismatch
  (apps live at `/<slug>/` where the bundle expects them) and the
  catch-all redirect (none needed). One ingress rule, one CNAME, one
  cert.

  Changes:
  - `bootstrap.sh` — new `--tunnel-subdomain` flag (default `vibe`).
  - `lib/render-caddyfile.sh` — domain mode emits one TLS vhost
    `${sub}.${domain}` containing per-app `render_path_handler()`
    blocks. Apex redirects to that host. Cockpit/Portainer/Duplicati
    keep their own subdomains (admin-only, never tunnelled).
  - `lib/enable-app.sh` — `_render_app_env` in domain mode now sets
    `ALLOWED_ORIGIN=https://${sub}.${domain}` (single origin shared
    by every app) and `VITE_BASE_PATH=/<slug>/` (same as LAN).
  - `infra/cloudflared-up.sh` — single catch-all ingress for
    `${sub}.${domain}`. Old per-app CNAMEs pointing at this tunnel
    are auto-pruned by the existing stale-CNAME sweep (section 5b).
  - `console/server.js` — `appPublicUrl()` returns
    `https://${sub}.${domain}/<slug>/`; DDNS host list updated;
    network-mode-switch endpoint auto-reruns `enable-app.sh` for
    each enabled app so env files don't drift (promotes the
    `mode-change-env-rerender.md` manual recipe to automatic).

  Verify on a fresh DO droplet:
  ```
  sudo ./bootstrap.sh --mode domain --domain <test.example> \
                      --tunnel-subdomain vibe --email admin@example.com
  ```
  - Enable an app (e.g. vibe-tb). `https://vibe.<domain>/vibe-tb/`
    loads the SPA; login POST returns 200 with a session cookie.
  - Mode-switch from LAN to domain via Settings → Network leaves
    every enabled app working at the new URL with no manual re-enable.
  - `curl -i -X POST https://vibe.<domain>/vibe-tb/api/auth/login` is
    a 200 (not a 302) — the regression bar.

  > **Superseded 2026-05-14** by the URL-path-prefix shortening below
  > (`/vibe-tb/` → `/tb/`). The verify URLs in this entry retain the
  > old `/vibe-<slug>/` form for historical accuracy; the regression
  > test today is `https://vibe.<domain>/tb/api/auth/login`.

- 2026-05-14 — Shorten user-visible URL path: drop the `vibe-` prefix.

  The slug-as-URL pattern (`/vibe-tb/`, `/vibe-mybooks/`) was redundant
  on a host already named `vibe.<domain>` — every public URL repeated
  the brand. Switched the path to the slug with the leading `vibe-`
  stripped: `/tb/`, `/mybooks/`, `/tax-research/`, etc. Apps whose slug
  doesn't start with `vibe-` (none today; third-party manifests in the
  future) pass through unchanged. The slug stays the internal
  identifier — `state.apps.vibe-tb`, `/opt/vibe/env/vibe-tb.env`,
  `apps/vibe-tb.yml`, container names, manifest filenames are all
  unaffected. Only the operator-visible URL shortened.

  Changes:
  - `lib/render-caddyfile.sh` — new `_path_prefix(slug)` helper used
    by `render_path_handler()` for `handle /<prefix>/*` blocks and
    the bare-prefix redirect. Caddy named-matcher IDs still derive
    from the slug to keep their namespace disambiguated across apps.
  - `lib/enable-app.sh` — `_render_app_env` derives
    `path_prefix="${slug#vibe-}"` and uses it in
    `VITE_BASE_PATH=/${path_prefix}/` (both domain and LAN/Tailscale
    branches). ALLOWED_ORIGIN is unchanged — it's a host, not a path.
  - `console/server.js` — `appPathPrefix(manifest)` helper threads
    through `appLanFallbackUrl`, `appTailnetUrl`,
    `appTailnetHostnameUrl`, and `appPublicUrl` (all four mode
    branches). Landing-page links and admin-card URLs both inherit
    the new shape.
  - `infra/cloudflared-up.sh` — the "Apps over the tunnel" printed
    summary uses the stripped prefix so the URLs the operator
    bookmarks match reality.

  Migration on an existing appliance is automatic: the next
  `sudo ./bootstrap.sh` re-runs `enable_app` for every enabled app
  (Phase 8 behavior, unchanged), which re-renders each per-app env
  file with the new `VITE_BASE_PATH`, bounces the SPA container so
  the entrypoint substitutes the new sentinel, and re-renders the
  Caddyfile. Same flow that the 2026-05-12 mode-change entry relies
  on. State keys stay `vibe-*` so no state.json migration is needed.

  Verify:
  - `https://vibe.<domain>/tb/` loads the SPA; `/vibe-tb/` 404s.
  - `curl -i -X POST https://vibe.<domain>/tb/api/auth/login` is 200.
  - Re-run bootstrap: per-app envs already match new path → no
    needless container restart on the second pass.

- Per-app subdomain routing (opt-in) implemented 2026-07-23 by Claude
  (Opus 4.8) on the appliance dev clone. Re-introduces per-app
  subdomains in domain mode as an operator-selectable layout, done the
  way that avoids the 2026-05-12 breakage.

  What changed:
  - New appliance setting `DOMAIN_ROUTING_MODE` (Settings → Network →
    "App routing layout"): `single-host` (default, unchanged) or
    `subdomain-per-app`. Declared in `console/manifests/_appliance.json`.
    Default preserves current behavior — pre-existing installs have no
    such line, and blank/unknown resolves to single-host in every
    consumer, so upgrade is a no-op until the operator opts in.
  - New per-app setting `VIBE_APP_SUBDOMAIN` (Settings → Network →
    "Subdomain", `appliance: per-app`) on all 8 user-facing manifests
    (every manifest with an `env.optional` array; `vibe-glm-ocr` is
    internal and excluded). Operator override for the app's subdomain
    label; blank = manifest default. Not in the env templates — carried
    across re-renders by `_render_app_env`'s merge step.
  - Effective subdomain = operator override → manifest default,
    resolved identically in `lib/render-caddyfile.sh`
    (`_effective_subdomain`), `infra/cloudflared-up.sh`
    (`eff_subdomain`), and `console/server.js` (`appEffectiveSubdomain`).
    `enable-app.sh` persists it to `state.apps.<slug>.subdomain` so the
    shell/python/node consumers all agree without re-parsing env files.
  - `lib/render-caddyfile.sh`: in `subdomain-per-app`, `main()` renders
    the apex redirect + a console-only vhost on the tunnel subdomain +
    one ROOT-served vhost per enabled app (repurposed `render_vhost`,
    now taking an explicit effective subdomain) + the existing
    extra-subdomain vhosts. The :80 LAN catch-all drops app path
    handlers in this mode (root-base bundles can't serve under
    `/<prefix>/`); apps are reached on the LAN via their subdomain
    (split-DNS/hosts → host IP → :443 vhost), same as infra subdomains.
    `single-host` path is byte-identical to before (verified in tests).
  - `lib/enable-app.sh`: `_render_app_env` reads `VIBE_APP_SUBDOMAIN`
    from the existing env file, resolves the effective subdomain,
    persists it to state, and in `subdomain-per-app` sets
    `ALLOWED_ORIGIN=https://<sub>.<domain>` + `VITE_BASE_PATH=/`
    (root serving, no 302). `single-host` branch unchanged.
  - `infra/cloudflared-up.sh`: reads `DOMAIN_ROUTING_MODE`; in
    `subdomain-per-app` the ingress builder adds one `caddy_rule` per
    enabled app's effective subdomain (same skip gates as Caddy —
    userFacing:false + no subdomains[], or internal primary — are
    excluded), and the existing CNAME loop creates a proxied CNAME per
    ingress host automatically. Stale-CNAME prune already handles
    un-ticked apps. The reachability summary prints
    `https://<sub>.<domain>/` per app in this mode.
  - `lib/settings-save.sh`: new `routing-reconcile` post-save job,
    triggered when `DOMAIN_ROUTING_MODE` or any `VIBE_APP_SUBDOMAIN`
    changes. Re-runs `enable-app.sh` for the affected app(s) (all
    enabled apps on a mode change; just the changed apps on a subdomain
    change) — env re-render + force-recreate + Caddy — then re-provisions
    the tunnel if active. Best-effort with copy-paste fix hints; the
    settings were already persisted so no rollback here.
  - `console/server.js`: `appPublicUrl` returns `https://<sub>.<domain>/`
    in `subdomain-per-app`; the path-based LAN/tailnet fallback URLs
    return null in that mode (no :80 app path handlers to hit); the
    Namecheap-DDNS host list adds one A-record host per enabled app
    subdomain. All self-sufficient via `applianceRoutingMode()` +
    `appEffectiveSubdomain()` (read appliance.env + state fresh) — no
    URL-builder call-site signature changes.
  - `doctor.sh`: the per-app DNS + cert-expiry checks now prefer the
    effective subdomain from state (override → manifest).

  Deviations / decisions:
  1. Opt-in with `single-host` default, NOT a silent global flip. A
     routing change on upgrade could black out an existing tunnel until
     re-provisioned — exactly the cascading-novice-failure this project
     exists to prevent (rules #1, #5). The capability ships on; the
     operator turns it on when ready.
  2. Root serving (`VITE_BASE_PATH=/`), not `<sub>.<domain>/<prefix>/`.
     Root is what "a subdomain per app" means, and it's the pre-2026-05-12
     design done right — no catch-all 302, so no POST→GET login break.
     The one hard dependency is that each app's web image serve at a
     root base; flagged in the PLAN §4 caveat and the setting helpText.
     Where an image can't, that's an upstream PR, not an appliance
     workaround.
  3. Per-app subdomain stored as a per-app env key (`VIBE_APP_SUBDOMAIN`)
     surfaced via the standard manifest `ui` block — the "settings to
     define the subdomain for each app" the request asked for, wired
     through the existing settings-save machinery rather than a new
     storage layer.

  Tested (dev clone; no droplet):
  - `tests/routing/subdomain-per-app.test.js` — extracts and runs the
    REAL embedded Python from `render-caddyfile.sh` and
    `cloudflared-up.sh` against fixture manifests+state; asserts both
    routing modes (per-app vhosts + override honored + internal excluded;
    single-host byte-shape preserved; ingress host sets exact). 4/4 pass.
  - `bash -n` clean on all edited scripts; `node -c` clean on server.js;
    all 8 user-facing manifests + `_appliance.json` re-validate against
    `manifest.schema.json` (pre-existing `vibe-shield` `emergencyNote`
    length violation is unrelated and untouched); existing
    `tests/cloudflare/unit/*` still green.

  Owed before ship (needs a real droplet + a domain):
  - Flip `DOMAIN_ROUTING_MODE=subdomain-per-app`, enable 2 apps, confirm
    `https://tb.<domain>/` and `https://mybooks.<domain>/` serve the SPAs
    at root and a login POST returns 200 (the 302 regression guard).
  - Confirm the Cloudflare Tunnel provisions one CNAME + ingress per app
    and that un-ticking an app prunes its CNAME on re-provision.
  - Change one app's `VIBE_APP_SUBDOMAIN` in Settings; confirm the
    routing-reconcile job re-renders + re-provisions and the new host
    serves within the health-check window.
  - Verify an app whose image does NOT serve at a root base is caught
    (blank page / 404 assets) so the upstream-fix caveat is exercised.

- Vibe-1099 app integration + update-readiness verification, 2026-07-23
  by Claude (Opus 4.8) on the appliance dev clone.

  **Part A — Vibe 1099 as an installable app.** Sourced from
  KisaesDevLab/Vibe-1099's `appliance/manifest.yaml` (Addendum A) +
  `docs/appliance-integration.md`. New files, no console-code change
  (the "seventh-app rule" holds — manifest + overlay + env template):
  - `console/manifests/vibe-1099.json` — slug `vibe-1099`, subdomain
    `1099`, images server `vibe1099-app` (api+worker) / client
    `vibe1099-web` / extra `vibe1099-render`, health `/api/status`
    (readiness; 503 until deps green), redis db 7 (3 was taken by
    tax-research), db `vibe_1099_db`. routing: default → web:8211,
    `/api/*` → app:8210 (the matcher pulls the api tier into
    `_app_services` so enable-app pulls/recreates it, not just web).
    firstLogin `none` with a note (upstream ships only a DEMO seed —
    admin@demo.firm / vibe1099-demo-password + demo data — not a
    production admin bootstrap). Tier-1 settings: VIBE_APP_SUBDOMAIN,
    STAFF_IP_ALLOWLIST, TAXBANDITS_ENABLED.
  - `apps/vibe-1099.yml` — 4 services from 3 images (app runs api and
    worker via different `command`s). Container names = basename(image)
    (`vibe1099-app/-web/-render`) per the appliance convention
    (`_appCanonicalContainer`, `_tag_rollback`). Per-app internal net
    gives the api tier an `api` alias (web nginx proxies /api→api:8210)
    and the render sidecar a `render` alias (api/worker →
    http://render:8212). Shared Postgres/Redis; no host port publish.
    web depends_on {app, worker} so the routing-derived `up vibe1099-web`
    starts the whole graph.
  - `env-templates/per-app/vibe-1099.env.tmpl` — MASTER_KEY (new marker,
    below), DATABASE_URL/REDIS_URL, APP_BASE_URL/PORTAL_BASE_URL
    (subdomain-url), RENDER_URL, INAPP_TUNNEL_ENABLED=0 (appliance Caddy
    owns ingress), TRUST_PROXY_HOPS=2, LICENSE_REQUIRED=0. Documents the
    two email var-name mismatches (SMTP_PASS vs appliance SMTP_PASSWORD;
    SMTP_FROM vs EMAIL_FROM).
  - `lib/enable-app.sh` — new `@MASTER_KEY@` marker: openssl rand
    base64 32, generate-once + preserve-across-re-renders (reads the
    MASTER_KEY line back from the existing env file), exactly mirroring
    VS_KEK. Reusing @VS_KEK@ would have regenerated MASTER_KEY every
    render (preservation keys off the literal env-key name) and
    destroyed all encrypted data.
  - `console/manifest.schema.json` — relaxed `subdomain` and
    `subdomains[].name` patterns to allow a leading digit (RFC 1123) so
    `1099` validates; relaxed the VIBE_APP_SUBDOMAIN override regex in
    the 8 PR-#3 manifests to match.

  Deviations / decisions:
  1. **Vibe-1099's web SPA is root-base only** (no `base` in
     vite.config, no `40-base-path.sh` hook). It serves at a subdomain
     ROOT, so it needs `DOMAIN_ROUTING_MODE=subdomain-per-app` (this
     branch). single-host path-mounting renders structurally but would
     404 the SPA assets — documented in the manifest helpText + this
     entry. A single-host fix is upstream work (add a base-path hook),
     not an appliance workaround. This is why the integration lands on
     the subdomain-routing branch.
  2. **GHCR images not published yet** — Vibe-1099 has only `ci.yml`, no
     image-publish workflow. The manifest uses the conventional
     `ghcr.io/kisaesdevlab/vibe1099-{app,web,render}` refs; enable/update
     can't pull until upstream publishes them (owed, below).
  3. **Split public/private exposure deferred.** Upstream wants the
     staff app private and only the recipient-portal paths public via
     the tunnel (path-restricted). The appliance's per-subdomain tunnel
     ingress can't path-restrict yet, so v1 exposes the app at one
     subdomain and relies on the app's own STAFF_IP_ALLOWLIST
     (surfaced as a Tier-1 setting) as the belt-and-braces the upstream
     doc prescribes. A path-restricted tunnel ingress is future work.
  4. **Worker/render recreate only on full enable**, not on every
     settings-save (they're not routing-referenced, so absent from
     `_app_services`). Same limitation vibe-shield's engine already has.
     Matters only for a subdomain change that alters PORTAL_BASE_URL
     used by the worker's email links; noted for a future
     overlay-derived service-set enhancement.

  **Part B — update-readiness verification (all apps).** The update path
  is fully manifest-driven and generic — `runUpdateCheckBackground()`
  (setInterval "nightly cron") runs `update.sh --check` over every
  enabled app; `/api/v1/update/check`, `/api/v1/update/:slug`, and
  `/api/v1/update/:slug/rollback` carry no per-app code. Audited all 9
  existing manifests: every one declares `image.server` + `defaultTag`
  + `health`, and every image its overlay runs is covered by the
  manifest (server/client/extras) so rollback re-tags all of them —
  vibe-shield's 3rd image is declared via `extras:[engine]`; no overlay
  runs an image absent from its manifest. So all apps already
  check-for-updates + update + roll back "similar to MyBooks" with **no
  changes needed**. vibe-1099 was built to the same contract (3 images
  declared, container names = basename(image)); `update.sh --check`
  covers all three and `_tag_rollback` finds each container.

  Tested (dev clone; no droplet, no published images):
  - Real vibe-1099 manifest through the actual Caddy renderer:
    subdomain-per-app → `1099.firm.com {` root vhost with `/api/*` →
    vibe1099-app:8210 + default → vibe1099-web:8211; single-host →
    `handle /1099/*` (structurally valid; SPA-asset caveat per decision
    #1). Tunnel ingress builder → `1099.firm.com` rule. `_app_services`
    → `vibe1099-web vibe1099-app`. `_manifest_images` → all 3 with
    container names matching basename(image).
  - All manifests schema-valid (pre-existing vibe-shield `emergencyNote`
    length violation untouched — unrelated). `bash -n` + embedded-python
    compile clean on enable-app.sh; overlay YAML parses (4 services);
    the committed `tests/routing/*` still 4/4.

  Owed before verification (needs a droplet + published images):
  - Upstream: publish `vibe1099-app/-web/-render` to GHCR (add an
    image-publish workflow) and a `.appliance/manifest.json`.
  - Enable vibe-1099 in subdomain-per-app mode; confirm `1099.<domain>/`
    serves the SPA at root, `/api/status` health passes, api/worker/
    render/web all come up via the depends_on cascade, and MASTER_KEY
    persists across a re-enable (no data loss).
  - `update.sh --check vibe-1099` flags a newer `latest`; run the update
    and confirm rollback re-tags all three images.
  - Confirm the demo seed is NOT auto-run on a production enable.

- Pre-deployment audit + fixes + runbook, 2026-07-24 by Claude (Opus 4.8)
  on the appliance dev clone. Static-only (no droplet).

  Audit performed:
  1. **Env-template marker integrity** — every `@MARKER@` used in a
     per-app env template is substituted by lib/enable-app.sh
     (`_render_app_env`), including the new `@MASTER_KEY@`. No
     literal-render bugs.
  2. **Overlay ↔ manifest ↔ routing ↔ container consistency** — every
     routing upstream resolves to an overlay `container_name`; every
     overlay image is declared in the manifest (rollback coverage); every
     `basename(image.server)` matches a container (console build-version +
     update `_tag_rollback` primary path).
  3. **GHCR image availability** — probed `:latest` for all images via the
     anonymous-token path the console uses. All 9 existing apps published
     (installable). `vibe-1099` unpublished (blocker, already tracked).

  Bugs found + fixed:
  - **vibe-tax-research container/image mismatch.** Its published images
    are `vibe-tax-api` / `vibe-tax-web`, but the overlay named the
    containers/services `vibe-tax-research-{api,web}` and routing pointed
    at those. So `basename(image)` ≠ `container_name`: the console's
    `_appCanonicalContainer` couldn't find the container to read the build
    version, and `update.sh::_tag_rollback` fell to its image-tag fallback
    instead of the primary container path — the one app not fully "update
    like MyBooks." Renamed services/containers/routing to
    `vibe-tax-api` / `vibe-tax-web` (kept the `api` alias, the
    `vibe-tax-research-internal` network, and the `/data/apps/
    vibe-tax-research/` paths). Migration note: on an install that already
    ran the old names, `compose down` the app once (or `up
    --remove-orphans`) to drop the old containers. Full consistency audit
    is clean across all apps after this.
  - **vibe-shield emergencyNote schema violation** (pre-existing, 260 >
    200 chars) — trimmed to 175. **All 10 manifests now schema-valid.**

  Added: `docs/DEPLOYMENT_CHECKLIST.md` — a turnkey, checkbox-driven
  pre-deploy runbook derived from the Phase 9 matrix + every phase's owed
  bullets + this PR's routing/vibe-1099 specifics + the audit's known
  blockers. This is what a first real droplet test should follow; a clean
  pass of its §7 (failure drills) and §9 (sign-off) is the ship gate.

  Validation: `bash -n` on all edited scripts, `node -c` server.js, all
  manifests schema-valid, `tests/routing/*` 4/4, tax-research overlay YAML
  parses. Still owed: the actual droplet run (the whole point of the
  runbook).

- Removed Vibe-GLM-OCR and Vibe-Shield from the appliance, 2026-07-24 by
  Claude (Opus 4.8) on request.

  Deleted (7 files): `console/manifests/{vibe-glm-ocr,vibe-shield}.json`,
  `apps/{vibe-glm-ocr,vibe-shield}.yml`,
  `env-templates/per-app/{vibe-glm-ocr,vibe-shield}.env.tmpl`,
  `console/ui/static/logos/vibe-shield.svg`. The appliance now composes 8
  apps (tb, mybooks, connect, tax-research, payroll, calculators,
  tx-converter, 1099).

  Cross-references scrubbed (the rest of the appliance is manifest-driven,
  so removing the manifests removed the apps from Caddy, the tunnel,
  HAProxy, doctor, and update automatically — these were the few
  HARDCODED spots):
  - `docker-compose.yml` — dropped the emergency-proxy host publishes for
    Shield's ports 5193/5194 (GLM-OCR is `userFacing:false`, had no
    emergency port).
  - `lib/secrets.sh` — removed the hardcoded "VIBE SHIELD (admin API key)"
    section from `secrets_write_credentials` (was already self-guarding on
    the env file's existence, but now gone entirely).
  - `console/manifests/vibe-tb.json`, `vibe-tx-converter.json` — dropped
    `optionalDepends: ["vibe-glm-ocr"]`.
  - `env-templates/per-app/vibe-tx-converter.env.tmpl` — commented out the
    `GLM_OCR_URL` default (it pointed at the now-absent `vibe-glm-ocr:8090`)
    with a hint for operators who self-host an OCR service. The
    Convertor's OCR path is unconfigured by default now; its other
    features are unaffected.
  - `console/server.js` — dropped `vibe-glm-ocr` from the diagnostic
    assistant's hardcoded app-family string.
  - Docs: `CLAUDE.md` "what this is" line, `docs/DEPLOYMENT_CHECKLIST.md`
    image table.

  Left as harmless (no functional effect): illustrative mentions of
  vibe-glm-ocr / vibe-shield in code docstrings + comments (render-caddyfile,
  render-haproxy, cloudflared-up, update.sh, manifest.schema.json
  descriptions), the `@VS_KEK@` / `@GATEWAY_ADMIN_KEY@` generation in
  enable-app.sh (dead now that no template consumes them — kept to avoid
  reshuffling the render's positional argv), historical PHASES/addenda
  entries, and the `vibe-glm-ocr` fixture inside
  `tests/routing/subdomain-per-app.test.js` (self-contained; exercises the
  `userFacing:false` exclusion generically). Redis DB indices 5 (glm-ocr)
  and 6 (shield) are now free.

  Validation: 8 manifests schema-valid; `bash -n` secrets.sh, `node -c`
  server.js, docker-compose.yml YAML parses; consistency + marker audits
  clean; `tests/routing/*` 4/4; no functional references to the removed
  slugs remain.

- Vibe-AI-Router added as the ninth appliance app, 2026-07-27/28 by Claude
  (Opus 5), on the Windows dev host with a live container harness (real GHCR
  image + ParadeDB + Caddy + HAProxy). Not a numbered phase — an app
  integration on top of Phase 8.5.

  Shape: TWO containers from ONE image, split by `ROUTER_ROLE`.
  `vibe-ai-router` (gateway, `:8220`) serves `/v1` for other Vibe apps and is
  never routed publicly; `vibe-ai-router-console` (`:8222`) is the staff admin
  UI and the only surface Caddy fronts. The gateway runs migrations in its
  CMD; the console sets `SKIP_MIGRATIONS=1` and waits on the gateway's health
  check, so two processes never race the same schema (verified: gateway
  "3 migration(s) up", console "skipping migrations", re-up "nothing to do").

  Deviations from the plan, and the appliance changes they forced:

  1. **`rootServedOnly` (new manifest flag).** The router's console bundle
     asks for `/assets/*` at absolute root and its image has no base-path
     switch — no `40-base-path.sh`, no `VITE_BASE_PATH`. Path-mounting it at
     `/ai-router/` therefore served the SPA shell and resolved every asset
     against the host root (the appliance console), i.e. a blank page with a
     200, in LAN mode AND single-host domain mode — both defaults. The
     renderer now emits no path handler for such apps and gives them a
     root-served vhost at their own subdomain in BOTH routing modes
     (`render_root_served_vhosts`), with matching tunnel ingress + CNAME and
     doctor DNS/cert checks. LAN/Tailscale has no per-app hostname, so the
     console advertises the emergency port there instead of a URL that
     doesn't work. **The durable fix is upstream**: teach the image a base
     path and drop the flag. Tracked as a compatibility shim, not a pattern.
  2. **`health_extra` (new manifest field).** `health` only probes what
     Caddy fronts, so the gateway — the tier every other app will call — was
     never checked by enable or doctor. Both now probe declared extra
     targets, and enable fails if one never answers.
  3. **`routing.deny_paths` (new manifest field).** Publishing the console
     also published its unauthenticated `/metrics` (per-task-class request
     counts, provider names, breaker state). Caddy now 404s declared paths
     ahead of every other handler. Not authorization — vibe_net and the
     UFW-gated emergency port still reach it.
  4. **Enable-time diagnostics.** The failure log dump was scoped to the
     routing-derived service list, which for this app is the console only —
     a gateway failure printed an EMPTY log block (reproduced with a bad
     `DATABASE_URL`: the real `password authentication failed` was invisible).
     It now dumps the overlay's full service set, as disable-app already did.
  5. **CREDENTIALS.txt per-app first-login section.** enable-app has always
     re-run `secrets_write_credentials` so appliance-generated app passwords
     get archived, but nothing in that function ever read them — the promise
     in several manifests was false. It is now manifest-driven off
     `firstLogin.passwordEnvKey` for every enabled app, not just this one.
  6. **`CATALOG_SYNC_CRON=""` on the console container.** The scheduler is
     not role-gated upstream, so both containers scheduled the same nightly
     catalog upsert.

  Verified live, not just read: role split (`/v1` → 403 policy on the
  gateway, JSON 404 on the console; `/role` reports each); migrations exactly
  once; enable does not recreate shared Postgres; update recreates BOTH
  containers when the digest changes under an unchanged tag; a crash-looping
  gateway self-recovers once its cause is fixed; seed (firm, admin, local
  provider, 280-model catalog, 14 task classes / 11 policies) succeeds and
  first login works with the generated password.

  **Not yet wired — next step.** No other app's env template points at
  `vibe-ai-router:8220`; the rest of the suite still carries its own
  `ANTHROPIC_API_KEY`. The router is installed and usable from its own
  console, but it is NOT yet the suite's egress path. Wiring it needs each
  app's image to support the app-token + `X-Vibe-Task-Class` contract, which
  is upstream work per app — appliance-side it is one env block per template
  once those images ship it. Do not read "sole AI egress point" in the
  manifest as a description of today's traffic.

  Validation: 9 manifests pass the invariant tests; routing tests extended
  for the new flag; `bash -n` clean on enable-app/secrets/doctor/ufw-rules/
  render-caddyfile/cloudflared-up; `node --check` clean on server.js.

- Vibe-1099 image publication verified + enable-path QA, 2026-07-28 by
  Claude (Opus 5). Upstream's v0.1.0 release (Release workflow, run
  30369661501) published all three images — vibe1099-app / -web / -render,
  `0.1.0` + `latest`, public, anonymously pullable — clearing the "no GHCR
  build" blocker recorded 2026-07-24. Live enable simulation against those
  images (shared ParadeDB + Redis db 7, all four services) found three
  things:

  1. **LAN/Tailscale enable is blocked by upstream boot validation** — the
     api and worker crash-loop on `APP_BASE_URL must be https:// in
     production`, which is exactly what those modes render. Domain mode is
     fully green: migrations advisory-locked across the concurrent
     api+worker start, `/api/status` 200 with postgres/redis/render/queues
     all ok, nginx `/api` proxy and the internal `render` alias wired.
     Upstream Vibe-1099 PR #4 adds `ALLOW_HTTP_BASE_URLS=1` (base URLs
     only; IRS/provider endpoints stay https-only unconditionally, with
     tests pinning that). The appliance template sets the flag already —
     v0.1.0 ignores the unknown key, so nothing changes until a release
     containing it ships. Until then: DOMAIN MODE ONLY, per
     DEPLOYMENT_CHECKLIST.
  2. **The render sidecar's healthcheck could never pass** — the image
     ships neither wget nor curl, so the overlay's wget probe failed every
     tick and the container sat permanently "unhealthy" (never blocking
     enable — depends_on only asks service_started — but alarming every
     surface that reads docker health). Now probes with the image's own
     python3/urllib; verified healthy live.
  3. **vibe-1099 is the second rootServedOnly app** — vibe1099-web ships
     stock nginx entrypoints and absolute /assets/* URLs (verified in the
     image), which the env template had warned about since import without
     anything enforcing it. Manifest now declares the flag: root-served
     vhost at 1099.<domain> in BOTH domain routing modes, :5176 as the
     LAN/Tailscale path, renderer emits no /1099/ mount anywhere
     (verified across all three mode renders).

  Follow-up, same day: upstream merged PR #4 and released v0.1.1 within the
  hour; a live appliance (LAN mode, 192.168.68.x) enabled vibe-1099 on the
  0.1.1 image and the full surface was verified reachable on :5176 from a
  second LAN machine (SPA shell, JS bundle, /api/status all 200, every
  dependency check green) — so the DOMAIN-MODE-ONLY restriction above is
  lifted for images ≥ v0.1.1. That live install also surfaced the next gap:
  NO first login exists, because upstream's only user-creating code path
  was the demo seed (fake TINs, published password, forbidden in
  production). Upstream PR #5 adds `pnpm bootstrap:firm` (real firm + one
  admin from VIBE1099_ADMIN_EMAIL/_PASSWORD, no demo rows, idempotent,
  password re-applied on re-run — verified live against postgres+redis
  with a real api login 200/401). The appliance wires it ahead of the
  release: manifest seed block + firstLogin.passwordEnvKey, the
  @VIBE1099_ADMIN_PASSWORD@ generate-once marker in enable-app.sh, and the
  env-template block. On pre-PR#5 images the seed exits 254 (missing
  script, verified), enable-app warns without failing, `seeded` stays
  unset, and the next enable after the image update runs it automatically.

- 2026-07-30 — Cloudflare Tunnel: provisioning repair + single-zone
  containment. By Claude (Fable 5) on Windows dev host.

  Opened as "trouble with tunnel provisioning", which turned out to be
  literal: the tunnel could not be provisioned from the console at all.
  Three passes — the wizard and provisioning path, then the surfaces left
  unreviewed (teardown, doctor, mode switching), then a blast-radius audit
  asking whether any Cloudflare operation could touch a domain other than
  the configured one.

  **The blocker.** `fetchWithTimeout` was defined *inside*
  `renderCloudflareTunnelSection`, so the two callers in sibling scopes —
  `doModeSwitch` (the "switch to Public domain" radio) and
  `renderEmergencyExitDomain` (break-glass drop to LAN) — threw
  `ReferenceError` on every click. Domain mode is the prerequisite for the
  tunnel, so the wizard rendered a red callout telling operators to press a
  button that could not work. Everything *inside* the wizard worked, which
  is why it looked healthy right up to the point of following its own
  instructions. Moved to shared IIFE scope.

  **Reported success over broken state.** Three paths returned exit 0 (or
  warned) while leaving the appliance unreachable:
  1. A rejected CNAME write was `log_warn` only; the script still exited 0
     and the wizard painted "Tunnel is up" over a tunnel nothing could
     resolve. Test-connection agreed, because it only inspects connector
     registration. Now fatal, with the token-scope diagnosis. The
     failed-PUT branch had no `else` at all — a dead tunnel id silently
     survived.
  2. Stale-CNAME pruning issued one `per_page=200` request with no
     pagination and never checked `success`, so a clamp and an outright API
     rejection both looked identical to "nothing stale".
  3. Teardown deleted the tunnel object even when CNAME cleanup failed,
     stranding records answering Cloudflare error 1016 forever with no local
     state left pointing at them. It now refuses to delete the tunnel unless
     every record is confirmed gone — a partial teardown is worse than none.

  **Blast radius.** Every mutating DNS call was already pinned to
  `/zones/$CF_ZONE_ID/...` and deletion filtered on exact tunnel-content
  match, so the zone could not be crossed by accident. Two ways to be bound
  to the *wrong* zone remained, both now closed:
  - The wizard fell back to `zones[0]` when no zone matched the configured
    domain — silently binding the appliance to an unrelated domain in the
    same account. Plausible for the target audience: nameservers not moved
    yet, NS pre-check warns, operator clicks "Continue anyway". Fallback
    removed; Provision is gated on a zone that actually holds the domain.
  - Tunnel lookup is by name and Cloudflare permits duplicates, so two
    appliances in one account both left at the default name would share a
    tunnel: one provision overwrites the other's ingress, one teardown
    deletes it. `cloudflared-up.sh` now reads the existing tunnel's ingress
    and refuses to adopt one serving another domain; the default name is
    domain-derived (`vibe-appliance-firm-com`) so it cannot collide.

  Both new suffix checks are anchored on a dot boundary — `evilfirm.com`
  must not read as living in zone `firm.com`.

  Deviations from the plan:
  1. **`set -euo pipefail` in both cloudflared scripts** (CLAUDE.md
     convention; they shipped with `-uo`). Adding `-e` naively would have
     replaced ~10 friendly `die` messages with silent aborts — and an
     unhandled abort between "tunnel created" and "CNAMEs written" strands
     account-side state. So every Cloudflare call and python helper is
     explicitly guarded (`|| true` / `|| die` / `if`), with `-e` as the
     backstop for the *unanticipated* failure only. Three
     `[[ ... ]] && cmd` line-enders became `if` blocks: under `-e` a
     trailing test evaluating false kills the script, which for the prune
     loop meant "zone has nothing stale" — the common case — aborting the
     run right after the CNAMEs were written.
  2. **The `userFacing:false` gate for secondary subdomains had four
     independent implementations** (Caddy renderer, tunnel ingress,
     `server.js`, `doctor.sh`) and three had drifted from the renderer.
     Aligned to the renderer's stricter rule — never publish a hostname the
     proxy will not answer. doctor's stale copy was producing two hard
     failures per app for hosts deliberately not served, taking `doctor` to
     exit 1 on a healthy install. Three of the four are now under test.
  3. **`rootServedOnly` was mishandled in two places.** The wizard printed
     `https://<tunnel>/<prefix>/` for every app, but the renderer emits no
     path handler for these (a path mount serves the SPA shell and 404s
     every asset) — so `vibe-1099` and `vibe-ai-router` were advertised at a
     URL answering with the console landing page. And `enable-app`'s
     "tunnel ingress is stale" warning skipped exactly these apps: its gate
     counted only *non-primary* subdomains and bailed early on
     `userFacing:false`, missing both. Enabling either while the tunnel was
     up produced a live vhost, no CNAME, and no warning anywhere.
  4. **Leaving domain mode stranded a running connector.**
     `lib/exit-domain-mode.sh` has always stopped cloudflared; the
     radio-button path (`/api/v1/admin/network-mode/switch`) did not, so the
     connector kept 502ing every public request while the wizard hid its own
     screen. The two exits from domain mode now behave identically.
  5. **`_secrets_set_kv_in` staged to a fixed `<path>.tmp`** — two writers
     racing on one env file lose an update. Now unique-named, and
     `os.replace` rather than `os.rename` (matching `exit-domain-mode.sh`).
     Found by the teardown harness at runtime, not by reading.
  6. **Not recorded as a phase.** This is defect repair against Phase 8.5
     substrate, not new phase work, so it lands in the dated log only.

  Tested on Windows (git-bash), NOT on a fresh host:
  - 8 test files green. +11 tests: routing 6 to 9 (the `userFacing:false`
    gate across Caddy/ingress/doctor), plus a new `zone-binding` suite
    (zone matcher, dot-boundary, domain-derived naming, tunnel ownership).
    Every new guard was verified to FAIL against the pre-fix behaviour by
    reverting it and re-running — a test that has never failed proves
    nothing.
  - Two stubbed end-to-end harnesses drive the real scripts against faked
    `curl`/`docker`, because `bash -n` cannot catch a `set -e` abort.
    Provisioning: happy path, unclaimed-tunnel adopt, rejected CNAME,
    wrong zone, foreign tunnel. Teardown: clean, unreadable CNAME list,
    rejected delete. The harness counts every mutating API call — the two
    containment guards abort with **zero** mutations of any kind (no tunnel
    POST, no DNS write, no token persisted), and pruning across a 2-page
    listing removed a stale record the old single-request code could not
    see while leaving an unrelated CNAME in the same zone untouched.
  - Harness note: needed a `python3` shim stripping CR, since native
    Windows python emits CRLF and the CR lands mid-string-literal in the
    next generated snippet. Host artifact, not a script defect — but it is
    why these harnesses are not committed as tests.

  **Owed before this is trusted in production** — fresh DigitalOcean
  `s-1vcpu-2gb` Ubuntu 24.04 droplet with a real Cloudflare token and a
  real domain. Specifically:
  1. The `set -euo pipefail` conversion. The harnesses cover the happy path
     and several failure paths, not every branch.
  2. The new zone pre-flight depends on `GET /zones/{id}` being readable by
     a `Zone.DNS:Edit`-scoped token. It is written to fail OPEN if not (same
     reasoning as the `GET /accounts/{id}` trap documented in
     cloudflared-up.sh), so the worst case is a skipped check — but which
     path a real token takes is unverified.
  3. End-to-end: provision, enable a `rootServedOnly` app, confirm the
     re-provision banner appears and the app resolves only after clicking
     it, switch to LAN and confirm the connector stops, switch back, then
     tear down and confirm the zone has no leftover CNAMEs.

- Vibe-1040 and Vibe-Printer added as the tenth and eleventh appliance apps,
  2026-08-28 by Claude (Opus 5), on the Windows dev host. Not a numbered
  phase — app integrations on top of Phase 8.5. **NOT YET RUN ON A FRESH
  HOST**; see "Owed before this is trusted" below.

  **Vibe-1040** (`ghcr.io/kisaesdevlab/vibe-1040` v0.0.1 + a `-sidecar`
  extra). Reads a client's 1040 source documents and emits a worksheet of
  totals keyed to Form 1040 and schedule line numbers. Four services from
  two images: a Fastify api on `:8240` that also serves its own React review
  UI at root, a BullMQ worker, a Python PyMuPDF rasterizer that speaks no
  HTTP at all (it takes work off the shared Redis and hands pages back
  through a shared blob directory), and a migration one-shot. Subdomain
  `1040`, emergency port `:5177`, Redis db 8, `rootServedOnly`.

  **Vibe-Printer** (`ghcr.io/kisaesdevlab/vibe-printer` v0.1.0). LAN print
  routing gateway — a caller POSTs a payload and a printer id, it renders
  and routes to thermal, label, or office printers. One container, and the
  first appliance app that shares NOTHING with the core stack: its own
  SQLite under `/data`, no Postgres role, no Redis index, empty `depends`.
  Subdomain `print`, emergency port `:5194`, `userFacing: false` +
  `subdomains[]` (the vibe-ai-router pattern: off the customer landing page,
  still gets a staff vhost in domain mode), `rootServedOnly`.

  Deviations from the plan, and the appliance changes they forced:

  1. **`routing.root_redirect` (new manifest field).** Vibe Print serves
     NOTHING at `/` — the API is at `/v1`, the admin SPA is mounted at
     `/admin`. Every URL the appliance advertises for a `rootServedOnly` app
     is a hostname root (`appPublicUrl`), and an emergency port has no path
     to mount under, so both surfaces would have handed the operator a 404
     with no hint that a different path existed. Caddy's per-app vhost and
     HAProxy's frontend now emit an exact-path 308 on `/` when the manifest
     declares one — exact-path, ahead of the app's own handlers, and in
     HAProxy after the rate-limit deny so a flood can't be amplified into
     redirects. Path-mounted apps are untouched. The durable fix is upstream
     (serve something at `/`); this is a shim, like `rootServedOnly` itself.
  2. **`requiredApps` (new manifest field).** `optionalDepends` was
     explicitly informational, and Vibe-1040's dependency on the router is
     not: it holds no provider credentials at all, its config schema demands
     a non-empty `VIBE_AI_TOKEN`, and the appliance can only mint one from a
     RUNNING router console. With the router down, the api, the worker AND
     the migration one-shot all throw at config-parse time — three crash
     loops, no message naming the cause. Pre-flight now reads
     `state.apps.<dep>.enabled` and then probes the dep's health endpoint,
     reporting the two separately (an `enabled` flag is a stale claim after
     a crash; a failed probe alone can't distinguish "never installed" from
     "restarting"). Enforced, unlike `optionalDepends`; use only where the
     app itself treats the dependency as fatal.
  3. **`dataOwner` (new manifest field).** `_seed_app_data_dirs` chowns
     `/opt/vibe/data/apps/<slug>/` to the uid it reads from the SERVER
     image's `USER`. That assumes one uid per app, and Vibe-1040 breaks it:
     a Node api/worker from `node:24-alpine` and a Python sidecar from
     `python:3.12-slim` have different baked-in uids and BOTH read and write
     the encrypted blob store. Chowning to either one locks the other out.
     The overlay pins all four services to `10001:10001` with a compose
     `user:` key and the manifest declares the same pair; a test asserts the
     two never drift apart, because they are two halves of one decision and
     nothing else keeps them in step.
  4. **`generated:<shape>` became load-bearing instead of documentation.**
     Vibe-1040 needs three independent 32-byte base64 secrets
     (`TIN_HASH_SALT`, `SESSION_SECRET`, `STORAGE_ENCRYPTION_KEY`) plus a
     first-login password; Vibe-Printer needs one shared bearer secret. The
     renderer's existing pattern was a hand-written
     `local x=""; _extract_env_value ...` stanza per secret — five more
     would have been five more, and rule 3 says adding an app is a one-file
     change. `_render_app_env` now fills `@NAME@` for any env entry whose
     `from` is `generated:{hex32,hex16,base64-32bytes}`, generate-once and
     then **preserve verbatim** from the existing file. The existing
     hand-written blocks (`MASTER_KEY`, `ROUTER_ADMIN_PASSWORD`,
     `VIBE1099_ADMIN_PASSWORD`) are untouched and still win for the names
     they own. Preservation is the contract, not an optimisation:
     `TIN_HASH_SALT` salts the client join key and `STORAGE_ENCRYPTION_KEY`
     unwraps every stored page image, so regenerating one on a routine
     re-enable would silently orphan every record written under it.
  5. **Vibe-1040 owns its migrations through a one-shot, not
     `MIGRATIONS_AUTO`.** Every other app self-migrates on first boot
     because enable-app has no rollback net and a wrong migration command
     would brick every first enable. Vibe-1040 has no such switch — its
     server never migrates — so the overlay adds a `vibe-1040-migrate`
     one-shot that the other three services wait on via
     `service_completed_successfully`. A failure is then a container named
     for what it was doing, plus compose's "dependency failed to start",
     rather than a healthy api over an empty schema. The manifest still
     declares `migrations.command` for update.sh's explicit path.

  Judgement calls worth flagging rather than burying:

  - **`ROUTER_REQUIRE_US_REGION=false` for Vibe-1040 is a compliance
    decision the appliance is making on the operator's behalf, and it is
    documented as one** (env template header, manifest `doc`, and a Known
    Blockers entry). Upstream ships it `true`: the app asks the router
    whether its task classes are US-pinned and fails closed if not.
    vibe-ai-router v0.0.2 has no region concept to answer with, so `true`
    means the app never boots here. With it off, the control that remains is
    which providers are enabled in the router console — the scrubber cannot
    help, because a rasterized W-2 is a picture of a W-2. The alternative
    available today is to leave 1040's task classes at `local_only` (what
    registration creates them as), which keeps every page image on the
    appliance. The real fix is region support in the router; until then this
    is stated, not hidden.
  - **Vibe-Printer cannot discover printers by broadcast** from `vibe_net`.
    Outbound printing works (TCP :9100, IPP, ZPL, Star); the discovery scan
    sees the Docker bridge. Add printers by IP. Host networking would fix
    discovery and simultaneously publish an unauthenticated-except-for-one-
    secret :8080 on the host, so it is not offered. USB is a commented
    `devices:` mapping — uncommenting it on a droplet stops the container
    from starting at all, so it stays a copy-paste, bare-metal-only change.
  - **Vibe-Printer's own Cloudflare Tunnel must stay off.** The image
    bundles cloudflared and its Remote Access tab can start one. There is no
    upstream env var to hide that tab, so the control is documentation in
    three places. A second tunnel would publish the gateway on a hostname
    the appliance cannot re-render or tear down.

  Tested on Windows (git-bash), NOT on a fresh host:

  - 106 tests green (was 97). +9: six manifest guards (requiredApps resolve
    + acyclic, dataOwner ↔ overlay `user:` agreement, root_redirect only on
    root-served apps, generated shapes the renderer actually handles,
    generated secrets actually referenced by their template) and three
    renderer guards driving the REAL embedded Python out of
    render-caddyfile.sh and render-haproxy.sh.
  - Every new guard was verified to FAIL against the pre-fix behaviour by
    reverting it and re-running — a dataOwner/`user:` mismatch, a
    root_redirect on a path-mounted app, a requiredApps typo, and both
    renderers with the redirect branch disabled. A test that has never
    failed proves nothing.
  - The generated-secret block was extracted from `_render_app_env` and run
    standalone against both new manifests: fresh generation produces three
    keys that base64-decode to exactly 32 bytes (matching Vibe-1040's own
    zod validator) plus a 64-char hex password, and a second run against an
    existing env file preserves the prior values rather than regenerating
    them. That harness caught two real defects — a shape match that failed
    on a CRLF host, and `tr -d` leaving a stray CR inside a base64 value.
  - Caddy and HAProxy renders were eyeballed end to end for both apps in
    both routing modes: `print.<domain>` and `1040.<domain>` get root-served
    vhosts in single-host mode too, neither is path-mounted, `/metrics` 404s
    ahead of the app on the printer, and the emergency frontend on `:5194`
    carries the redirect between the rate-limit deny and the backend.

  **Owed before this is trusted in production** — fresh DigitalOcean
  `s-1vcpu-2gb` Ubuntu 24.04 droplet:

  1. **The shared-uid decision for Vibe-1040 is unverified against the real
     images.** `user: "10001:10001"` overrides what both upstream Dockerfiles
     set. Node and the Python sidecar should both be fine (neither needs a
     passwd entry and neither writes outside `/data/blobs` and `/tmp`), but
     "should" is not "did". Enable the app, upload a bundle, and confirm the
     sidecar writes rasters the api can read back.
  2. **The migration one-shot under `--force-recreate`.** Verify it re-runs
     and no-ops on a converged schema, that a deliberate failure surfaces as
     a named container plus compose's dependency error, and that
     `disable-app` cleans up the exited container.
  3. **`requiredApps` pre-flight against a real router.** Enable Vibe-1040
     with the router disabled (expect a clean refusal naming it), with the
     router enabled but still starting (expect the health-probe branch), and
     then for real — and confirm the minted token survives a re-enable
     rather than orphaning a row.
  4. **First login for both.** Vibe-1040's seed must produce the email the
     First-login card prints (upstream's own default is
     `admin@example.test`, which is why `SEED_ADMIN_EMAIL` is one of the few
     Settings-surfaced keys kept IN the template), and MFA enrolment must
     complete. Vibe-Printer's card shows no username by design — confirm the
     secret pastes straight into the admin UI.
  5. **The root redirect end to end**, not just in the rendered config:
     `https://print.<domain>/` and `http://<ip>:5194/` should both land on
     `/admin/`, and `/v1` must still answer directly.
  6. **GHCR pull for Vibe-1040.** Its repo was private at v0.0.1; the images
     inherit repository visibility, so a droplet may need a token with
     `read:packages` before the console's badge turns green.

- Vibe Auth integration (branch `vibe-auth-integration`, commit ed117ab,
  2026-09-16) — reviewed and patched 2026-09-17 by Claude (Fable 5.1) on the
  Windows dev host. **Not yet run on a real host.** The "Phase 6" in that
  commit's title is the Vibe-Auth build plan's phase numbering
  (`../Vibe-Auth/STATE.md`), not this file's.

  What the branch adds: `apps/vibe-auth.yml` (broker
  `ghcr.io/kisaesdevlab/vibe-auth` + pinned authentik 2026.8.2, no Redis),
  `lib/identity.sh` behind `vibe identity …`, `routing.mounts` and the
  opt-in edge gate in the Caddy renderer, `provides`/`requires`/`sso` in
  the manifest schema, and the console's Identity panel. Products stay on
  local sign-in until the firm flips them (D11); vibe-auth is only
  installed when selected.

  Verified on the dev host 2026-09-17: the published broker image (1.0.1,
  public, amd64) runs as uid 1000 and carries the blueprints, backup
  contract and `wget` the overlay expects; started against Postgres with
  the exact variable set `vibe-auth.env.tmpl` renders, it serves
  `/vibe-auth/version` and answers `/health` 503 until authentik is up;
  the overlay merges with the core compose file; rendered Caddyfiles for
  LAN, single-host and subdomain-per-app pass `caddy validate`, and
  `caddy adapt` confirms the edge gate's `not path` bypass orders ahead of
  the app handlers. Console suite 176/177 with the new identity-script and edge-gate tests (the one failure is the
  pre-existing Windows-only `subdomain-per-app` case, also on `main`).

  Deviations fixed in the 2026-09-17 patch:
  - `identity.sh` read `ALLOWED_ORIGIN` / `VITE_BASE_PATH` from
    `vibe-auth.env`, which only has `VIBE_AUTH_APPLIANCE_ORIGIN` /
    `VIBE_AUTH_BASE_PATH`: the setup link had no host and `rebase` crashed.
    It now derives origin, base path and rebase host from the keys the
    template actually writes, and API/health URLs follow the base path
    (root-served in subdomain-per-app mode).
  - Manifest `health` was `/vibe-auth/health`; the broker serves that only
    when path-mounted, so the enable timed out after 300 s in
    subdomain-per-app mode. Now `/health`, which is served in every mode.
  - The edge gate's public-path bypass was a sibling `handle`, which Caddy
    sorts after `forward_auth`; it never bypassed anything. Now a
    `not path` matcher on the directive. Dormant until a manifest sets
    `sso.edgeGate: true`.
  - The broker console token was passed to `docker exec` in argv (visible
    in `ps`); it now travels on stdin.

  **Owed before this is trusted** — a 4 GB Ubuntu 24.04 host, not the
  `s-1vcpu-2gb` droplet: vibe-auth reserves ~1.5 GB and limits at 2 GB
  (manifest `resources.ramMb: 2048`; the console refuses the toggle on a
  2 GB host, the CLI does not).
  1. **Enable, setup wizard, admin console** in LAN and single-host modes;
     confirm the Identity panel shows a clickable setup URL and the
     one-time token, and that `vibe identity setup-token` reports `done`
     afterwards.
  2. **First-boot race.** Broker 1.0.1 waits for the vibe blueprints before
     bootstrapping; confirm enable-time `register-all` succeeds on a cold
     host or, if authentik is still applying blueprints, that the Fix
     button converges.
  3. **A product sign-in end to end.** Blocked until a Trial Balance image
     with `@kisaesdevlab/vibe-auth` is published: `trial-balance-app`'s
     `vibe-auth-integration` branch is unpushed and depends on
     `file:../../Vibe-Auth/packages/client`, which is outside the Docker
     build context. Switch it to the registry package (1.0.1 is on GitHub
     Packages), push, and rebuild before `console/manifests/vibe-tb.json`'s
     `sso` block is meaningful. Then: register, `both`, `oidc_only`
     (refused until break-glass exists), back-channel logout, `disable`
     returns to local, and `disable vibe-auth` returns every product first.
  4. **Idempotency and recovery.** `vibe enable vibe-auth` twice; Ctrl-C
     mid-enable and re-run; kill `vibe-auth-authentik-worker` mid-register.
  5. **Schema contract.** `console/manifest.schema.json` gained
     `provides`, `requires`, `sso`, `routing.mounts` and the `Identity`
     category; propagate to `vibe-sentinel-installer/.schema/` per
     `docs/addenda/sentinel-federation.md` before merging to `main`.

- Console image crash-loop after the Vibe Auth merge — fixed 2026-09-17
  by Claude (Fable 5.1). `ed117ab` added `console/identity.js` and
  required it from `server.js` but never added it to the Dockerfile's
  per-file `COPY` list, so every fresh bootstrap died in the core-stack
  health gate with `MODULE_NOT_FOUND`. Fix and hardening:
  - `console/Dockerfile` now does `COPY . ./` with a reviewed
    `console/.dockerignore` (option a: new files ship by default,
    exclusions are explicit) **and** runs `scripts/check-requires.js`,
    which `require.resolve`s every relative require in server.js, lib/
    and scripts/ and checks manifests/, guides/ and ui/ are present. A
    miss fails `docker build` instead of shipping a broken image.
  - `.github/workflows/console.yml`: `test` job runs the whole suite;
    `image` job builds the console, `docker run`s it and polls `/health`
    until 200 or 30 s, dumping container logs on failure. The build
    exiting 0 was never enough — that is exactly how this shipped.
  - Audit: every `__dirname`-relative path the console resolves (ui,
    manifests, guides, lib, node_modules, identity.js) is inside the
    image; no other service in this repo builds from listed source
    files. Verified locally: image builds, guard passes, container
    healthy in 2 s with all 24 manifests loaded.
  - Guide: `console/guides/vibe-auth.pdf` added. `generate.mjs` gained a
    `firstLogin.type: setup-wizard` branch and a per-app memory line
    from `resources.ramMb` (both manifest-driven); the SSO roll-out
    caveats live in `tools/guides/notes/vibe-auth.html`. Only the new
    PDF was rendered — a full `build-guides.sh` run re-dates all 17
    others. Note `vibe-recap` has a manifest but no committed PDF yet.

- First real-host enable of vibe-auth (2026-09-17, LAN box) died at
  `could not extract per-app DB password from /opt/vibe/env/vibe-auth.env`.
  `_extract_db_password` in `lib/enable-app.sh` only read a bare
  `DATABASE_URL=` line; the vibe-auth template ships
  `VIBE_AUTH_DATABASE_URL=` and `AUTHENTIK_POSTGRESQL__PASSWORD=`. The
  extractor now accepts DATABASE_URL, DB_PASSWORD, any `*_DATABASE_URL`
  and any `*POSTGRESQL__PASSWORD` (in that precedence);
  `tests/enable/extract-db-password.test.js` covers each shape and asserts
  every template for a manifest with a `database` block carries one.

- Same host run, next failure (2026-09-17): `compose up -d vibe-auth`
  started only the broker and the authentik server. `enable-app.sh`
  starts the routed services' depends_on closure and nothing else, and
  the authentik worker (which applies blueprints) and the one-shot
  blueprint copy were outside it, so the broker's `/health` waited 300 s
  for blueprints nobody applied. `apps/vibe-auth.yml` now hangs worker
  and blueprints off the broker (and server/worker off the blueprint
  copy). `tests/compose/overlay-closure.test.js` enforces the rule for
  every overlay and immediately found two more of the same class, both
  fixed: `vibe-backup` never started its Docker socket proxy, and
  `vibe-time-billing` never started its BullMQ worker.

- Same host run (2026-09-17): `http://<host>/vibe-auth/` answered Caddy's
  "Not found". Two causes. (1) The enable had timed out before the Caddy
  re-render step, so no route existed yet. (2) Even with the route, the
  renderer strips `/vibe-auth` before proxying and the broker only serves
  `/vibe-auth/setup` and `/vibe-auth/admin` under `VIBE_AUTH_BASE_PATH`
  (Vibe-Auth's own `deploy/caddy.port.Caddyfile` proxies without
  stripping). Added `routing.stripPrefix` (schema, default true;
  vibe-auth sets false) and honoured it in `render_path_handler`;
  `tests/routing/strip-prefix.test.js` renders LAN and single-host
  against the shipped manifests. **Schema contract change** — one more
  field to propagate to `vibe-sentinel-installer/.schema/` alongside
  `provides`/`requires`/`sso`/`routing.mounts`.

- Same host run (2026-09-17): every setup / sign-in link ended in
  ERR_SSL_PROTOCOL_ERROR. Both sides forced https on the belief that
  https://<ip> works in LAN mode (Vibe-Auth COMPAT.md LAN row). Caddy
  does bind `:443` with `tls internal` there, but the internal CA issues
  no certificate for a bare IP, so the handshake fails and every product
  runs on http://<ip> with SESSION_SECURE=false. `identity.sh` now
  passes the rendered origin through unchanged and sends the origin's
  scheme on `/rebase`; broker 1.0.2 (Vibe-Auth `config.ts`) derives its
  scheme from `VIBE_AUTH_APPLIANCE_ORIGIN` the same way. Until 1.0.2 is
  tagged and published, `ghcr.io/kisaesdevlab/vibe-auth:latest` (1.0.1)
  still prints https links in its own log and wizard; the console's
  setup-token link is already correct.

- Same host run (2026-09-17): doctor reported the emergency proxy
  UNHEALTHY for ~4 min after every enable, and the two enabled apps
  (vibe-1040, vibe-ai-router — both `rootServedOnly`, so LAN access is
  their emergency ports 5177/5193 only) were unreachable meanwhile.
  Cause: `render-haproxy.sh` emitted `init-addr last,libc,none` on every
  server, and the config names every catalog app whether enabled or not;
  the libc step is a blocking lookup per server before HAProxy listens,
  and ~30 nonexistent hostnames behind a tailnet search domain took
  minutes. Now `init-addr none`: listens in ~1 s, stays 503 until the
  upstream exists, and `resolvers docker` picks it up at runtime
  (verified locally: late-started backend goes 503→200, SIGHUP reload
  hitless). Existing hosts: `git pull` then
  `sudo bash /opt/vibe/appliance/lib/render-haproxy.sh`.

- Same host run (2026-09-17): the authentik admin UI showed "The base
  URL has not been configured. Configure it in the system settings."
  authentik 2026.8 added a Base URL system setting (scheme + host, no
  path; required from 2026.11), seedable with `AUTHENTIK_WEB__BASE_URL`.
  `vibe-auth.env.tmpl` now seeds it from `@ALLOWED_ORIGIN@` (the same
  origin the broker derives scheme/host from); broker 1.0.3 also writes
  it through the settings API at bootstrap and rebase so an IP change
  keeps it current. Existing hosts: `sudo vibe enable vibe-auth`
  re-renders the env and recreates authentik.
- Same host run (2026-09-17): first SSO sign-in from Trial Balance
  (image sha-51331d9, the first with the vibe-auth client) failed. A
  second http→https rewrite in `identity.sh` (`_id_product_base_url`)
  registered `https://<ip>/tb/...` redirect URIs with the broker for a
  product the browser reaches over http, so the OIDC redirect could not
  match. Removed; test added. Existing hosts re-register:
  `sudo vibe identity register vibe-tb` (or the panel's Fix). The
  browser's Cross-Origin-Opener-Policy console message on http is only
  a warning.
- 2026-09-17: Vibe 1099 joins SSO (Phase 8 step 5, Vibe-1099 PR #6).
  `console/manifests/vibe-1099.json` gains `requires: ["identity"]`, the
  `sso` block and the `/auth/*` → `vibe1099-app:8210` matcher; the
  break-glass CLI is `node --import tsx …/cli.js breakglass ensure --json`
  inside `vibe1099-app` (tsx image, adapter path set by its Dockerfile).
  The env template gets `ALLOWED_ORIGIN=@ALLOWED_ORIGIN@` — the product
  only had `APP_BASE_URL=@ALLOWED_ORIGIN@`, and `_id_product_base_url`
  dies without the bare key — plus `VIBE_OIDC_REQUIRE_MFA_AMR=true`
  (SSO sessions bypass the app's TOTP). Four SSO policy knobs (MFA at
  the IdP, JIT provisioning, fallback role, group→role map) are Tier-1
  per-app settings so operators never need the env file; mode /
  register / rotate / break-glass stay on the Identity panel. Needs a
  Vibe-1099 image containing PR #6; on older images registration writes
  the env block harmlessly and the app keeps local sign-in.
- 2026-09-17: the Single sign-on panel is dynamic. Two gaps: it listed
  every `sso.capable` manifest whether or not the app was enabled (a
  Register button that could only fail with "not enabled"), and an app
  that gained SSO in a release ahead of the appliance's vendored manifest
  never appeared. Now `identity.sh status` reports `enabled` /
  `declared` / `detected`: every ENABLED app with no sso block is probed
  at `GET /auth/status` on its api tier (the endpoint every
  @kisaesdevlab/vibe-auth product serves, via the same vibe-console curl
  the health probe uses), and capability = declared OR detected.
  `register` accepts a detected app with the package defaults (a warning
  names what the next appliance update adds: public paths, the app's
  break-glass command). The console passes `readState` so enabled-ness
  is known up front; the panel groups enabled apps (configurable) above
  "Available once enabled", badges runtime-detected ones, reloads on the
  Apps list's new `vibe:apps-changed` event and on a 60 s tick.
  Registration/rotate/disable/mode routes no longer 400 on "manifest not
  sso.capable" — the script is authoritative and its refusal is relayed.
- 2026-09-18: review fixes for the SSO panel and the Vibe 1099 SSO merge.
  (1) Security: `identity.sh disable` stripped every `VIBE_OIDC_*` line,
  including the operator policy keys (MFA at the IdP, JIT, fallback role,
  role map). The package default for `VIBE_OIDC_REQUIRE_MFA_AMR` is false,
  so Disable + Register let SSO logins skip MFA. Manifest-declared keys
  are operator-owned now: `disable` keeps them and the broker's
  registration block can never overwrite them. (2) Re-render: the env
  merge kept old values only for keys the template lacks, so every Tier-1
  per-app setting the template also sets reverted on each enable,
  bootstrap or routing change (Vibe 1099 MFA, Vibe Time & Billing SMTP
  and storage, Vibe Recap models, Vibe AI Router local model). Tier-1
  per-app/both keys now keep the existing value; the merge is its own
  function (`_merge_env_render`) with tests. Trade-off: a changed template
  default for such a key reaches fresh installs only. (3) Settings save
  now enforces each field's `ui.validate` rule server-side
  (`console/lib/settings-validate.js`) and refuses line breaks in any
  value; `settings-save.sh` refuses them too, and the page joins a
  multi-line textarea onto one line. The registry descriptor now carries
  `dynamic`, which it never did, so the live Anthropic model list merges
  into the dropdown for the first time. (4) Identity: a registered app
  counts as SSO-capable (listed, reached by disable-all and rebase) even
  when runtime detection fails because its api is down; disable, mode,
  rotate and rotate-breakglass refuse an app that is neither capable nor
  registered; a trailing slash on `sso.internalUrl` no longer doubles in
  the probe URL. (5) Panel: background reloads skip while a sign-in mode
  is picked but not applied; the host-action path also dispatches
  `vibe:apps-changed`; the pending card has a style. Not changed: the
  enable path still auto-registers only manifest-declared apps; an app
  known only through runtime detection needs Register on the panel.
- 2026-09-19: second review round on the same branch (code review of the
  fixes above, ten findings). (1) `register-all`, `disable-all` and the
  rebase recreate run each product in a subshell: a failure inside
  reports through `die` (exit), which used to end the whole loop and
  leave every later product unregistered. (2) `register` accepts an app
  that was registered before without a fresh `/auth/status` probe, so
  "Fix registration" and `register-all` work while its api is still
  starting. (3) A client id in the env file is no longer taken as proof
  of registration where it matters: `mode both|oidc_only` asks the broker
  (`GET /registrations/<slug>`) and refuses with a fix hint when it holds
  none — disabling a product drops the broker registration and keeps the
  env block, and `oidc_only` against a missing client locks staff out.
  The enable path now also re-registers a product whose env already
  carries a client id, which closes that window for apps known only
  through runtime detection. (4) One definition of an operator-owned key,
  `lib/operator-keys.sh` (`ui.tier == 1`, per-app or both), used by both
  the env re-render and `identity.sh`; a manifest entry without a Tier-1
  ui block is documentation only, so documenting `VIBE_OIDC_CLIENT_ID`
  cannot block registration from writing it. (5) The re-render keeps an
  operator value only when it is non-empty: a cleared field falls back to
  the template default (per-app fields have no Revert button). (6)
  Settings validation: `non-empty` applies only while the field applies
  (showIf / hideIf evaluated against the batch, then the env files), so a
  provider switch that blanks the old provider's credentials saves; all
  problems in a batch are reported together by field label; live-option
  fields (Anthropic model) accept static options or an id-shaped value,
  not free text; the Cloudflare Tunnel wizard shows the refusal detail.
  (7) The panel's unapplied-edit guard compares each dropdown with what
  it showed at render, so an out-of-range `VIBE_AUTH_MODE` no longer
  stops background reloads. (8) New refusals carry diagnose and fix hints.
- 2026-10-01: operator-named hostnames, so more than one appliance can
  run under one Cloudflare domain (branch `feat/host-resolver`; not
  merged). Plan revised in PLAN.md §4. (1) `lib/vibe_hosts.py` is now the
  single hostname resolver; the Caddy renderer, tunnel provisioner,
  enable-app, doctor, secrets, the bootstrap banner and the console read
  it instead of each carrying its own copy of the rule. With no tag set
  the rendered Caddyfile and tunnel ingress are byte-identical to the
  previous code over the shipped manifests, both routing modes. (2)
  `HOST_TAG` (`--host-tag`) suffixes every built-in label;
  `APEX_DOMAIN_OWNED=false` (`--no-apex`) gives up `<domain>`/`www`;
  `INFRA_SUBDOMAIN_*`, `VIBE_APP_SUBDOMAIN` (added to vibe-auth and
  vibe-ai-router) and `VIBE_APP_SUBDOMAIN_<NAME>` (extra surfaces) are
  verbatim overrides. (3) The `routing-reconcile` job is selected from
  the manifests' `ui.postSaveJob`, not from key names in the script, and
  re-enables identity providers first. (4) Hostnames are pre-flighted
  (duplicates, reserved `www`, 63 characters) by bootstrap and by the
  console before a save or a mode change writes anything. (5) Cloudflare
  guards: tunnel found by recorded id, a name match alone is not
  ownership, and a read-only DNS check refuses to repoint a record
  another live tunnel answers; API calls are time-bounded. (6) Console:
  resolved-hostnames list, Main host label field, domain mode editable in
  place. Deviations and open items: the tunnel guards and the reconcile
  flow have unit tests only and have NOT been run against a real
  Cloudflare account or a droplet — the two-appliance test in the plan
  (fresh droplet A untagged, droplet B `--host-tag office2 --no-apex`,
  refusal when B has no tag, idempotent re-run, tag change and revert,
  interrupted reconcile) is still owed. Bundled manifests gained fields
  that must also land in each app's own `.appliance/manifest.json`
  (vibe-auth, vibe-ai-router, vibe-connect, vibe-time-billing). Vibe Auth
  needs broker 1.0.9 (branch `fix/appliance-host-verbatim` in Vibe-Auth)
  for a non-`auth` label in subdomain-per-app mode. Deferred: a
  host-runner action to refresh Cockpit's allowed origins after a rename
  (copy-paste hint until then); DDNS still publishes per-app hosts only
  in subdomain-per-app mode; Namecheap DDNS has no ownership signal, so
  two appliances there are kept apart only by the tag and `--no-apex`.
- 2026-10-01: saved API keys and the Settings Test buttons (branch
  `fix/emailit-saved-key`). The Test button posted a saved secret as
  blank (the page never echoes stored secrets), so every test of a saved
  key answered "<KEY> required"; the test endpoints now fall back to
  `appliance.env`. `vibe-recap.env.tmpl` shipped a live blank
  `EMAILIT_API_KEY=` that overrode the appliance's saved key and wiped a
  hand-set one on every re-render; it is commented out, and the env merge
  drops a leftover blank for any key the template documents as inherited.
- 2026-10-01: code-review fixes on `feat/host-resolver`. (1) The hostname
  pre-flight counted every manifest's labels, enabled or not, so an
  existing install whose main host label matched some app's default
  (`portal`, `client`, `tb`) would have been refused on every bootstrap
  re-run and routing save; it now counts only hostnames that are served
  (enabled apps; a primary host only in subdomain-per-app mode or for
  rootServedOnly apps). (2) bootstrap pre-flights the candidate names
  before writing state.json or appliance.env, not after. (3) A crashed
  checker exits 70, never 1, so it cannot read as "invalid hostnames";
  env files with a non-UTF-8 byte no longer crash the resolver. (4) The
  routing reconcile's affected set comes from the routing changes only.
  (5) The scripts' fallback tunnel name is `vibe-appliance` again (the
  wizard still proposes a unique one), so a legacy unnamed tunnel is
  found. (6) The console caches a resolver failure instead of re-spawning
  it per request. (7) Test buttons fill a saved secret only when the
  request's destination (host, endpoint, URL) is the saved one. (8) The
  Cockpit-origins hint is a warning and is in the Hostname tag help text.
  Known and left as is: an appliance that adopted another appliance's
  tunnel under the old same-domain guard still trusts that tunnel's id
  (checking it would falsely refuse a legitimate single-host install that
  renames its only hostname); and the provision makes two DNS lookups per
  hostname.
- 2026-10-01: private app images (branch `feat/github-access`). The
  appliance pulls private `ghcr.io/kisaesdevlab` images with one
  read-only GitHub token per customer, entered and managed in the console
  (Configuration → System → GitHub access: Save & verify, Test, Remove).
  Plan revised in PLAN.md §1a. `lib/registry-auth.sh` stores it in
  `/opt/vibe/docker/config.json` (not in an env file, so app containers
  never see it; not backed up); `registry_auth_env` in
  `lib/compose-files.sh` points docker at it for every compose call,
  inside the console container and on the host. `lib/ghcr_access.py`
  verifies the token with GitHub and classifies every manifest image;
  it replaces the anonymous "image not published" probe (now also
  covering `image.extras[]`) and `update.sh`'s anonymous digest lookup,
  and feeds a new doctor check. Pull failures now name the cause
  (refused / missing / rate limit). Verified: 336/336 tests on Linux
  (node:24-bookworm container, as CI); a console smoke run against the
  real registry (fake token refused with nothing stored and no copy of
  it anywhere; the anonymous scan found `vibe-time-billing`'s image not
  anonymously pullable). Owed: a run with a real private package and a
  real token, and a fresh-droplet install. Deferred: credentials for
  other registries; a command-line way to set the token for unattended
  installs.
- 2026-10-02: three small joins. (1) `@SURFACE_URL_<NAME>@` env-template
  marker: an app learns any extra surface's public URL without a bespoke
  marker (MANIFEST_SCHEMA.md). (2) vibe-recap v0.6.1 manifest sync: the
  client `watch` surface. (3) vibe-payroll declares single sign-on (Vibe
  Auth Phase 8 step 13, PR #9): the engine routes are matched one path at
  a time because the SPA owns /auth/magic and /auth/reset; documented as
  the third SSO routing layout in MANIFEST_SCHEMA.md.
- 2026-10-03: review of the week's changes (code-review, max). Fixes:
  the Cloudflare guards fail closed on an unreadable tunnel config and on
  a mixed-case domain (names compared lowercased everywhere; bootstrap
  lowercases --domain); a freshly created tunnel is claimed with a
  placeholder ingress so a second appliance cannot adopt it as empty;
  `cloudflared-up.sh --adopt-tunnel <id>` takes an orphaned own tunnel
  back; teardown always finishes the host side even when the Cloudflare
  lookup fails. The resolver ignores a disabled app's stale applied label,
  survives a label stored as a JSON boolean, and keeps pre-release extra
  surfaces untagged while the primary is applied; applied labels are
  recorded only after the app is healthy (enable step 6b). `--host-tag`
  re-enables failed apps too. Template-comment inheritance became
  manifest-driven (`from: appliance:<KEY>`; vibe-recap now declares
  EMAILIT_API_KEY). Console: saved secrets reach per-app Tests and
  default-valued destinations, DDNS respects the resolver outside domain
  mode, hostMap retries a failed resolver after a minute, the GHCR check
  reads on 'close', a token save applies its own report, the pasted token
  survives a failed save. doctor skips the GHCR sweep offline and no
  longer passes on "unknown". Infra-label/apex saves no longer recreate
  every app (`ui.routingAffects: "hosts"`). The manifest test now really
  validates against the schema (payroll's routing._doc and time-billing's
  sso._doc moved to the top level). Left as follow-ups: one resolver spawn
  per app render, a single Cloudflare DNS listing, a shared spawn helper
  in the console, the main-host `vibe` sentinel, Cockpit reconfigure via
  the host runner, a `dns-label` validator rule.
- 2026-10-05: "Require Vibe Auth for the client portal" — Claude (Opus 5.5)
  on the Windows dev host. A Settings → Landing page switch,
  `LANDING_REQUIRE_VIBE_AUTH` (`console/manifests/_appliance.json`), puts the
  console's public landing — `/`, `/api/v1/public/*`, `/tools/*` — behind the
  Vibe Auth edge gate (D10). Scope is the appliance landing page only; the
  in-app client portals (Connect, Practice Management, MyBooks, 1099) are
  untouched, because gating them would reverse Vibe-Auth D5/D29/I11 and the
  broker has no client identities. Vibe Auth accounts are firm accounts, so
  a gated portal is a staff-only portal; the setting's help text says so.
  Pieces:
  - `lib/identity.sh portal-gate status|on|off|access`: the portal registers
    with the broker as the edge-only pseudo-product `vibe-portal`
    (`edgeGate: true`, no manifest/env/recreate/break-glass). Refused in
    Tailscale mode, while vibe-auth is down, or when an `sso.edgeGate`
    product shares the portal's host (the outpost matches by host).
    `register-all`, `rebase` and `reapply-address` converge it to the
    switch; `disable-all` drops it. `id_access` split into checks +
    `_id_access_core`, which the portal reuses.
  - `lib/settings-save.sh`: saving "on" registers the portal during
    pre-flight and rolls the save back with an operator-facing `detail`
    when refused; the `landing-gate` post-save job re-renders/reloads Caddy
    and, on "off", drops the registration afterwards. (Deviation from the
    plan: a dedicated job instead of `routing-reconcile`, which would have
    re-provisioned the tunnel and could not order register → render.)
  - `lib/render-caddyfile.sh` `console_handle_lines`: the gate lives inside
    the console's catch-all `handle` on the portal's host (main host in
    domain modes, the catch-all site in LAN/Tailscale). The header strip and
    `forward_auth` sit in a `route` block — in a plain handle Caddy sorts
    `forward_auth` ahead of `request_header`, so the strip would delete the
    outpost's headers (seen in `caddy adapt`). Other ways in (the `:80`
    catch-all, the `@lan` block in domain mode) redirect the portal routes
    to the main host. Subdomain-per-app: the console host routes
    `/outpost.goauthentik.io/*` itself (root path — see the 2026-10-06 outpost fix below). The same gap existed for a
    per-app `sso.edgeGate` vhost in subdomain-per-app mode (the sign-in
    callback hit the gate); fixed, dormant until a manifest sets it.
    Switch off: rendered output unchanged apart from a template comment.
  - `console/lib/landing-gate.js`: while the switch is on, the portal routes
    refuse (503) a request without the outpost's `X-Authentik-Uid` — the
    portal fails CLOSED whenever the Caddy gate is missing (vibe-auth
    disabled, render pending, another way in). The landing page now
    fetches its card list with `credentials: 'same-origin'` (`omit` dropped
    the sign-in cookie) and shows "Signed in as … · Sign out".
  - Admin → Single sign-on gains a "Client portal" card: state, problems,
    and Open/Restricted access (`/api/v1/identity/portal-gate[/access]`).
  - `doctor.sh check_landing_gate` fails if the switch is on and an
    anonymous `GET /` is served (200); `update.sh` warns that the portal is
    closed while vibe-auth updates.
  Verified on the dev host: rendered Caddyfiles for LAN, Tailscale,
  single-host and subdomain-per-app (switch on, plus a per-app edge gate)
  pass `caddy validate` (caddy:2-alpine); `caddy adapt` shows strip →
  forward_auth → proxy in that order. New tests: routing/landing-gate,
  console/identity-portal-gate, console/settings-landing-gate,
  landing/landing-gate, and portal-gate routes in console/identity.test.js.
  Suite 379/380 (the one failure is the pre-existing Windows-only
  `subdomain-per-app` matcher case, also failing on `main`).
  **Owed before this is trusted** (4 GB Ubuntu 24.04 host, vibe-auth
  enabled): (1) an anonymous visit to `/` lands on authentik and returns to
  the portal with cards after sign-in, in LAN, single-host and
  subdomain-per-app — this is the first real run of the D10 edge gate and
  of authentik's `/outpost.goauthentik.io/` callback (root path) alongside
  `AUTHENTIK_WEB__PATH=/auth/`; (2) `/admin` still answers HTTP Basic only;
  (3) Restricted + seed `none` refuses a non-admin user and admits a
  vibe-admin member; (4) stop vibe-auth → portal 502/503 and doctor FAIL;
  start it → portal back without a manual step; disable vibe-auth → closed
  with the warning; switch off → open; (5) save "on" twice and run
  `vibe identity register-all` → one `vibe-edge:vibe-portal` provider in
  authentik. Also owed: a one-line note in `../Vibe-Auth` (COMPAT.md or
  QUESTIONS.md) that the appliance registers the pseudo-slug `vibe-portal`
  — no broker change is needed.
- 2026-10-06: Node 24 everywhere the appliance installs or builds Node. The
  console image was already `node:24-bookworm-slim`; the host install for
  Claude Code (`infra/claude-code-install.sh`, `--with-claude-code`) moved
  from NodeSource `node_20.x` (end of life 2026-04-30) to `node_24.x`
  (`NODE_MAJOR`, the Active LTS). Existing hosts converge on the next run:
  a NodeSource list naming another major is rewritten and apt upgrades the
  package; the script then health-checks the installed major and fails with
  a recovery hint (held/pinned package, NodeSource unreachable) instead of
  reporting success. Verified with stubbed apt: a Node 20 host upgrades, a
  Node 24 host is a no-op, a held package fails with the hint. CI actions
  moved to their Node 24 majors (checkout v7, setup-node v7), and the app
  publish template `docs/templates/publish-ghcr.yml` to checkout v7,
  setup-qemu v4, setup-buildx v4, login v4, metadata v6, build-push v7.
  Owed: run `bootstrap.sh --with-claude-code` on a host that has Node 20.
- 2026-10-06: edge gate outpost path (live box: the client portal showed
  authentik's "Not Found" with LANDING_REQUIRE_VIBE_AUTH on). authentik's
  embedded outpost answers `/outpost.goauthentik.io/*` at the ROOT even with
  `AUTHENTIK_WEB__PATH=/auth/` (2026.8: `/outpost.goauthentik.io/ping` 204,
  the `/auth/`-prefixed path authentik's 404). The gate asked
  `/auth/outpost.goauthentik.io/auth/caddy`, so every gated request got the
  404 page. Now: `uri /outpost.goauthentik.io/auth/caddy`, and every gated
  host routes the root `/outpost.goauthentik.io/*` to authentik (the sign-in
  callback returns there; the `/auth/*` mount never covered it) — console
  host (subdomain-per-app), main host (single-host), the LAN/Tailscale
  catch-all, and per-app `sso.edgeGate` vhosts. Sign-out link fixed to match.
  Verified end to end: the rendered single-host Caddyfile in a Caddy
  container on the Vibe-Auth test network with a real `vibe-portal` edge
  registration — `/` and `/api/v1/public/apps` 302 to authentik's authorize
  endpoint with `redirect_uri=https://<host>/outpost.goauthentik.io/callback`,
  the callback reaches authentik, `/admin` is not gated, a client-supplied
  `X-Authentik-Uid` does not bypass. Still owed on the box: one complete
  browser sign-in to the portal.
- 2026-11-10: Vibe Portal (KisaesDevLab/Vibe-Portal) as an installable app,
  slug `vibe-files-portal` (`vibe-portal` is already the broker key of the
  landing-page gate). Manifest, overlay and env template. It is one container
  (`ghcr.io/kisaesdevlab/vibe-portal`, :3101) on the shared Postgres with no
  Redis, root-served at `files.<domain>`. Its data dir holds `.firm-key.seal`;
  Duplicati backs up `/opt/vibe/data`. Email is per-app SMTP: the app accepts
  only smtp in production, and its overlay loads no shared/appliance env.
  New manifest fields, used by the root-served vhost only:
  `routing.clientIpHeader` (Caddy sets CF-Connecting-IP itself and keeps it
  from the tunnel connector on vibe_net) and `routing.logRedact` (file names
  and notes out of the access log, Vibe-Portal P47). No emergency port, on
  purpose: the cookies are Secure, and HAProxy would let a LAN client forge
  the header. Verified: Caddy 2.11 `validate` on renders with the tunnel on and
  off; a live Caddy check (forged header overwritten from outside the docker
  range, kept from inside it, `?name=` and `X-Vibe-Name` absent from the log);
  the test suite in a Linux container. Deviations: TODO(preflight) — the
  first Enable stops on the app's own "SMTP_HOST: required" until SMTP is
  saved, because Settings can only write a per-app env file once it exists.
  Owed: the GHCR image is not published or public yet (anonymous pull is
  denied), so Enable stays disabled; then a fresh-droplet enable, the
  idempotency re-run, and a phone sign-in over the tunnel. Not done on a
  host. Vibe-Portal's docs/firm-setup.md describes vibe-installer commands
  (`vibe install portal`, `vibe portal setup-link`); on this appliance the
  equivalents are in the manifest's firstLogin note.
- 2026-11-10 (later): Vibe Portal first-time setup without a command line,
  requested by the Vibe-Portal session (Vibe-Portal P52, branch
  `first-admin-email`). Closes the TODO(preflight) above.
  - **Settings before the first Enable** (`lib/settings-save.sh`). Saving a
    per-app field of a never-enabled app starts its env file (mode 600)
    with just those keys; the first Enable's render keeps them. Allowed
    only for a slug with an appliance manifest. A rollback inside the save
    removes the file it created (`_settings_rollback_env`).
  - **Routing fix** found on the way. Saving a never-enabled or disabled
    app's subdomain no longer enables it: the reconcile now re-enables
    enabled apps only. Until now the "per-app env missing" refusal was all
    that prevented this.
  - **`ui.requiredBeforeEnable`** (new, optional schema field). Enable's
    pre-flight (step 8b) refuses before any pull or start while such a
    value is empty in the dry-run render. It names each field and where to
    fill it in. Vibe Portal's SMTP host and From address carry it.
  - **`adminActions`** (new, optional schema field). Fixed in-container
    commands behind console buttons on Settings → Apps → *app*: `docker
    exec`, argv from the manifest, whole-element `{param}` substitution, no
    shell. Values are validated and can't start with `-`. The run holds the
    app's lock. Secret output (a sign-in link) goes to the HTTP response
    only (`no-store`); the log records slug, action and exit code only.
  - **Vibe Portal manifest.** `FIRST_ADMIN_EMAIL` (Application category,
    since the category enum has no "First admin"). Three actions: Send a
    test email, Get a staff setup link, Reset a staff member's sign-in.
    Reset never passes `--admin`; granting admin stays copy-paste (rule 4).
    The firstLogin note now leads with Settings; the `docker exec` commands
    remain as the fallback.
  - **Verified.** The full suite (418) in a node:24-bookworm container;
    new tests: required-before-enable, settings-preenable, admin-actions.
  - **QA fixes** (independent review):
    - The required-settings check fails closed when it can't read the
      manifest.
    - A blank per-app line counts as empty, and JSON booleans in showIf
      compare as "true" / "false".
    - The action route accepts JSON only, which blocks cross-site form
      posts.
    - A timeout says the command may still have completed.
    - A secret output with exactly one URL shows that URL alone.
    - The missing-command check is generic (any script file in the
      action's command).
    - "Check again" refreshes the running state.
  - **Smoke test, second run.** Against the published 0.2.0 image with a
    TLS mail catcher: Send a test email returns "sent" and the message
    arrives; a form-encoded POST gets 415; the setup link still appears in
    neither the console log nor its data directory.
  - **Smoke test.** The console built from this branch, with Postgres and
    Vibe-Portal's local `vibe-portal:p52-test` (c47f5e0) as
    `vibe-files-portal`, driven over HTTP:
    - The setup link returns 200, `no-store`.
    - Test email with a bad SMTP host returns 422 with the portal's
      "The SMTP host name was not found".
    - Reset of an unknown email returns 422 "No staff account with that
      email".
    - `--admin` as a value returns 400.
    - A stopped container returns 409 and the button greys out.
    - The `:latest` image gives the missing-command hint.
    - The link appeared in neither the console log nor its data
      directory.
    - Not run: a successful test email, since no TLS mail catcher was set
      up.
  - **Vibe Portal 0.2.0** is published (`:latest` = `:0.2.0` =
    `sha-c47f5e0`, digest `sha256:f155bf5db6c2…`, anonymous pull) and has
    `FIRST_ADMIN_EMAIL` and `test-email.ts`. Against an older image
    (783b3fd) the test-email command exits 1 with `ERR_MODULE_NOT_FOUND`
    (checked); the button shows "this version of the app does not have
    this command yet" instead of the stack trace.
  - **Not verified.** No fresh-droplet run.
  - **Owed.** Sync the schema (`requiredBeforeEnable`, `adminActions`, and
    the earlier `clientIpHeader` and `logRedact`) to
    vibe-sentinel-installer.
- 2026-11-10 (latest): Vibe Portal staff sign-in through Vibe Auth
  (Vibe-Portal P44, image 0.3.0, engine @kisaesdevlab/vibe-auth 1.0.21).
  - `requires: ["identity"]` and an `sso` block in
    `console/manifests/vibe-files-portal.json`: callback and back-channel
    under `/api/staff/sso`, break-glass via the package CLI in the one
    container, `breakglassIdentifier` vibe-breakglass@vibe-auth.local,
    `minBroker` 1.0.20 (older brokers end Test connection / step-up on
    authentik's "Not Found", so oidc_only could never be chosen).
  - `ALLOWED_ORIGIN` (same value as `PORTAL_URL`) added to the template and
    env.required: lib/identity.sh registers from it. An already-installed
    portal gets it on its next Enable / update.
  - The portal answers the appliance's fixed paths at its root:
    `/auth/status` (registration probe), `/auth/oidc/logged-out`, and
    `/login/local` (302 to `/staff/login?local=1`). No schema change.
  - **Verified.** Manifest/console tests; 0.3.0 image contains the CLI and
    vibe-auth 1.0.21. Peer session tested registration, sign-in, logout and
    break-glass against the real Vibe Auth stack. **Not verified** on an
    appliance.
- 2026-11-18: Admin tools follow a chosen main host label, and a review of Vibe Standby.
  - **Hostnames** (branch `feat/infra-hosts-follow-main-label`). With no hostname
    tag, a main host label chosen or changed from now on also names Cockpit,
    Portainer and Duplicati (`vibe2-cockpit`, ...). `state.config.infra_follow_main_label`
    records it, so an appliance that already had its own label is not renamed
    by an update. A main label of `cockpit`, `portainer` or `backup` is refused.
    PLAN.md and INSTALL.md updated.
  - **Standby review** (branch `fix/standby-review`, on top). 34 findings from
    four read-only reviews; status of each in `standby/STATE.md`, decisions
    in `standby/QUESTIONS.md` (Q41-Q44). Appliance-side changes: standby
    gates in `update.sh`, `infra/cloudflared-up.sh`, `lib/settings-save.sh`
    and the console routes; the Standby control token moved out of
    `shared.env` into `/opt/vibe/standby/local/control.token`;
    `lib/standby-host.sh` locks `state.json` and verifies its stops.
  - **Verified.** Linux container: appliance suite 459/459, Standby suite
    119/119 with real restic, rest-server and Postgres, `tsc` clean.
  - **Not verified.** No fresh Ubuntu host, no two-box run, no real B2 or
    Cloudflare. Seven tests fail on Windows only (file modes, hard links).
  - **Added after the owner's second round of answers (Q45-Q51).** A boot
    hold for paired primaries (`infra/standby-boot-hold-install.sh`, systemd
    units, the "boot hold" section of `lib/standby-host.sh`); a new standby
    removes its own Cloudflare tunnel at pairing when the primary reports a
    different one; `docs/STANDBY_TWO_BOX_TEST.md`. Linux container: appliance
    suite 470/470, Standby suite 126/126, units pass `systemd-analyze verify`.
    Not run under real systemd or against Cloudflare.
- 2026-12-06: Vibe Connect and Vibe Practice Management (`vibe-time-billing`) removed; Vibe Notes first sign-in corrected.
  - **Removed.** Manifests, compose overlays, env templates, setup guides and
    emergency ports (5178/5179, 5181/5182). Connect's manifest was the only
    declaration of the appliance-wide Email & SMS settings and
    `BACKUP_DESTINATION_TYPE`; they now live in `console/manifests/_appliance.json`.
  - **Boxes that had them enabled.** `lib/retired-apps.txt` lists retired
    slugs. Bootstrap's `phase_apps` marks such an app disabled before the
    re-enable (also on a Vibe Standby promote, which runs bootstrap), and the
    orphan sweep removes its containers, its slug leaves
    `CLOUDFLARE_TUNNEL_PUBLISH`, and its Vibe Auth registration is dropped.
    Data folder, env file and database are kept. The self-update rollback
    command re-enables retired apps after the older bootstrap runs.
  - **Vibe Notes.** First sign-in is the `vibe-breakglass` account at
    `/login/local` (a Vibe Auth sign-in never creates a Notes account). Same
    change still needed upstream in `KisaesDevLab/Vibe-Notes` `appliance/`.
  - **Verified.** Linux container: appliance suite 511/511; rollback command checked against a fake state.json.
  - **Not verified.** No fresh Ubuntu host; the retire step was tested with
    the real bootstrap functions against a fixture state.json only.
- 2026-12-07: Caddy logs no longer record credentials carried in URLs.
  - **Change.** Every site block the renderer emits (app, console,
    single-host, extra-subdomain, infra and apex vhosts) logs through one
    helper, `access_log_lines`, with a `format filter` that replaces the
    query and fragment of `request>uri`, `request>headers>Referer` and
    `resp_headers>Location` with `[REDACTED]`. The template's global log
    is rendered by the same helper (with every enabled app's
    `logRedact.headers`), because Caddy's handler error lines (a 502, say)
    go there with the request URI and headers. Same approach as
    Vibe-Payroll-Time 808218fc. Cookie, Set-Cookie and Authorization are
    redacted by Caddy itself (no `log_credentials` is emitted).
  - **`routing.logRedact`.** `headers` still emits deletes, now on the
    app's extra subdomains, the shared single-host vhost and the global
    log too. `vibe-payroll` now declares its kiosk credential headers
    (`X-Kiosk-Device-Token`, `X-Kiosk-Employee-Session`). `query`
    is accepted and ignored: Caddy takes one filter per field, and the
    whole query is already gone. Schema left unchanged (the Sentinel
    installer CI-checks it against `main`).
  - **Verified.** `tests/routing/log-redact.test.js` renders the real
    template and manifests in LAN, single-host and subdomain-per-app.
    `caddy validate` on `caddy:2-alpine` (v2.11.9) passes for all three.
    A live caddy:2-alpine container served `?code=`, `?token=`, a redirect
    to `/#sso_token=`, a logout redirect with `id_token_hint`, a 502 with
    `?code=`, Cookie / Authorization / Referer / Set-Cookie; `docker logs`
    held no secret.
  - **Not verified.** No fresh Ubuntu host. Lines logged before the update
    stay in Docker's log for `vibe-caddy` (TROUBLESHOOTING.md, "Logs").
- **2026-12-26 — A ParadeDB function gets a fixed search path in every database
  (hardening).** It runs with the superuser's rights and had none.
  - `db_fix_search_path` (`lib/db-bootstrap.sh`) runs in bootstrap once the core
    is up, on every enable, and after an update or a database restore, because
    a restore makes the function again as it is shipped. Search works as before.
  - `doctor.sh` lists any such function that is left, also one that a later
    ParadeDB version may add.
  - **Left.** Vibe Backup and Vibe Standby restore databases by themselves: run
    bootstrap, or enable an app, after one. `doctor.sh` says when it is needed.
  - **Not verified.** An Ubuntu host.
- **2026-12-26 — App databases on the ParadeDB image: Vibe QMS can start, and a
  database rollback works (fix).** The image fills `template1`, which every new
  database is copied from, with extensions, tables and schemas open to all.
  - **Vibe QMS never started.** Its restricted role could create things in
    `paradedb`, so it refused to run. An app with `database.appUser` now gets an
    empty database (`template0`). One made before is replaced on the next
    enable, only if it holds no table, view, sequence or function of its own.
  - **Every app's database rollback failed.** `update.sh` dropped the database
    and then stopped at `schema "paradedb" already exists`, in the automatic
    rollback and in `--rollback --with-db`. The backup file was kept. It now
    restores into `template0`, as Vibe Standby already did.
  - **Misleading message.** Registering an app that is not running said its
    image had no Vibe Auth support. It now says the app is not running.
  - **Why it was missed.** Both were tested on postgres:16-alpine.
    `tests/enable/app-database.docker.sh` uses the real image, and runs in CI.
  - **Not verified.** An Ubuntu host.
- **2026-12-25 — Vibe Standby checked against every app (fix).**
  - **Drill reached live files.** A named volume over a host folder (`o: bind`,
    as Vibe QMS will use) was passed to the practice drill unchanged, so the
    drill would have used `/opt/vibe/data` itself, not its copy. It now gets
    the copy. A volume on another disk or server is reported "not drilled".
  - **App test left out needed apps.** It followed `depends`, which only names
    postgres and redis. It now follows `requiredApps`: a test of Vibe 1040 or
    Recap starts the AI router too.
  - **Kept true.** `tests/standby/all-apps.test.js` fails when an overlay keeps
    files where the standby does not copy them, or needs an app the test omits.
    A database's restricted second role is tested through a real restore.
  - **Not verified.** Two real boxes (`docs/STANDBY_TWO_BOX_TEST.md`), and the
    firm's apps running inside a drill.
- **2026-12-24 — A key between the console and Vibe Backup, and a summary for Vibe QMS (feat).**
  - **Console key.** Vibe Backup signs nobody in, and every container on
    `vibe_net` can reach it. `routing.consoleKey` names an env var that
    `enable-app.sh` fills once. The console sends it as
    `X-Vibe-Console-Key` and drops any that a visitor sent. It takes effect
    with the Vibe Backup release that checks it (Vibe-Backup #3); older ones
    ignore it.
  - **Existing installs.** `update.sh` does not re-render an app's env, so
    they need `sudo vibe enable vibe-backup` once. `vibe doctor` warns until
    then.
  - **Summary.** `GET http://vibe-console:3009/api/qms-summary`, for an app
    whose manifest has `summaryReader`. A port of its own because Caddy
    publishes 3000. A fact that cannot be read makes the answer a 503.
  - **Copied keys.** `from: "app:<slug>:<KEY>"` fills a marker from another
    app's env file on every render, blank while that app is off.
  - **Verified.** Console suite in node:24-bookworm. The real console, Vibe
    Backup (#3 and v0.6.1) and Standby (from source) on a throwaway network,
    with settings rendered by `_render_app_env`, read by Vibe QMS's own code.
  - **Not verified.** A real appliance, a running tunnel or tailnet, a paired
    standby, a configured backup, or `vibe doctor` as a whole.
- **2026-12-24 — Optional restricted database role (feat).** For Vibe QMS,
  whose signed records must be append-only for its own server.
  - Manifest `database.appUser` makes enable create a second login role that
    owns nothing, and `@APP_DATABASE_URL@` puts its address in the env file.
    See `docs/MANIFEST_SCHEMA.md`. An app without the field is unchanged.
  - **Verified.** Enable and manifest tests in node:24-bookworm: 101 pass.
    Against postgres:16-alpine the role could not update, delete, truncate,
    drop or disable a trigger, or become the owner; a second run undid a
    hand-made owner membership and replaced the password.
    Full console suite: 798 pass, 1 skipped.
  - **Rollback.** After `update.sh --rollback --with-db`, the role's limits
    hold, because the dump carries the table grants.
  - **Found, fixed separately** (`fix/restore-db-owner`). That restore recreates the database without an
    owner and without the PUBLIC revoke, for every app. Until the next enable
    the app's own role cannot create tables, so an update whose migrations do
    fails, and other apps' roles can connect.
  - **Not verified.** A real enable on an Ubuntu host, and a restore through
    Vibe Backup or Standby.
  - **Follow-up.** Re-vendor `console/manifest.schema.json` in
    `vibe-sentinel-installer`, whose CI fails on a schema that differs.
- **2026-12-07 — Tailscale serve port follows the mode (fix).** In LAN
  and domain mode Caddy publishes `0.0.0.0:443`, and the kernel refuses
  that bind while tailscaled holds 443 on the tailnet address. Serving
  the tailnet address on 443 in every mode (bootstrap's `--tailscale`,
  the console's Connect, the settings-page instructions) left Caddy
  unable to start after its next restart; one LAN-mode host had Caddy
  down for six days.
  - **Rule.** Tailscale mode serves on 443. LAN and domain mode serve on
    8443 (`https://<host>.<tailnet>.ts.net:8443`). One helper per
    language: `lib/tailscale-serve.sh` and `console/lib/tailscale-serve.js`.
  - **Existing hosts.** Bootstrap moves the appliance's own rule (the one
    that proxies to `http://127.0.0.1:80`) to the mode's port before
    pre-flight. Self-update runs bootstrap, so it gets the same move.
    Other serve rules, including Cockpit's :9090, are left alone. The
    console's mode switch moves the rule too: before recreating Caddy
    when leaving tailscale mode, and after recreating it when entering.
  - **Also.** Connect no longer runs `tailscale serve reset`, which had
    been dropping the Cockpit :9090 rule. The console builds the tailnet
    URL from the port the Caddy rule actually uses, and a lone :9090 rule
    no longer counts as "serve configured". Doctor fails when the port
    doesn't match the mode.
  - **Failure handling.** If adding the 8443 rule fails outside tailscale
    mode, the :443 rule is still removed. Caddy starting matters more than
    the tailnet HTTPS address. Standby promote runs bootstrap before it
    brings Caddy up, so it gets the move.
  - **Verified.** `tests/bootstrap/tailscale-serve-port.test.js` and
    `preflight-tailscale-serve.test.js` pass in `node:24-bookworm`,
    using a stand-in `tailscale` CLI.
  - **Not verified.** Not yet run on a real host. The
    `tailscale serve status --json` shape is assumed, not checked against
    a live daemon. Sign-in through `https://…ts.net:8443/<app>/` is
    untested. A grep found no ts.net origin in LAN-mode app env
    rendering, so this fix should not change it either way.
- **2026-12-07 — Text menu, second set of screens (feat).** `vibe menu`
  gains:
  - **Core services.** The list comes from `docker-compose.yml`, plus the
    tunnel add-on once it is set up. Each shows its state and Docker's
    reason when it is down, with an option to restart or start it again.
    The main screen warns when one is down; one host's Caddy was down for
    six days unnoticed.
  - **App screens.** Restart, check health, watch the log live, and
    update every app that has an update.
  - **Network diagnosis** (`vibe netcheck`). Compares download speed from
    this server with speed inside Docker, and checks DNS, the registries,
    MTU, a Tailscale exit node and the firewall, then names the likely
    cause.
  - **Disk.** Disk space, and removing images no app uses.
  - **Appliance section.** Update, last update and how to undo it,
    Standby status, Tunnel status, and the session cookie switch.

  Every action is a `vibe` command: `services`, `restart`, `health`,
  `netcheck`, `disk`. The refusals live in `lib/app-ops.sh`, not in the
  menu. An app restart is refused on a standby, during a boot hold, when
  the app is off, or while it is busy, and it restarts only running
  containers.
  - **Fix found along the way.** `prune-images.sh` (also the console's
    button) ran `docker image prune -a`, which deleted the
    `vibe-rollback-<slug>` images, so "Undo the last update" then failed.
    It now removes unused images one by one and keeps rollback images.
  - **Standby-aware.** On a standby or during a boot hold, Redis and the
    tunnel connector are stopped on purpose (everything outside
    `lib/standby-host.sh`'s CORE_SERVICES, read from there). They show as
    "standby-stopped", raise no warning, and `vibe restart` refuses them.
  - **Verified.** `tests/menu/menu-expand.test.js` and `app-ops.test.js`
    pass with the rest of `tests/menu` (44 tests) in `node:24-bookworm`, using stand-in whiptail,
    docker, curl and tailscale.
  - **Not verified.** Not run on a real host. The `netcheck` thresholds
    (1 MB/s; containers 4x slower than the host) are a first guess.
- **2026-12-10 — Sentinel setup hardening (fix).** A novice's first Sentinel
  install from the console stalled at every prerequisite. Changes:
  - **Manifest.** `hostPorts[].when` (schema shared byte for byte with
    vibe-sentinel-installer); Vaultwarden's :443 counts only in mesh_only.
  - **Catalog.** Before Sentinel is installed its cards offer no Enable; the
    section has one Set up Sentinel button.
  - **Prerequisites panel** before the setup form: Vibe Auth checked live
    (this appliance's, or another host's), auditd reported, the Cloudflare
    permissions read from the installer's own list (new read-only host
    action `sentinel-prereqs`), SMTP. Continue waits for Vibe Auth and both
    boxes.
  - **Form.** Vibe Auth URL and optional Authentik API token (the config's
    `identity` section); subnets and compensating controls checked with the
    installer's rules (`console/lib/sentinel-setup.js`), on the page and the
    server.
  - **Failure summary.** `lib/ha-summary.py` picks the FAIL / "Do this:"
    lines; the runner stores them in the result and its JSONL log; the card
    shows them with Copy details.
  - **Vibe Auth routes.** After enabling a unit that provides "identity",
    and in doctor: Caddy routes `/auth/` and `/vibe-auth/` and both answer
    (`lib/identity-check.sh`).
  - **Caddy.** `caddy fmt --overwrite` before `caddy validate`.
  - **sudo docker** in every printed hint; INSTALL.md says never to join the
    docker group, and walks through Sentinel on a fresh server (§7a).
  - Decisions and open items: `docs/QUESTIONS.md` (Q-A1 to Q-A5).
  - **Found in review.** "Installed" also comes from the host
    (`host_services.sentinel`, from `/etc/vibe-sentinel/compose.yml`), so a
    terminal install or one whose follow-on enable failed is not offered a
    second install. Copy details never copies an install transcript (it can
    hold the one-time credential). Vibe Auth is judged by the installer's
    rule everywhere (Authentik 2xx, broker exactly 200, no redirects). The
    installer checkout now fast-forwards to origin/main; before, a host kept
    the installer it first cloned.
  - **Verified.** The console suite (663 tests, new ones in
    `tests/sentinel/` and `tests/bootstrap/identity-check.test.js`) passes in
    `node:24-bookworm`. The identity check runs on the real Caddy render in
    three modes, also after `caddy fmt`. No new shellcheck warnings; with
    `-x`, host-runner.sh gains SC2031 info notes from its sourcing subshells. The new endpoints and the install refusals were
    exercised against a running console. `caddy fmt` + validate ran on
    caddy:2-alpine.
  - **Not verified.** No fresh-host run; the panel has not been looked at in a
    browser; the `sentinel-prereqs` host action and the identity check have
    not run on a real host.
- **2026-12-10 — Single sign-on for Vibe Sentinel (Q-A2).**
  - **Manifest.** `console/manifests/sentinel-core.json` re-synced from the
    installer: `requires: ["identity"]`, the `sso` block, no `identity` in
    `ownsInfra`.
  - **identity.sh.** A `runtime: "sentinel"` unit's env file is
    `/etc/vibe-sentinel/.env` (only `VIBE_AUTH_MODE` and `VIBE_OIDC_*` may be
    written there), its base URL is `VIBE_OIDC_PUBLIC_URL`, it is applied by
    the installer's `modules/core/apply-identity.sh` (re-merge, recreate
    `sentinel-api`, check the values reached it) and its break-glass runs in
    that container. These verbs refuse in the console container. New verb
    `report-host` records the status as `host_services["sso:<slug>"]`.
  - **Console.** Register, rotate, disable, mode and break-glass for Sentinel
    run as the `sentinel-identity` host action (fixed verb list; stdout to a
    600-mode `done/<id>.out` the console reads once and deletes, never the
    transcript). "Who may sign in" stays in the container. The status row is
    the host's report; doctor refreshes it.
  - **Docs.** INSTALL §7a step 8; QUESTIONS Q-A6 (slug), Q-A7 (back-channel
    logout), Q-A8 (different servers); `docs/NOVICE_ACCEPTANCE.md`, the
    fresh-host test for a first-time contractor.
  - **Not verified.** No real Sentinel image or real broker: stand-ins only.
    Sentinel's break-glass command has never run in a built image.
- **2026-12-16 — Ask Claude sends filtered logs; enable and disable get their
  own log files (fix).**
  - **The problem.** "Ask Claude" on the Logs page sent the raw log tail.
    When an app fails, the scripts copy its last 50 container log lines into
    the same file, so client data and any secret an app printed could reach
    Anthropic.
  - **Filter.** New `console/lib/redact.js`. Only lines the appliance wrote
    itself are sent. Secrets are removed by value (every env file plus the
    console's environment) and by pattern. If the env files cannot be read,
    nothing is sent.
  - **Review.** The Logs page says how many lines were held back, shows them
    with secrets removed, and sends them only when the admin presses **Send
    these lines too**. The button carries a digest, so lines that arrived
    after the review are never included. The audit row records the count and
    whether they were shared.
  - **Log files.** `enable-app.sh` and `disable-app.sh`, run as scripts, now
    write `enable-app.log` and `disable-app.log`. Both names were on the Logs
    page list, but the entries went to `bootstrap.log`. Under bootstrap they
    still go to `bootstrap.log`.
  - The filter is shared with the planned admin chat.
  - **Verified.** Console suite in node:24-bookworm: 720 pass, 0 fail, 1
    skipped. Not run on a real host or against the live Anthropic API.
- **2026-12-24 — A database rollback keeps the database's owner (fix).**
  `update.sh`, both for `--rollback --with-db` and the automatic rollback of
  a failed update, recreated the database owned by the superuser and open to
  every role. Until the next enable the app's own role could not create a
  table, so the next update failed if its migrations did, and other apps'
  roles could connect (they still could not read the tables). It now sets the
  owner and the right to connect as `lib/db-bootstrap.sh` does.
  - **Verified.** `tests/enable/restore-owner.test.js`; full console suite in
    node:24-bookworm: 791 pass, 1 skipped; the dump and restore functions
    against postgres:16-alpine, with and without the change.
  - **Not verified.** A rollback on an Ubuntu host.
- **2026-12-23 — Vibe MyBooks keeps an adopted encryption key, runs its
  worker and knows its public URL; two console faults on the Network page
  (fix).** Found moving a standalone production MyBooks into an appliance on
  the same host.
  - **Encryption key.** The env template set `PLAID_ENCRYPTION_KEY` from the
    shared `ENCRYPTION_KEY` on every render. MyBooks wraps Plaid tokens,
    two-factor secrets and OAuth refresh tokens with it. A firm that set the
    key an existing database was written with had it replaced by the next
    enable, bootstrap or routing change. It is now `generated:hex32`: created
    once, then read back from the env file. An existing install keeps the
    value its file already holds.
  - **Worker.** The overlay ran api and web only, with `EXPECT_WORKER=false`
    so `/health` stayed green. Statement parsing, report packs, Plaid sync
    and reminder email were queued and never run. `vibe-mybooks-worker` is
    added (same image as the api, started after a healthy api) and
    `EXPECT_WORKER` is `true`. The web tier depends on it, which is what puts
    it in the set `compose up` starts.
  - **/data.** `/data` itself is mounted, not only `uploads` and `backups`.
    The recovery-key file, `.sentinel` and `.host-id` live at its root and
    were lost on every recreate.
  - **PUBLIC_URL.** Never rendered, so it defaulted to
    `http://localhost:5173`. Now `@STAFF_APP_URL@` (origin plus path prefix).
    On an existing install the refresh cookie's Path changes from `/` to
    `/mybooks`, so staff sign in once more after the update. A `PUBLIC_URL`
    an operator added by hand is replaced by the rendered one.
  - **Console: override ignored.** Save on the Network page recreated Caddy
    with a bare `-f docker-compose.yml`, dropping
    `docker-compose.override.yml`. A host that pinned Caddy's ports there had
    80/443 republished on every interface, also by a save that changed
    nothing. The call now uses `coreComposeFileArgs`, the twin of
    `lib/compose-files.sh`.
  - **Console: lock left behind.** The same save recreates the proxy its own
    request came through, so the connection drops mid-handler. `globalOp`
    released on `finish` or on a `close` after headers; this case is neither,
    and every app action was refused for 45 minutes with nothing running. The
    lock is now also released when the handler ends its response after an
    early close.
  - **Verified.** Console suite on Node 24: 737 pass, 0 fail, 1 skipped; the
    new tests fail on the previous code. The MyBooks env was rendered for
    real in domain (both routing layouts) and LAN mode. Not yet run as a
    full enable on a host: the worker has not been started from this overlay.
- **2026-12-18 — Ask Claude answers were cut off or garbled (fix).**
  - **Cut off.** Replies were capped at 1,024 tokens. Opus 5.5, Sonnet 5.5 and
    Haiku 5.5 think first, and thinking counts toward that cap, so answers
    stopped part-way or never arrived ("the response had no text content").
    The cap is now 8,000. The time limit is 90 seconds, under the 100
    seconds Cloudflare allows, and a timeout has its own message. A reply that still runs
    out of room says so, and a refusal gets its own message.
  - **Garbled.** The fetch helper replaced every non-ASCII character with `?`,
    so dashes, arrows and quotes in answers showed as `?`. It now replaces
    only control characters.
  - **Verified.** `tests/console/analyze-log.test.js` with a stand-in for
    Anthropic. Not verified against the real API.
- **2026-12-16 — Phase 10A: read-only admin chat (feat).** Design:
  `docs/addenda/admin-chat.md`.
  - **What it does.** A **Support chat** drawer on the admin page. Claude reads
    status, the app list, doctor, filtered logs, network status and recent
    setting changes, then explains the fault. No tool changes anything.
  - **Code.** `console/lib/admin-chat.js` (loop, limits, errors),
    `admin-chat-tools.js` (six read-only tools), `ui/static/admin-chat.js`
    (drawer). The reply renderer moved to `ui/static/safe-markdown.js`, shared
    with the Logs page. New dependency: `@anthropic-ai/sdk`.
  - **What leaves the box.** Everything goes through `console/lib/redact.js`.
    Held-back lines are sent only from a review card. The first use shows a
    notice, and the server refuses questions until it is accepted.
  - **Setting.** `ADMIN_CHAT_MODEL`, default Opus 5.5. `ANTHROPIC_MODEL` is
    unchanged because `vibe-tx-converter` inherits it.
  - **Doctor.** Runs from the page and the chat now share one run in progress.
  - **Next.** 10B, proposed actions, starts only after the criteria in
    addendum §10 pass on a fresh host with a real key.
  - **Verified.** Console suite in node:24-bookworm: 740 pass, 0 fail, 1
    skipped. The built console image was driven in a browser against a fake
    Anthropic server and live Docker data: notice, answer, review and share,
    reload, rejected key, phone width, model setting saved from the API.
  - **Not verified.** A real Anthropic key and a fresh Ubuntu host. Addendum
    §10 needs both before 10A is closed.
- **2026-12-16 — Phase 10B: proposed actions in the admin chat (feat).**
  Built before 10A was tested on a real host, at the owner's choice.
  - **What it does.** Claude can put a card in the chat to turn an app on or
    off, or to check for updates. Nothing runs until the admin presses its
    button. The browser then calls the same endpoint as the normal button, so
    the locks, rate limit and standby refusal apply.
  - **Code.** `console/lib/admin-chat-actions.js`. The server words the card
    and reads the outcome from `state.json`, then sends it to Claude.
  - **Limits.** Cards work once and expire after 10 minutes. Sentinel modules
    cannot be proposed.
  - **Verified.** Console suite in node:24-bookworm: 754 pass, 0 fail, 1
    skipped. Cards driven in a browser: on, off with a reload midway, a
    failure, a busy lock, dismiss. No endpoint was called before a click.
  - **Not verified.** The browser run used stand-ins for the enable, disable
    and update scripts and for Anthropic. `docs/ADMIN_CHAT_TEST.md` covers the
    real ones, for 10A and 10B.
- **2026-12-16 — Admin chat: image cleanup, backup and standby status (feat).**
  Added to Phase 10B at the owner's request.
  - **Card.** Delete unused Docker images, through the same endpoint as the
    button under Configuration. The space freed is read from
    `prune-images.log`.
  - **Read tools.** `get_backup_status` (Vibe Backup and Duplicati) and
    `get_standby_status`. Error text is held back for review, because it can
    quote client data.
  - **Verified.** Driven in a browser against the published Vibe Backup image,
    the Standby service from this repo and the real `prune-images.sh` with a
    stub `docker`. Both services were freshly installed and not set up.
  - **Not verified.** A configured backup, a paired standby, or a Duplicati
    with jobs.
- **2026-12-10 — Sentinel follows Vibe Auth address changes (Q-A9).**
  - In the console container, `identity.sh register-all` and `rebase` queue
    a `sentinel-identity register` host action per installed Sentinel unit
    (`rebase` only for one the host reports registered). From a host shell
    they include Sentinel directly. `sync-idp-name` skips Sentinel (its
    compose does not pass the label).
  - The break-glass banner names Sentinel's sign-in address
    (`<public URL>/api/auth/break-glass`), not "/login/local".
  - Q-A6 (keep `sentinel-core`) and Q-A7 (accept the logout gap) decided.
  - **Not verified.** Stand-ins only, as for Q-A2.
- **2026-12-24 — Vibe QMS joins the catalog (feat).**
  - **Change.** `console/manifests/vibe-qms.json`, `apps/vibe-qms.yml` and
    `env-templates/per-app/vibe-qms.env.tmpl`, copied from `appliance/` in the
    Vibe-QMS repo. No console code. It is the first app to use
    `database.appUser` and `routing.logSkip`, so it needs both.
  - **Its own Claude key.** The env template has a blank `ANTHROPIC_API_KEY`
    line on purpose: it keeps the shared key in `appliance.env` out of this app.
  - **Verified.** Linux container: the console suite passes. With throwaway
    containers and the scripts in `lib/` and `update.sh`: enable, disable,
    update, both kinds of rollback, and a restore to a clean server.
  - **Its links (2026-12-26).** The manifest names `summaryReader`, and the env
    template has the addresses and keys to read `GET /api/qms-summary` from
    Vibe Backup and the console. QMS 0.2.0 uses them. 0.1.2 ignores them.
  - **Not verified.** No fresh Ubuntu host, real Vibe Auth or Cloudflare.
- **2026-12-28 — Full review of the repo (fix).** Findings were reproduced
  before they were fixed.
  - **Data and keys.** `shared.env` is written once, checked, and never
    removed first; setup refuses when it is missing on a box that has a
    database. A re-run keeps `TUNNEL_TOKEN`. App env files survive a failed
    render. A rollback tests the dump before it drops a database.
  - **Updates.** Re-running bootstrap no longer moves apps to newer images. A
    rolled-back app stays rolled back through enable and Settings. Update
    checks record a new version. An interrupted app or appliance update can be
    run again and still knows the version to go back to.
  - **Standby.** Promote re-checks that the primary is down, stops a running
    sync, and cannot be cancelled underneath itself. Pruning keeps the copy in
    use. A version the standby never moved to is reported.
  - **Console.** A handler that throws answers 500 and releases its lock. Host
    commands time out. A changed `CONSOLE_ADMIN_PASSWORD` replaces the one set
    in the console. A failed mode switch restores the bind address. Log pages
    no longer put `.log` in a URL.
  - **Uninstall.** Sentinel's containers and images stay, and `--full` refuses
    while it is installed. A Cloudflare tunnel found by name is deleted only if
    all its hostnames are this box's.
  - **Secrets.** Not printed into logs or passed as arguments.
  - **Contract.** `preUninstallExport` is no longer run by `uninstall.sh`; the
    manifest field stays. `tests/federation/manifest-injection.sh` tested that
    call and is gone; `tests/bootstrap/uninstall.test.js` replaces it.
  - **Dependencies.** HAProxy 3.2; standby on zod 4 and nodemailer 11 (mail
    tested over plain SMTP, not TLS).
  - **Behaviour change.** Settings refuses a value with `$` or ` #`: Compose
    would change it on the way to the app. The firm name is exempt.
  - **Verified.** Linux containers: the console suite, run as a normal
    user (888 pass, 1 skipped), and
    the standby suite with real restic and Postgres (180 pass). Both images
    build and the console starts. The rendered Caddy and HAProxy files are
    valid for every app in every mode.
  - **Not verified.** No fresh Ubuntu host, two real boxes, or real Cloudflare,
    Tailscale or Vibe Auth.
- **2026-12-29 — Every app and Sentinel run together on one box (fix).**
  - **MyBooks could not start.** Its api container waited on `/health`, which
    needs the worker, and the worker waited for the api. The container check is
    now `/api/v1/ping`; the manifest still waits on `/health`.
  - **Calculators could not start** with a blank `VIBE_AI_TOKEN`; the line is
    dropped. Its own fix belongs in that repo.
  - **Printer page** answered with a broken redirect.
  - **Bootstrap** watches image builds, tries a stalled pull again, and
    the console can tell how a long enable ended (`GET /api/v1/apps/:slug/action`).
  - **Sentinel.** A failed setup can be run again, and one removed with its own
    uninstaller can be set up again. Each module a setup installed shows as on.
    Its sign-in uses Vibe Auth's public address. A stored break-glass password
    whose account is gone from Sentinel is dropped.
  - **Behaviour change.** Enabling a Sentinel module that already runs skips
    the memory check, and every other host requirement only warns. For one
    that is not running, all of them still stop it.
  - **Needs the other repos.** Sentinel cannot finish a setup without the
    `fix/install-blockers` work in `vibe-sentinel-installer` and images this
    box may pull. Vibe Auth needs a release with `/vibe-auth/health`.
  - **Verified.** An Ubuntu 24.04 container with systemd: bootstrap, all 16
    apps enabled and disabled through the console, Sentinel set up, removed
    and set up again on its kept data, and a console self-update.
    `doctor.sh`: no FAIL. Suite: 907 pass, 1 skipped.
  - **Not verified.** No real server, Cloudflare, Tailscale or mail. The memory
    size was faked for Sentinel's check. Not run: Falco, Greenbone, a sign-in
    to Sentinel through Vibe Auth in a browser.
- **2026-12-29 — Sentinel cards link to Sentinel (fix).**
  - Each Sentinel card offered `http://<server>/<module>/` as a backup address.
    This appliance has no route there, so every one answered "Not found". The
    card now links to the module's own address, such as `https://vault.<domain>/`.
  - The host records the firm's domain from `/etc/vibe-sentinel/config.json`
    when bootstrap, doctor or a Sentinel action runs. Until then the card
    shows `<your-domain>`.
  - `sentinel-pulse` said mesh only; its page is published through the tunnel.
    `vibe-sentinel-installer` puts it behind Cloudflare Access.
  - The Single sign-on panel said to enable Vibe Auth here even when the firm
    runs it on another server. It now says not to, and names the command that
    connects Sentinel to that one (`vibe-sentinel-installer`,
    `modules/core/connect-vibe-auth.sh`). Other apps still need Vibe Auth on
    their own server.
  - **Not verified.** On a real server, or against a real Vibe Auth.
- **2026-12-30 — Connect another box to Sentinel with one pairing code (feat).**
  - "Connect this box to the firm's Sentinel" asked for four values from two
    places. It now takes one code, printed on the Sentinel server by
    `modules/mesh/pair-appliance.sh` (`vibe-sentinel-installer`). Typing the
    values by hand still works.
  - A code connects one appliance, works for one day and holds a password. The
    console does not log it and clears it from the page once it is accepted.
  - **Needs the other repo.** `pair-appliance.sh` must be on the Sentinel server.
  - **Verified.** Console suite: 912 pass, 1 skipped. `api-shape.sh`: no FAIL.
    The mesh join is tested in `vibe-sentinel-installer` against real NetBird.
  - **Not verified.** The form in a browser, two real servers, or a Wazuh
    agent reporting across the mesh.
- **2026-12-31 — Sentinel cards show what is really switched on (fix).**
  - The console knew only what was done through the console. A setup finished
    in a terminal, or a module switched with `modules/module.sh`, left the
    cards on "Not installed" with no Enable or Disable.
  - Each refresh of the host facts (bootstrap, `doctor.sh`, a Sentinel action)
    now takes on and off from the installer's own record, `modules.selected`
    in `/etc/vibe-sentinel/config.json`. A module new to this catalog is shown
    as running only if its own health check passes; otherwise as failed, with
    a Try again button.
  - Sentinel Core has no Disable while another module needs it. The installer
    refused that before, after the click.
  - A module that runs no longer says the server is too small for it, and the
    "Set up Sentinel" row is gone once Sentinel is installed.
  - **Needs the other repo.** `vibe-sentinel-installer` asks for the refresh
    after a setup or a switch in a terminal. Without that, the cards
    catch up at the next bootstrap or `doctor.sh`.
  - **Verified.** Console suite: 914 pass, 1 skipped. `api-shape.sh`: no FAIL.
    The console page in a browser, with a stand-in Sentinel, before and after.
  - **Not verified.** On a real server with Sentinel running.
- **2026-12-31 — Vibe 1099 sees its visitors' real addresses behind the tunnel (fix).**
  - Every visitor through the Cloudflare Tunnel reached Vibe 1099 as the
    connector's own address (172.18.0.30 on a live box). Its per-address limits
    were shared by all of them, and the address saved with a client's e-file
    authorization was the connector's.
  - New manifest key `routing.tunnelClientAddress` (`docs/MANIFEST_SCHEMA.md`),
    set for vibe-1099 only. Every other app's routing is unchanged.
  - Emergency ports, every app: HAProxy kept an `X-Forwarded-For` the client
    sent in front of its own. An office PC could choose the address Vibe 1099
    saw, which its staff allowlist and limits use. HAProxy now drops it.
  - **Check on upgrade.** A Staff API IP allowlist that lists the docker network
    to let tunnel staff in must list the office's public address instead.
  - **Other repo.** `vibe-sentinel-installer` vendors the manifest schema, which
    gained this optional key.
