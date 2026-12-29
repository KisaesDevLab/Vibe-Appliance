# Vibe Appliance — Pre-Deployment Runbook & Checklist

**Status: NOT yet verified on a real host.** Every phase in `docs/PHASES.md`
reads *"Implemented; awaiting fresh-droplet verification"* and **Phase 9 —
the v1 ship gate — has never been run.** This runbook makes that first
end-to-end droplet test turnkey. Treat a clean pass of §7 (failure drills)
and §9 (sign-off) as the gate before pointing a real CPA at it.

**Releasing v0.5.0?** Run §10 too: it covers what changed since v0.4.0,
including upgrading a box that is already on v0.4.0.

Everything here is doable by one operator with a droplet, a domain, and
~30–45 minutes. Copy the boxes into an issue and tick them.

**Handing it to a first-time IT contractor?** Run
[NOVICE_ACCEPTANCE.md](NOVICE_ACCEPTANCE.md) first: one fresh server, the
appliance, Vibe Auth and Sentinel, two planted mistakes and a re-run, with a
log of every place the tester got stuck.

---

## 0. Before you touch a droplet

- [ ] A domain you control DNS for (e.g. `firm.example`).
- [ ] Decide the mode: **domain** (public, real TLS or Cloudflare Tunnel),
      **lan** (NUC under a desk, HTTP only), or **tailscale** (private).
- [ ] For **Cloudflare Tunnel**: a Cloudflare account with the domain's zone,
      and an API token scoped **Account → Cloudflare Tunnel:Edit** AND
      **Zone → DNS:Edit** on that zone.
- [ ] For **DNS-01 wildcard** (opt-in, firewalled :80): same token but
      **Zone:DNS:Edit** only, plus the custom Caddy build (see PLAN §4.1).
- [ ] Confirm the app images you plan to enable are published (they are —
      see §8 image-availability table; `vibe-1099`'s three images published
      2026-07-28). **`vibe-1099` needs image ≥ 0.1.1** (the GHCR tag has no "v") — 0.1.0 refuses the
      plain-http base URLs LAN/Tailscale modes render; 0.1.1 ships
      `ALLOW_HTTP_BASE_URLS` (the appliance env template sets it), verified
      working in LAN mode on a live appliance. Its first-login bootstrap
      needs the release containing upstream PR #5 — on older images the
      seed fails soft and no login exists yet.

## 1. Provision the host (canonical target)

- [ ] Fresh **DigitalOcean `s-1vcpu-2gb`, Ubuntu 24.04 LTS x64**, no extras.
      (Hetzner CX22 / a local Ubuntu 24.04 VM are the Phase-9 alternates.)
- [ ] Set a real hostname: `sudo hostnamectl set-hostname vibe` (NOT
      `localhost` — pre-flight rejects it).
- [ ] For domain mode: point DNS at the droplet **before** install —
      an A record for `${tunnel_subdomain}.${domain}` (default
      `vibe.<domain>`) → droplet IP, OR (tunnel) let the wizard create the
      CNAME.

## 2. Install (Phase 1–8 in one run)

```bash
# Domain mode, HTTP-01 (port 80 reachable):
curl -fsSL https://raw.githubusercontent.com/KisaesDevLab/Vibe-Appliance/main/bootstrap.sh | sudo bash -s -- \
  --mode domain --domain firm.example --email admin@firm.example

# Add --tailscale --tailscale-authkey tskey-... to also expose over a tailnet.
# LAN mode:      ... | sudo bash -s -- --mode lan
# Tailscale-only:... | sudo bash -s -- --mode tailscale --tailscale-authkey tskey-...
```

- [ ] The run prints `[PHASE n/8]` banners and ends with a credentials block.
- [ ] `sudo cat /opt/vibe/state.json` — every phase `"status":"ok"` (or a
      deliberate `"skipped"`).
- [ ] `/opt/vibe/CREDENTIALS.txt` exists, mode `600`, has the console admin
      password.
- [ ] `http(s)://<host-or-domain>/` → the warm-editorial landing page.
- [ ] `/admin` → basic auth (`admin` + the password) → Status panel shows
      Docker version, RAM/disk, and the 4 core containers healthy
      (caddy, postgres, redis, console).
- [ ] **Idempotency:** re-run the exact same install command → no Docker
      reinstall, secrets unchanged (diff the admin password before/after),
      landing page still up.

