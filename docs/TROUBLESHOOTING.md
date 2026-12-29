# Troubleshooting

A symptom-keyed guide. Find the line that matches what you're seeing
and follow the diagnose / fix steps. Every error the appliance prints
points back to one of these entries.

If you can SSH to the host, **always run `sudo vibe doctor` first**.
It prints exactly which check failed and what to do, and it knows
the active mode (LAN, domain, Tailscale) so the hints are scoped.

---

## Reading this

Each entry has the same shape:

```
### Symptom

What you're seeing.

**Diagnose:** one or two commands that confirm the problem.
**Fix:** the change that resolves it.
**Why:** (when useful) what was actually wrong.
```

If you don't see your symptom, run `sudo vibe doctor --json` and
attach the output to a support request — that's the artifact that
saves the most time on a back-and-forth.

---

## Set up Sentinel failed

### Symptom: the Sentinel card says "<action> failed" with a list

The list is the installer's own summary: one problem per item, each with a
"Do this:" step, then the command to run next.

**Diagnose:** the full transcript:
`sudo cat /opt/vibe/logs/host-actions/<id>.log` (the id is in the card's
message). The same lines are in `sudo vibe logs host-actions`.
**Fix:** do each "Do this:" step, then check the saved answers without
changing anything:
`sudo bash /opt/vibe-sentinel-installer/install.sh --preflight-only`. When it
passes, press **Set up Sentinel** again. If the cards now offer Enable
instead, the install got far enough to count as installed and Set up is
refused; finish it with its saved answers on the server:
`sudo bash /opt/vibe-sentinel-installer/install.sh`. To change one answer:
`sudo bash /opt/vibe-sentinel-installer/install.sh --reconfigure cloudflare`
(or `vibe-auth`, `subnets`, `modules`, `smtp`).

### Symptom: Set up Sentinel's first screen says Vibe Auth "Authentik answers, but the broker does not"

**Diagnose:** `sudo vibe doctor` → "Identity routes · vibe-auth";
`sudo grep -n auth /opt/vibe/data/caddy/Caddyfile`.
**Fix:** `sudo bash /opt/vibe/appliance/bootstrap.sh` re-renders Caddy's
routes; if the broker itself is down, Disable then Enable Vibe Auth in the
Apps tab.
**Why:** Sentinel reaches the broker at `/vibe-auth/` on the same host as
`/auth/`; a render without that route, or a stopped broker, fails its install.

---

## Panic switch — back out of domain mode fast

If the appliance is in domain mode and something has gone sideways
(certs failing, Cloudflare Tunnel unhealthy, admin unreachable from
the public domain), drop back to LAN mode in one command:

```
sudo bash /opt/vibe/appliance/lib/exit-domain-mode.sh
```

This stops the cloudflared container, sets `state.config.mode=lan`,
clears the domain, flips `CLOUDFLARE_TUNNEL_ENABLED=false`, re-renders
the Caddyfile in LAN mode, and reloads Caddy. Idempotent — safe to run
even when already in LAN mode.

After it finishes the appliance is reachable at
`http://<host-ip>/admin`, with apps at `http://<host-ip>/<prefix>/`
(`<prefix>` = slug minus the `vibe-` prefix; e.g. `/tb/`, `/mybooks/`).

To return to domain mode when you've fixed the underlying issue:

```
sudo bash /opt/vibe/appliance/bootstrap.sh --mode domain --domain <yours>
```

To FULLY tear down the Cloudflare Tunnel (delete the tunnel object +
CNAMEs at Cloudflare — the panic switch above only stops the local
container, leaving Cloud-side state intact):

```
sudo bash /opt/vibe/appliance/infra/cloudflared-down.sh
```

---

## Cloudflare Tunnel — emergency recovery

### Symptom: "wizard reports Tunnel is up" but apps 502 from the public internet

The connector dialed Cloudflare's edge successfully, but the tunnel
forwards to `https://caddy:443` inside `vibe_net` and Caddy is serving
a stale (pre-tunnel) config — usually because Caddy reload failed
silently during the original provision.

**Diagnose:**
```
sudo docker logs vibe-caddy --tail 30
sudo docker logs vibe-cloudflared --tail 30
sudo grep CLOUDFLARE_TUNNEL_ENABLED /opt/vibe/env/appliance.env
```

If `appliance.env` says `CLOUDFLARE_TUNNEL_ENABLED=true` but Caddy's
logs show ACME / Let's Encrypt failures (not "tls internal"), the
Caddyfile is stale.

**Fix:**
```
sudo bash /opt/vibe/appliance/infra/cloudflared-up.sh
```

The script is idempotent — re-running re-renders the Caddyfile and
reloads Caddy. As of 2026-05-12 this step is fatal-on-failure (was
warn-only), so any future provision that gets to "✓ Tunnel is up" has
verified Caddy is actually serving tunnel-mode config.

### Symptom: the appliance needs updating and you don't want to use SSH

Use **System → Maintenance → Update the appliance**. It pulls the latest
appliance software from GitHub and re-runs bootstrap. Apps and their data
are untouched — that's a separate update on the Apps tab.

The admin page goes blank for about a minute while the console restarts.
That is expected: the update deliberately runs *outside* the console
container so it survives the restart, and progress is written to a status
file rather than held open on the request. Leave the page open and it
reconnects; closing the tab and coming back also works, because the panel
re-attaches to a run already in progress.

If it fails, the panel prints a plain-language reason plus the exact
rollback command (`git reset --hard <previous-sha> && bootstrap.sh`).
Common refusals, both deliberate:

- **"The appliance has local file changes."** Someone hand-edited files
  under `/opt/vibe/appliance`. Updating would overwrite them, so it stops
  instead. Review with `sudo git status` in that directory; discard with
  `sudo git reset --hard`, then update again.
- **"Could not apply the update cleanly."** The local checkout has
  diverged from GitHub and can't be fast-forwarded. The status includes
  the recovery command.

SSH equivalent, if you prefer it or the console is down:
```
cd /opt/vibe/appliance && sudo git pull && sudo bash bootstrap.sh
```

### Symptom: provision fails with "the tunnel is running but N DNS record(s) could NOT be written"

The tunnel object, ingress config, connector and Caddy are all healthy
— only the DNS write was rejected, so the hostnames don't resolve and
public requests fail before they ever reach the tunnel.

Almost always a token scope problem: the token has
`Account.Cloudflare-Tunnel:Edit` (so tunnel creation succeeded) but its
`Zone.DNS:Edit` covers a different zone than `CLOUDFLARE_ZONE_ID`.

**Diagnose:**
```
sudo grep '^CLOUDFLARE_' /opt/vibe/env/appliance.env
curl -sS -H "Authorization: Bearer <token>" \
  'https://api.cloudflare.com/client/v4/zones/<CLOUDFLARE_ZONE_ID>' | python3 -m json.tool
```

**Fix:** re-create the token at
<https://dash.cloudflare.com/profile/api-tokens> with `Zone.DNS:Edit` on
your domain, paste it via Configuration → Network → Cloudflare Tunnel →
**Rotate token**, then re-run the provision.

This case used to be warn-only: the script exited 0 and the wizard
painted "✓ Tunnel is up" over a tunnel nothing could resolve, and
**Test connection** agreed because it only inspects connector
registration. It is now fatal, so "✓ Tunnel is up" means every CNAME
landed.

### Symptom: provision refuses with "hostname(s) this appliance wants already belong to something else"

Before it changes anything, the provision checks every hostname it is
about to use. It stops if a name already has a DNS record that is not
this appliance's: a CNAME that another **live** tunnel answers, or an
`A`/other record. Nothing was pushed and no DNS record was written, so
whatever answers those names today still works.

**Common causes**

- A second appliance under the same domain using the same names. Each
  appliance after the first needs its own hostname tag.
- An earlier install of this appliance whose tunnel was never torn down.
- The name is used for something unrelated in that DNS zone.

**Diagnose** — the message lists each hostname and what it points at.
Cloudflare dashboard → the domain → **DNS**, and Zero Trust → Networks →
**Tunnels**.

**Fix (any one)**

- Give this appliance unique names: Configuration → Network →
  **Hostname tag**, or
  `sudo bash /opt/vibe/appliance/bootstrap.sh --host-tag <tag> --no-apex`.
- If the other tunnel is an old one you no longer use, delete it and
  its DNS records in the Cloudflare dashboard.
- If the record is something you no longer need, delete it there.

Then re-run (idempotent):
```
sudo bash /opt/vibe/appliance/infra/cloudflared-up.sh
```

### Symptom: "could not confirm this appliance's tunnel"

The appliance remembers its tunnel by id and could not confirm it at
Cloudflare. It refuses to fall back to a lookup by name, because that
could adopt or delete another appliance's tunnel.

**Fix:** re-run in a minute (rate limits and outages pass). If the tunnel
really was deleted from the account, forget it on this host and provision
a fresh one:
```
sudo bash /opt/vibe/appliance/infra/cloudflared-down.sh --local-only
sudo bash /opt/vibe/appliance/infra/cloudflared-up.sh
```

### Symptom: "A Cloudflare tunnel provision is running … app actions are paused"

A provision normally finishes in a minute or two. If the message is
still there after several minutes, the script is stuck.

**Diagnose**
```
pgrep -af cloudflared-up.sh
sudo tail -n 30 /opt/vibe/logs/cloudflared.log
```

**Fix**