## 3. Enable apps (one at a time on a 2 GB box)

For each app you want (`vibe-tb`, `vibe-mybooks`, …) in **/admin → Apps**:

- [ ] Click **Enable**. Within ~2 min the card goes healthy.
- [ ] Its URL serves the app (see §6 for the exact URL shape per routing mode).
- [ ] The app's first-login works (admin card shows the credentials per the
      manifest's `firstLogin`).
- [ ] **Toggle OFF** → URL 502s, data preserved
      (`sudo docker exec vibe-postgres psql -U postgres -l` still lists the
      app DB). **Toggle ON** again → same data + credentials survive.

## 4. `vibe doctor`

- [ ] `sudo vibe doctor` → all PASS on a healthy install.
- [ ] Stop a dep (`sudo docker stop vibe-postgres`) → doctor FAILs with a
      recovery hint; `docker start vibe-postgres` → back to PASS.

## 5. Cloudflare Tunnel (if using it)

- [ ] /admin → **Configuration → Network → Cloudflare Tunnel** wizard: paste
      the token, **Verify** (auto-fills account/zone IDs), tick apps to
      publish, **Provision**.
- [ ] From a network **outside** the LAN (cellular):
      `curl -sI https://<tunnel-host>/` returns 200/302/401 (not 5xx).
- [ ] `sudo docker logs vibe-cloudflared --tail 30` shows
      `Registered tunnel connection`.

## 6. Routing mode (single-host vs subdomain-per-app)

`DOMAIN_ROUTING_MODE` (Settings → Network → "App routing layout"):

- **single-host (default):** apps at `https://<tunnel-sub>.<domain>/<prefix>/`
  (e.g. `vibe.firm.example/tb/`). One cert, one tunnel CNAME.
- **subdomain-per-app:** apps at `https://<subdomain>.<domain>/` (root),
  one CNAME + tunnel ingress rule per app; per-app subdomain editable in
  Settings → Network. Root-base-only SPAs (`vibe-1099`, `vibe-1040`, `vibe-ai-router`, `vibe-printer`)
  no longer force this mode: their manifests declare `rootServedOnly`,
  which gives them a root-served vhost at their own subdomain in BOTH
  routing modes (see docs/addenda/emergency-access.md).

### More than one appliance under one domain

- [ ] Every appliance after the first: `--host-tag <tag> --no-apex` at
      bootstrap (or *Hostname tag* + *This appliance owns the bare
      domain = No* in Settings → Network).
- [ ] Settings → Network → **Hostnames this appliance serves** lists no
      name the other appliance uses.
- [ ] Each appliance has its own Cloudflare Tunnel (the default name is
      `vibe-appliance-<domain>[-<tag>]`); provisioning one leaves the
      other's CNAMEs untouched.
- [ ] `subdomain-per-app` + Vibe Auth on a tagged appliance: Vibe Auth
      is 1.0.9 or newer.

If you switch modes or change a subdomain:

- [ ] Save runs the `routing-reconcile` job (re-render env + force-recreate +
      Caddy + re-provision tunnel). Watch for the "Saved" banner.
- [ ] **Login POST regression guard (the reason per-app subdomains were once
      reverted):** after switching to subdomain-per-app,
      `curl -i -X POST https://<sub>.<domain>/<app-login-endpoint>` returns
      the app's real 200/401 — **not a 302** (a 302 would silently break
      logins). If you see a blank page / 404 assets, the app's image
      doesn't serve at a root base path → that's an upstream fix.

## 7. Failure-injection recovery drills (the actual moat — Phase 9)

- [ ] **Interrupt mid-install:** Ctrl-C during phase 7, or
      `sudo docker kill vibe-postgres` mid-enable. Re-run the install
      command → converges, no manual cleanup.
- [ ] **Atomic Caddy render:** edit `caddy/Caddyfile.tmpl` to inject a syntax
      error, re-run bootstrap → phase 6 fails at validation, the **live**
      Caddyfile is untouched, existing sessions keep working. Restore, re-run.
- [ ] **Corrupt an env file** → `vibe doctor` catches it with a usable hint.
- [ ] **Cert / DNS mismatch** (point a subdomain at a wrong IP) → doctor's
      DNS check WARNs with the fix.

## 8. Update-flow drill + image-availability

Update path is manifest-driven (`update.sh --check` → `/api/v1/update/:slug`
→ rollback via `vibe-rollback-<slug>` tags). Every app below is published on
GHCR and update-ready (audited 2026-07-24):

| App | server image | client | extra | published? |
|---|---|---|---|---|
| vibe-tb | vibe-tb-server | vibe-tb-client | — | ✅ |
| vibe-mybooks | vibe-mybooks-api | vibe-mybooks-web | — | ✅ |
| vibe-payroll | vibe-payroll-api | vibe-payroll-web | — | ✅ |
| vibe-tax-research | vibe-tax-api | vibe-tax-web | — | ✅ |
| vibe-calculators | vibe-calculators-server | vibe-calculators-client | — | ✅ |
| vibe-tx-converter | vibe-tx-converter | — | — | ✅ |
| vibe-1099 | vibe1099-app | vibe1099-web | render | ✅ (2026-07-28; use ≥ 0.1.1 — see Known blockers) |
| vibe-1040 | vibe-1040 | — | sidecar | ✅ (v0.0.1, 2026-08-26) |
| vibe-ai-router | vibe-ai-router | — | — | ✅ |
| vibe-printer | vibe-printer | — | — | ✅ (v0.1.0) |

(`vibe-glm-ocr` and `vibe-shield` were removed from the appliance — 2026-07-24;
`vibe-connect` and `vibe-time-billing` — 2026-12-06.)

`vibe-ai-router` runs **two containers from that one image**, split by
`ROUTER_ROLE`: `vibe-ai-router` (gateway, `:8220`, internal-only `/v1`) and
`vibe-ai-router-console` (admin UI, `:8222`, the surface Caddy fronts). Only
the console is routed; the gateway is reached by container DNS on `vibe_net`.
Its manifest declares `health_extra` so both tiers get probed — the console
alone being healthy is not enough.

- [ ] /admin → Apps → an "Update available" badge appears after
      `update.sh --check` (nightly, or POST `/api/v1/update/check`).
- [ ] Click **Update** on one app → new image pulls, DB is backed up, health
      re-checked, badge clears, history logged.
- [ ] **Rollback drill:** pin a deliberately broken tag, update → automatic
      rollback restores the prior image + DB, error surfaced with a hint.

## 9. Ship-gate sign-off (Phase 9)

- [ ] Full clean install on all three host types (DO / Hetzner / bare-metal
      or VM), each **timed < 15 min** from `curl | bash` to healthy apps.
- [ ] All failure drills (§7) recover **without external help**.
- [ ] The update rollback drill (§8) passes.
- [ ] **A non-engineer (ideally a CPA) walks this doc + `docs/INSTALL.md` on
      a fresh host and reaches working apps without contacting Kurt.**
      ← this is the real gate.
- [ ] Append `Phase 9 verified <date> on <hosts>` to `docs/PHASES.md`.

## 10. v0.5.0 release gate (what changed since v0.4.0)

v0.4.0 (2026-10-06) is the last tag. Everything below has passed the
automated suites (console 512/512 and Standby 163/163, in a Linux container) but
has **never run on a real host**. Do §1–§9 on a fresh droplet first, then
these. Tick them before tagging v0.5.0.

### 10.1 Upgrade a box that is already on v0.4.0 (existing customers)

This is the path every current customer takes, so it matters more than a
fresh install.

- [ ] Fresh droplet, install **v0.4.0** (clone, `git checkout v0.4.0`,
      `sudo ./bootstrap.sh --mode lan`). Enable Vibe-TB, MyBooks and
      **Vibe Connect** (so the retire step has something to retire).
- [ ] Put a little data in TB and MyBooks (one client, one entry).
- [ ] Update the box to `main` **from SSH**, not the button:
      `sudo systemd-run --collect --unit=vibe-self-update --setenv=HOME=/root -p StandardOutput=append:/opt/vibe/logs/self-update.log -p StandardError=append:/opt/vibe/logs/self-update.log bash /opt/vibe/appliance/lib/self-update.sh`
      (its own unit, so a dropped SSH session does not stop it).
      v0.4.0's **Update the appliance** button never works: the update
      it starts is killed as soon as the button's helper exits (the status
      stays on `launch` and the log stays empty). Fixed for v0.5.0 and
      later; v0.4.0 customers need this one SSH update, so say so in the
      release notes. `/opt/vibe/logs/self-update.status.json` ends `ok`.