- The script is listed and the log is not advancing: stop it, then run it
  by hand to see where it fails.
  ```
  sudo pkill -f cloudflared-up.sh
  sudo bash /opt/vibe/appliance/infra/cloudflared-up.sh
  ```
- Nothing is listed: the script finished and only the console's lock is
  left (this happens when the browser tab is closed mid-provision). It
  clears on its own after 45 minutes, or at once with
  `sudo docker restart vibe-console`.

Cloudflare API calls are time-limited (10 s to connect, 60 s per call),
so a stalled connection now ends in an error instead of hanging.

### Symptom: an app enabled after setup isn't reachable publicly

Enabling an app re-renders Caddy but does **not** refresh the tunnel.
Most apps are unaffected — they path-mount under the existing tunnel
hostname, which the tunnel already routes. But an app that needs its
**own** hostname has no CNAME and no ingress rule until you re-provision:

- `rootServedOnly` apps (their bundle can't live under a path prefix)
- apps declaring extra `subdomains[]` (e.g. Vibe Recap's client `watch` page)

The Cloudflare Tunnel card flags this with "⚠ Re-provision needed", and
`enable-app` logs the pending hostnames.

**Fix:** click **Re-provision** on the Cloudflare Tunnel card, or:
```
sudo bash /opt/vibe/appliance/infra/cloudflared-up.sh
```

### Symptom: teardown exits non-zero and the tunnel still exists at Cloudflare

Deliberate. `cloudflared-down.sh` refuses to delete the tunnel object
when it could not confirm every CNAME pointing at it was removed —
because a CNAME that outlives its tunnel keeps answering **Cloudflare
error 1016** forever, with no local state left pointing at what to clean
up. Leaving the tunnel in place keeps those records valid and makes the
teardown re-runnable.

**Fix:** resolve the Cloudflare API errors printed above the abort
(usually a token that lost `Zone.DNS:Edit`), then re-run
`cloudflared-down.sh` — it is idempotent.

**Manual alternative:** delete the CNAMEs pointing at
`<tunnel-id>.cfargotunnel.com` at <https://dash.cloudflare.com>, then
delete the tunnel under Zero Trust → Networks → Tunnels.

### Symptom: admin / cockpit / portainer / backup don't load via the public domain

**By design.** The tunnel deliberately never publishes apex (`@`),
`www`, `cockpit`, `portainer`, or `backup`. Reach the admin UI via:

- LAN: `http://<host-ip>/admin` (auth: admin / see `/opt/vibe/CREDENTIALS.txt`)
- Tailscale: `https://<host>.<tailnet>.ts.net/admin` if Tailscale is connected

If neither is reachable, see the "Panic switch" section above to drop
back to LAN-only mode.

### Symptom: every public hit returns 502, cloudflared logs say `tls: internal error`

cloudflared's log lines look like:
```
ERR error="Unable to reach the origin service ... remote error: tls: internal error" originService=https://caddy:443
```

Two distinct bugs can produce this signature; both were fixed on
2026-05-12 and are documented here so a downgrade or hand-edit that
revives them is easy to diagnose:

1. **Caddy never issued internal certs.** If `lib/render-caddyfile.sh`
   emits `auto_https off` in tunnel mode, Caddy's TLS automation is
   fully suppressed and the per-vhost `tls internal` directives never
   actually produce certs. The fix is `auto_https disable_redirects`,
   which keeps cert management on while still suppressing the
   HTTP→HTTPS redirects we don't want under a tunnel. Diagnose by
   asking Caddy for its running TLS policies:
   ```
   sudo docker exec vibe-caddy wget -qO- http://127.0.0.1:2019/config/apps/tls
   ```
   An empty `policies` array means cert automation is disabled.

2. **cloudflared sends SNI=`caddy` instead of the request hostname.**
   With `service: https://caddy:443` in the ingress, cloudflared
   defaults SNI to the service URL hostname. Caddy has no cert for
   the bare name `caddy`, so it aborts the handshake. The fix is per
   ingress rule:
   ```yaml
   originRequest:
     noTLSVerify:      true
     originServerName: <the request hostname>
   ```
   `cloudflared-up.sh` sets this automatically per published app.
   Diagnose by running two in-network smoke tests against caddy:
   ```
   # SNI=caddy — what a buggy ingress sends. Should fail.
   sudo docker run --rm --network vibe_net curlimages/curl:8.10.1 \
       -k -sS -o /dev/null -w 'http=%{http_code}\n' \
       -H 'Host: tb.<your-domain>' https://caddy:443/

   # SNI=<request hostname> — what the fixed ingress sends. Should be 2xx/3xx/4xx.
   sudo docker run --rm --network vibe_net curlimages/curl:8.10.1 \
       -k -sS -o /dev/null -w 'http=%{http_code}\n' \
       --connect-to tb.<your-domain>:443:caddy:443 \
       https://tb.<your-domain>/
   ```
   If only the second works, the ingress is missing `originServerName`.
   Re-run `sudo bash /opt/vibe/appliance/infra/cloudflared-up.sh` to
   push a corrected config to Cloudflare.

### Symptom: connector container starts but never registers

**Diagnose:**
```
sudo docker logs vibe-cloudflared --tail 30 | grep -E 'dial|Registered|register'
```

Common patterns:

| Pattern | Meaning | Fix |
|---|---|---|
| `failed to dial`, `dial tcp ... :7844 ... timeout` | Outbound TCP 7844 blocked | Open egress for `region1.v2.argotunnel.com:7844` (and the regional fallbacks) at your firewall / cloud security group |
| `401 Unauthorized`, `tunnel token is invalid` | The connector token in `shared.env` doesn't match the tunnel at Cloudflare | Re-run `cloudflared-up.sh` (fetches a fresh connector token) or rotate the API token via the wizard |
| `Registered tunnel connection connIndex=N` | Healthy | (no fix; tunnel works) |

### Symptom: token rotation appears to succeed but apps still don't route

The connector container needs to restart to pick up a new connector
token from `shared.env`. As of 2026-05-12 the script always passes
`--force-recreate` to compose up, so the connector is always
recreated. Earlier builds relied on compose's env_file change
detection, which was unreliable across Compose versions.

`--no-deps` is also required: cloudflared's `depends_on` chain is
cloudflared → caddy → console, and `--force-recreate` cascades up
the chain by default. Without `--no-deps`, a manual re-run from the
console host kills the console container mid-command and the wizard
sees an empty response.

**Diagnose:** check the container's start time matches the rotation:
```
sudo docker inspect vibe-cloudflared --format '{{.State.StartedAt}}'
```

If the start time predates the rotation, the recreate didn't happen.

**Fix:**
```
sudo docker compose -f /opt/vibe/appliance/docker-compose.yml \
                   -f /opt/vibe/appliance/infra/cloudflared.yml \
                   up -d --no-deps --force-recreate cloudflared
```

### Symptom: wizard freezes on "Checking tunnel state…" forever

The wizard's bootstrap fetches state, app list, and tunnel status in
parallel; one of those hanging deadlocks the page. As of 2026-05-12
each fetch has a 10s timeout, so the wizard falls through to a usable
state even if one endpoint is unreachable. Older builds required a
full page reload.

**Diagnose:**
```
curl -s --max-time 5 -u admin:<password> http://<host-ip>/admin/api/v1/state
curl -s --max-time 5 -u admin:<password> http://<host-ip>/admin/api/v1/admin/cloudflare/status
curl -s --max-time 5 -u admin:<password> http://<host-ip>/admin/api/v1/apps
```

Whichever doesn't return within 5s is what's hung. Restart the
console container:
```
sudo docker restart vibe-console
```

---

## Pre-flight failures (PHASE 1)

The installer's first phase is ruthlessly thorough. Each FAIL points
at a specific recovery action. The most common ones:

### `Hostname is set (not localhost) ... FAIL`

The host's hostname is `localhost` or empty. Caddy, Avahi, and Tailscale
all break in non-obvious ways with this hostname.

**Diagnose:** `hostnamectl status`
**Fix:**
```
sudo hostnamectl set-hostname your-server-name
sudo systemctl restart systemd-hostnamed
```
Then re-run the installer.

### `Port 80 is free ... FAIL` or `Port 443 is free ... FAIL`

Something else is bound to 80 / 443 — usually Apache, Nginx, Plesk,
or a leftover from a prior install.

**Diagnose:** `sudo ss -ltnp 'sport = :80'`
**Fix (apache/nginx):** `sudo systemctl disable --now apache2`
**Fix (leftover from us):**
```
sudo docker stop vibe-caddy 2>/dev/null
sudo docker rm vibe-caddy 2>/dev/null
```
Then re-run the installer.

### `Docker is the snap version ... FAIL`

Snap-installed Docker doesn't work reliably with the appliance —
it can't see `/opt` mounts cleanly and the compose plugin is flaky.

**Diagnose:** `snap list docker`
**Fix:**
```
sudo snap remove docker
sudo apt-get update
```
Re-run; the installer will install Docker CE from docker.com.

### `Outbound HTTPS to ghcr.io ... FAIL`

Egress on 443 is blocked or DNS is broken.

**Diagnose:**
```
curl -v https://ghcr.io 2>&1 | head -20
dig ghcr.io +short
```
**Fix (DigitalOcean):** open egress on 443 in your droplet's firewall
(Networking → Firewalls).
**Fix (corporate proxy):** set `HTTPS_PROXY` in `/etc/environment`,
re-login, re-run.

### `Disk ≥ 20 GiB free ... FAIL`

Less than 20 GiB free on the filesystem holding `/var/lib/docker`.

**Diagnose:** `df -h`, then `du -shx /var/* /home/* | sort -h | tail`
**Fix:** resize to a larger droplet, or clean up the largest directories
the diagnose command shows.

### `System RAM ≥ 2 GiB ... FAIL`

Below the 1.5 GiB hard floor. Even one Vibe app won't run reliably
under that.

**Diagnose:** `free -h`
**Fix:** resize the host. Minimum supported is 2 GiB; 4 GiB is
recommended once you enable more than two apps.

### `OS is Ubuntu 24.04 LTS ... FAIL`

The appliance only supports Ubuntu 24.04 LTS. 22.04 produces a
WARN that the install proceeds past; older versions are a hard FAIL.

**Diagnose:** `cat /etc/os-release`
**Fix:** reinstall on Ubuntu 24.04 LTS. The fastest path is a fresh
DigitalOcean droplet.

---

## Bootstrap failures (later phases)

### `Image pull failed`

The message now says which of these it is:

- **"the registry refused the image"** — the image is private and no
  GitHub token is saved, the saved token was revoked or expired, the
  token was not granted that image, or the image is not published yet.
  GHCR gives the same answer for all four.
- **"the image or tag does not exist"** — the app's maintainers owe a
  published build.
- **"rate-limiting"** — wait a few minutes and retry.

**Diagnose:**
```
sudo grep -iE 'denied|unauthorized|manifest|error' /opt/vibe/logs/*.log | tail -20
python3 /opt/vibe/appliance/lib/ghcr_access.py check | python3 -m json.tool
```
The second command reports whether GitHub accepts the saved token and,
for every app image, whether it is public, pullable with the token,
needs a token, or is not available to it. It never prints the token.

**Fix:** open **Configuration → System → GitHub access**. With no token
saved, paste the one your vendor sent. With a token saved, click
**Test**: "rejected" means ask the vendor for a new one; an image marked
"not available to this token" means ask the vendor to grant access (or
it is not published yet). Then retry the enable or update.

### Symptom: app card says "needs GitHub access" / "GitHub token rejected"

Same cause and fix as above: the card's image is private. Apps that are
already running are not affected by a missing or revoked token; only
the next install or update is. After a restore from backup the token
has to be pasted again (it is deliberately kept out of backups).

### `Console health-check timed out`

The console container started but didn't respond to `/health` within
90 s. Usually means the env file is wrong or the SQLite path can't
be created.

**Diagnose:**
```
sudo docker logs vibe-console --tail 50
sudo cat /opt/vibe/env/shared.env | grep -v PASS
```
**Fix:** if `CONSOLE_ADMIN_PASSWORD` is empty, you've hit a render bug
— `sudo /opt/vibe/appliance/bootstrap.sh --reset-env` regenerates.
If logs show a permission error on `/opt/vibe/data/console`, run
`sudo mkdir -p /opt/vibe/data/console && sudo chown root:root /opt/vibe/data/console`.

### `shared.env is missing or empty, but this box already has a database`

The file with the database password and the encryption keys is gone, and
setup refuses to make new ones: they would lock every app out of its own
data. Nothing was changed.

**Fix:** put the newest copy back, then run setup again:
```
sudo ls -lt /opt/vibe/env/shared.env.bak.*
sudo cp -p /opt/vibe/env/shared.env.bak.<date> /opt/vibe/env/shared.env
sudo bash /opt/vibe/appliance/bootstrap.sh
```
No copy there? Restore the `env` folder from your backup.

### Forgot the admin password that was set in the console

Set a new one on the server. It replaces the one set in the console:
```
sudo nano /opt/vibe/env/shared.env      # change CONSOLE_ADMIN_PASSWORD
cd /opt/vibe/appliance && sudo docker compose up -d --force-recreate console
```

### Bootstrap got killed (Ctrl-C, network drop, etc.)

Re-run the same install command. Bootstrap is idempotent — phases
that already completed are skipped, secrets are preserved, and
Docker isn't re-installed.

---

## Console doesn't load

### Browser shows "connection refused"

Caddy isn't running.

**Diagnose:**
```
sudo docker ps --filter name=^vibe-caddy$
sudo docker logs vibe-caddy --tail 50
```
**Fix:** `sudo docker compose -f /opt/vibe/appliance/docker-compose.yml restart caddy`

### Browser shows "your connection is not private"

Cert hasn't been issued yet, or DNS doesn't point at the server.

**Diagnose:**
```
dig <your-domain> +short
sudo docker logs vibe-caddy 2>&1 | grep -i acme | tail -20
```
**Fix:** make sure the A record points at the droplet IP and Caddy
has reached an ACME server (look for `obtaining certificate` log
lines). On Cloudflare, ensure the proxy status is **DNS only** (grey
cloud, not orange).

### `/admin` returns 401 forever

You're typing the wrong password.

**Diagnose:** `sudo cat /opt/vibe/CREDENTIALS.txt`
**Fix:** copy-paste the password — it's a 64-character hex string,
not memorable. If the file doesn't exist or is empty, run
`sudo /opt/vibe/appliance/bootstrap.sh --reset-env` to regenerate.

---

## App toggle failures

### Toggle ON → "failed" within 30 s

Image pull or DB bootstrap died early.

**Diagnose:**
```
sudo vibe logs enable-app
sudo docker compose -f /opt/vibe/appliance/docker-compose.yml \
                    -f /opt/vibe/appliance/apps/<slug>.yml logs --tail 50
```
**Fix:** the diagnose lines usually point at one of:
- *registry rate limit* — wait 60 s, click Enable again.
- *postgres not ready* — `sudo vibe doctor` to confirm Postgres is
  healthy, then retry.
- *image not found* — the upstream Vibe app's GHCR build hasn't shipped
  yet. Try a tag override in `apps/<slug>.yml` or wait for the build.

### Toggle ON → stuck at "enabling…" past 2 minutes

Health check is timing out. The container is running but its
`/health` endpoint isn't returning 200.

**Diagnose:**
```
sudo docker compose \
  -f /opt/vibe/appliance/docker-compose.yml \
  -f /opt/vibe/appliance/apps/<slug>.yml \
  logs --tail 80
```
This walks every container declared by the overlay — single-container
apps, `<slug>-server`/`<slug>-client` pairs, and `<slug>-api`/`<slug>-web`
pairs (MyBooks, Payroll, Tax-Research) all surface in one shot. The
manifest under `console/manifests/<slug>.json` lists the exact
container names and the health path being probed.

**Fix:** if `/health` 500s, the app crashed on startup; check the env
file at `/opt/vibe/env/<slug>.env` for missing values, and verify
`MIGRATIONS_AUTO=true` is present (apps that ship with auto-migrations
will fail health on first boot if it's missing). If `/health` isn't the
right path, check the manifest's `health` field.

### Toggle ON → 502 on the subdomain

Container is healthy but Caddy isn't routing to it.

**Diagnose:** `sudo docker exec vibe-caddy caddy validate --config /etc/caddy/Caddyfile`
**Fix:** if validation fails, restore the previous Caddyfile from
`/opt/vibe/data/caddy/Caddyfile.bak.*` and re-render via
`sudo /opt/vibe/appliance/bootstrap.sh`. If validation passes but the
proxy still 502s, restart Caddy: `sudo docker compose ... restart caddy`.

### Toggle OFF — app didn't actually stop

Race between the Caddy reload and the compose stop.

**Diagnose:** `sudo docker ps --filter name=<slug>-`
**Fix:** `sudo docker compose -f /opt/vibe/appliance/docker-compose.yml -f /opt/vibe/appliance/apps/<slug>.yml stop`

### Empty `/opt/vibe/data/apps/vibe-glm-ocr/cache/` after upgrade

Operators who upgraded from an early release may notice this directory
on their host. It was created by the old Vibe-GLM-OCR overlay, which
bind-mounted `/app/cache` into the container; the upstream image never
wrote to it, so the directory is empty. Vibe-GLM-OCR was removed from
the appliance on 2026-07-24 (OCR now goes to Anthropic over the API),
so nothing uses this directory any more.

**Diagnose:** `sudo ls -la /opt/vibe/data/apps/vibe-glm-ocr/cache/` — if it's empty, this is the situation.
**Fix (optional, cosmetic):** `sudo rm -rf /opt/vibe/data/apps/vibe-glm-ocr/cache`. The appliance does not auto-remove it because deleting under `/opt/vibe/data/` without explicit operator action is a precedent we don't want to set.

---

## Cert / DNS issues

### Cert expires in N days warning from doctor

Caddy auto-renews at 30 days. WARN starts at 14 days, FAIL at 3.

**Diagnose:** `sudo docker logs vibe-caddy 2>&1 | grep -i acme | tail`
**Fix:** force a renew by reloading: `sudo docker exec vibe-caddy caddy reload --config /etc/caddy/Caddyfile`

### `tb.firm.com -> X (server IP is Y)` warning

Cloudflare's orange-cloud proxy is on, so the DNS query returns a
Cloudflare IP, not your server's. This is fine for HTTP-01 fallback
mode (Cloudflare proxies the challenge through), but the appliance's
DNS-01 path expects a direct A record.

**Fix (DNS-01 mode):** change Cloudflare DNS records to "DNS only"
(grey cloud).
**Fix (HTTP-01 mode):** ignore the warning — it's expected.

### "no TLS cert at all" — site shows raw HTTP

Caddy hasn't issued a cert yet. In HTTP-01 mode this happens on the
very first request to a subdomain, and it can take 30–60 seconds.

**Diagnose:** `sudo docker logs vibe-caddy --tail 100`
**Fix:** wait, then refresh. If it persists past 5 minutes, check the
ACME log lines for the actual error (rate limit, DNS, etc.) and
follow the upstream issue.

---

## Update flow failures

### Update click → "failed" with rollback

Either the new image's `/health` didn't respond, or its migrations
exited non-zero. The appliance restored the prior version
automatically; the app is still running.

**Diagnose:** Admin → Apps card → expand history → look at the
`error` field on the latest `failed-rolled-back` entry.
**Fix (migration error):** read the actual migration log; rollback
preserved the database from before the attempt, so the only damage
is "you're still on the old version."
**Fix (health timeout):** the new image may need more than 90 s
start_period. Bump the manifest's `start_period` and republish, or
roll forward manually after the slow startup.

### Manual rollback button — DB seems wrong

The Roll back button restores the **image** but does NOT restore the
**database**. This is deliberate — the database may legitimately have
been migrated forward by a successful update.

**Fix:** if the DB needs to come back too, restore from the most
recent pre-update backup at `/opt/vibe/data/apps/<slug>/pre-update-backups/`:
```
sudo gunzip -c /opt/vibe/data/apps/<slug>/pre-update-backups/<TIMESTAMP>.sql.gz | \
  sudo docker exec -i vibe-postgres \
    psql -U postgres -d <db_name>
```

---

## Mode-specific

### LAN mode — browser shows "your connection is not private"

In LAN mode the appliance now listens on both HTTP (`:80`) and HTTPS
(`:443`). Modern browsers auto-upgrade `<ip>` to `https://<ip>`, so
landing on the HTTPS port is the common case. The cert is signed by
Caddy's internal CA, which your browser doesn't trust by default.

**Fix (one-time per browser per device):** click "Advanced" →
"Proceed to <ip> (unsafe)" or equivalent. The browser caches the
acceptance and won't ask again for that host.

**Or use HTTP explicitly** by typing `http://<ip>/admin` (with the
`http://` scheme). Both work.

This is the LAN-mode reality with self-signed certs; it can't be
avoided without setting up a real domain (use domain mode) or
publishing Caddy's internal CA to the firm's machines (out of v1
scope).

### LAN mode — `<hostname>.local` doesn't resolve from another machine

The other machine's mDNS is misconfigured, or you're on a network
that blocks multicast (some hotel / café Wi-Fi).

**Diagnose (from the other machine):**
```
ping <hostname>.local
avahi-resolve --name <hostname>.local
dns-sd -B _services._dns-sd._udp local. (macOS)
```
**Fix:** if the resolver isn't installed on the client, install
`avahi-utils` (Linux) or accept that Windows pre-Win10 can't resolve
mDNS without the Bonjour Print Services package.

### Tailscale — `<host>.<tailnet>.ts.net` doesn't load

Tailscale serve isn't configured, or the daemon isn't authenticated.

**Diagnose:**
```
sudo tailscale status
sudo tailscale serve status
```
**Fix (not authenticated):**
```
sudo tailscale up --authkey=tskey-auth-...
```
**Fix (no serve config):** the port depends on the mode. Tailscale
mode serves on 443. LAN and domain mode serve on 8443, because Caddy
publishes 443 itself there, and the address becomes
`https://<host>.<tailnet>.ts.net:8443`.
```
sudo tailscale serve --bg --https=443 http://127.0.0.1:80    # tailscale mode
sudo tailscale serve --bg --https=8443 http://127.0.0.1:80   # lan / domain mode
```

### LAN or domain mode — Caddy won't start: "failed to bind host port 0.0.0.0:443/tcp: address already in use"

Tailscale serve holds port 443 on the tailnet address. Older releases
served the tailnet address on 443 in every mode, which in LAN
and domain mode keeps Caddy from starting. Pre-flight reports it as
"Tailscale Serve is listening on port 443".

**Diagnose:**
```
sudo tailscale serve status
sudo docker inspect vibe-caddy --format '{{.State.Error}}'
```
**Fix:** re-run bootstrap. It moves the appliance's own rule to 8443
before pre-flight, and leaves Cockpit's :9090 rule alone.
```
sudo bash /opt/vibe/appliance/bootstrap.sh
```
If the :443 rule is not the appliance's (it proxies somewhere other
than `http://127.0.0.1:80`), turn it off yourself:
`sudo tailscale serve --https=443 off`.

### Combo mode — apps not reachable from the tailnet

In domain + Tailscale combo, **apps live at the public domain** —
the tailnet hostname only serves the catch-all (admin console).
That's by design. Type the public subdomain (e.g.
`https://tb.firm.com/`) from inside the tailnet — DNS resolves
publicly even if the connection stays on the tailnet.

---

## Backup / restore (Duplicati)

### Backup destination not configured

This is the appliance's deliberate default — you pick the destination
because it's a one-time decision the appliance can't safely default.
See [`INSTALL.md` step 8](INSTALL.md#8-configure-backups).

### Restore fails with "decryption error"

You don't have the right `DUPLICATI_PASSPHRASE`. The passphrase from
when the backup was created is the only one that decrypts that
backup — the appliance does NOT keep old passphrases when you
re-bootstrap with `--reset-env`.

**Fix:** find the original passphrase. If it's truly lost, the
backup is unrecoverable. This is the immutable part of "the
appliance is backup-pluggable but not backup-reckless."

### Backup runs but takes hours

Initial backup of `/source/vibe-data` is a full upload — multiple GiB
on a typical install. Subsequent backups are incremental and fast.

---

## Logs

### Old Caddy logs may hold sign-in tokens

Caddy's access and error logs used to record full URLs and the
`Location` response header: OIDC `?code=&state=`, `id_token_hint` on
logout, magic-link and password-reset `?token=`, and the SSO hand-off
redirect `/#sso_token=…&sso_refresh=…` (an access token and a 30-day
refresh token). Since the 2026-12-07 change every rendered Caddyfile
keeps only the path (`/callback?[REDACTED]`), and Cookie, Set-Cookie and
Authorization show as `REDACTED`. Lines written before the update are
still on disk.

Where they are: Caddy logs to stdout, so they live only in Docker's log
file for the `vibe-caddy` container
(`/var/lib/docker/containers/<id>/<id>-json.log`). The appliance sets no
Docker log rotation, so that file grows until the container is
recreated; reloads and updates do not clear it.

Check, after the update has applied (the first count must be above 0, the
second shows how many old lines still hold a token):
```
grep -c 'REDACTED' /opt/vibe/data/caddy/Caddyfile
sudo docker logs vibe-caddy 2>&1 | grep -cE 'sso_token=|[?&](code|token|id_token_hint)='
```

Clear (either one; Caddy keeps running with the first):
```
sudo truncate -s 0 "$(sudo docker inspect -f '{{.LogPath}}' vibe-caddy)"
sudo docker compose -f /opt/vibe/appliance/docker-compose.yml up -d --force-recreate caddy
```
The second gives Caddy a new container and deletes the old log file with
the old container (a few seconds of downtime). Tokens that were logged
may still be valid: refresh tokens last 30 days, so sign users out
(revoke sessions in the app or in Vibe Auth) if the log was copied off
the box.

---

## Support chat

The **Support chat** button on the admin page looks at this appliance's status and logs and explains what is wrong. It can also offer to turn an app on or off, check for updates or delete unused app images, but nothing happens until you press the button on its card. It needs an Anthropic API key and internet access, so when it is unavailable, use **Run doctor** or this guide.

### It says "The chat needs an Anthropic API key"

Open **Configuration → AI**, paste a key, press **Save**, then **Test connection**. Keys come from https://console.anthropic.com/settings/keys, and your firm pays for the use.

### It says "Could not reach api.anthropic.com"

Cause: no internet access, a firewall, or DNS not resolving.

```bash
curl -v https://api.anthropic.com/v1/messages
sudo bash /opt/vibe/appliance/doctor.sh
```

Any reply from the first command, even an error about the request, means the connection works. Ask again.

### It says "Nothing was sent: the appliance could not read its own settings files"

The chat removes passwords by looking them up first, and sends nothing when it cannot.

```bash
sudo ls -l /opt/vibe/env
sudo bash /opt/vibe/appliance/bootstrap.sh
```

The folder should hold `shared.env` and `appliance.env`. Re-running bootstrap is safe and restores missing files.

### It says "This chat is gone"

Chats are kept in memory only. They are lost when the console restarts and after two idle hours. Start a new one.

---

## "Everything is broken; what do I do?"

```
sudo vibe doctor                    # diagnostic snapshot
sudo vibe logs bootstrap            # last install/upgrade attempt
sudo vibe logs doctor               # last doctor run
sudo docker compose -f /opt/vibe/appliance/docker-compose.yml ps
sudo docker compose -f /opt/vibe/appliance/docker-compose.yml logs --tail 100
```

Send those four outputs to support along with the install command
you used. The combination usually pins the issue in under 10 minutes.

If you'd rather start over from a known-good state:
```
sudo docker compose -f /opt/vibe/appliance/docker-compose.yml down
sudo /opt/vibe/appliance/bootstrap.sh         # plus your original flags
```
Data under `/opt/vibe/data` and env at `/opt/vibe/env` are preserved
across this. The fresh phases will re-render Caddy, re-bring up the
core stack, and re-enable any apps that were on.