- [ ] On the updated box, press **Update the appliance** once (nothing new
      to pull is fine): the status leaves `launch` within a minute.
- [ ] Vibe Connect is gone from the Apps page (its manifest was removed, so
      the console does not list it) and `state.json` marks it `retired`.
      Its env file, data folder and database are still there. Nothing in
      the console tells the operator the data was kept: the release notes
      must.
- [ ] TB and MyBooks data is unchanged; `vibe doctor` is green.
- [ ] Run the `rollback_cmd` from the status file → box is back on v0.4.0.
      That command was written by v0.4.0's own update script, so it does
      **not** turn Vibe Connect back on or restore the Cloudflare tunnel.
      Then run `sudo bash /opt/vibe/appliance/lib/enable-app.sh vibe-connect`
      (and `sudo bash /opt/vibe/appliance/infra/cloudflared-up.sh` on a
      tunnel box) → Connect healthy, its data intact. Put both commands in
      the release notes' rollback section. Update forward again (from SSH
      again: the box is back on v0.4.0's button).
- [ ] Re-run `sudo /opt/vibe/appliance/bootstrap.sh` once more → no changes
      (idempotency).

### 10.2 Firewall (new: setup turns UFW on)

- [ ] On the fresh install, `sudo ufw status` shows active with SSH (22),
      80 and 443 allowed. **Open a second SSH session before you log out of
      the first** — if SSH is locked out, that is a release blocker.
- [ ] On the upgraded v0.4.0 box, UFW is turned on once and SSH still works.
- [ ] `--no-firewall` on a re-run leaves UFW alone and is remembered.

### 10.3 Single sign-on (Vibe Auth)

- [ ] Enable Vibe Auth, then MyBooks. Firm staff sign in at `/login/firm`
      through Vibe Auth; the break-glass local login still works.
- [ ] Vibe Portal staff sign-in through Vibe Auth.
- [ ] Vibe Tax Research: sign-in through Vibe Auth. A user **without MFA**
      is refused (MFA-AMR is on by default); with MFA they get in.
      `/admin/queues/` opens for an admin and is refused for a non-admin.
- [ ] Vibe Notes: first sign-in works; enabling it without its required
      apps shows the plain "needs …" message, not an error.

### 10.4 Vibe Backup (needs Vibe-Backup PR #1 merged and a `v*` tag)

The compose file pulls `vibe-backup:${APP_TAG:-latest}`, so the image a
customer gets is whatever the last Vibe-Backup release published.

- [ ] With a real Backblaze B2 bucket: setup wizard → first backup → restore
      one file from the B2 copy.
- [ ] Add a second disk to the droplet (DO volume) mounted for
      `/var/lib/vibe-backup-local`: the local folder turns **on** by itself.
      On a box without the second disk it stays off; if forced on, the
      panel says "on the appliance's own disk".
- [ ] Rotate the B2 key from the panel; old printed recovery kit is flagged
      stale at the next B2 health check (at most ~15 minutes apart) after
      the old key is deleted in Backblaze.
- [ ] Start over (wipe and re-setup) from the panel.

### 10.5 Vibe Standby

- [ ] Work through `docs/STANDBY_TWO_BOX_TEST.md` on two test boxes,
      including the practice drill and a promote. About half a day.

### 10.6 Tag

- [ ] §1–§9 and §10.1–§10.5 ticked, or each gap written down as a known
      limitation in `docs/RELEASE_v1.md`.
- [ ] Bump `"version"` in `console/package.json` to the release number
      (`0.5.0`) in its own `chore(release): v0.5.0` commit on main, the
      way v0.4.0 was done (`git show 8d55d36 --stat`). There is no
      committed `console/package-lock.json` (it is gitignored), so
      package.json is the only file to change.
- [ ] `git tag -a v0.5.0` on main and push the tag. (If PR #24, the public
      release channel, has merged by then, follow `docs/RELEASING.md`
      instead; releases must be signed before the repo goes private.)

---

## Known blockers & gotchas (from the 2026-07-24 pre-deploy audit)

- **`vibe-1099` needs image ≥ 0.1.1** (GHCR tag, no "v"; images published 2026-07-28; 0.1.0
  crash-loops on the plain-http base URLs LAN/Tailscale modes render —
  fixed by `ALLOW_HTTP_BASE_URLS` in 0.1.1, which the appliance env
  template sets; LAN mode verified live on :5176 the same day). Routing
  mode doesn't matter: the manifest's `rootServedOnly` serves it at
  `1099.<domain>` in both domain modes. **First login needs the release
  containing upstream PR #5** (`pnpm bootstrap:firm`): on older images the
  seed exits non-zero (missing script), enable-app warns and continues,
  and NO login exists — update the app once that release ships and
  re-enable; the seed retries automatically. Its demo `pnpm seed` injects
  demo data + `admin@demo.firm` — do NOT run it in production.
- **`vibe-1040` will not enable until `vibe-ai-router` is enabled and
  healthy.** Not a soft dependency: this app holds no provider credentials
  of its own, and its config schema requires a non-empty `VIBE_AI_TOKEN`,
  which the appliance can only mint by talking to a running router console.
  Without it the api, the worker AND the migration one-shot all exit at
  import time. The manifest declares `requiredApps`, so enable-app refuses
  up front and names the app to turn on — but if you are scripting an
  unattended install, order the enables: router first, wait healthy, then
  1040.
- **`vibe-1040` ships with `ROUTER_REQUIRE_US_REGION=false`, and that is a
  real compliance decision, not a default.** Upstream ships it `true`: the
  app asks the router whether its task classes are US-pinned and refuses to
  start if they are not. vibe-ai-router v0.0.2 has no region concept to
  answer with, so `true` means the app never boots on this appliance. With
  the assertion off, what keeps taxpayer page images out of non-US
  inference is which providers you have enabled in the router console —
  the scrubber cannot help here, because a rasterized W-2 is a picture of a
  W-2. The alternative available today is to leave 1040's three task classes
  at `local_only` in the router console (that is what registration creates
  them as) so they never leave the appliance. Read the header of
  `env-templates/per-app/vibe-1040.env.tmpl` before processing live client
  data either way.
- **`vibe-printer` cannot discover printers by broadcast.** It sits on
  `vibe_net` like every other app, so outbound printing works (TCP :9100,
  IPP, ZPL, Star) but the Printers tab's discovery scan sees the Docker
  bridge, not the office LAN. Add network printers by IP. USB printers need
  the `devices:` mapping in `apps/vibe-printer.yml` uncommented, which is a
  bare-metal-only, copy-paste change — it is commented out because a
  device mapping for a path that does not exist stops the container from
  starting at all.
- **Do not start `vibe-printer`'s own Cloudflare Tunnel** from its Remote
  Access tab. The appliance's Caddy + tunnel own ingress; a second tunnel
  publishes the print gateway on a hostname the appliance does not know
  about, cannot re-render, and cannot tear down when you leave domain mode.
  There is no upstream env var to hide that tab.
- **Vibe Sentinel on the same host: `:443` collides.** This appliance's Caddy
  binds `0.0.0.0:443`; Sentinel's Vaultwarden binds `<mesh-ip>:443` in
  `mesh_only` mode, and a wildcard bind wins over a specific one. Run
  Vaultwarden in `tunnel` mode, or give Sentinel its own host. Two Cloudflare
  Tunnels on one zone are fine - the stale-CNAME pruning only deletes records
  pointing at this appliance's own tunnel id. Full detail in
  [`docs/addenda/sentinel-federation.md`](addenda/sentinel-federation.md).
- **Per-app subdomain routing (PR #3) is unmerged** — merge it before relying
  on `subdomain-per-app`.
- **`vibe-tax-research` container rename (this branch):** containers/services
  are now `vibe-tax-api` / `vibe-tax-web` (matching the published images) so
  the console shows its build version and rollback uses its primary path. On
  an install that already ran the OLD names, remove the leftovers with
  `sudo docker rm -f vibe-tax-research-api vibe-tax-research-web`. Never use
  `docker compose up --remove-orphans` or `docker compose down` here: all apps
  share one compose project, so either one takes other apps down too.
- **Email/SMS for `vibe-1099`:** it reads `SMTP_PASS` / `SMTP_FROM`, but the
  appliance stores `SMTP_PASSWORD` / `EMAIL_FROM` — set the two aliases in
  its per-app env if you wire SMTP.
- **Console shows no app version** for any app whose running container name
  ≠ `basename(image)` — audited clean across all apps as of 2026-07-24.
