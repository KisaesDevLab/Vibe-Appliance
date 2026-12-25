# Vibe Appliance v0.5.0 — release notes

**Status:** tagged 2026-12-07 on local and CI evidence (appliance 551/551,
standby 163/163, Ubuntu 24.04 systemd simulations of a fresh install and
of the v0.4.0 update). The real-host checks in
`docs/DEPLOYMENT_CHECKLIST.md` §10 are still to be run; record any gap
they find under Known limitations.

---

## Read this first if your appliance is on v0.4.0

### 1. Run this one update from SSH, not the button

The **Update the appliance** button in v0.4.0 does not work: the update
it starts is stopped a few seconds later. The page then shows "Starting
the appliance update…" and nothing changes. This is fixed in v0.5.0, but
the fix only runs once your box is on v0.5.0. For this one update, sign
in over SSH and run:

```
sudo systemd-run --collect --unit=vibe-self-update --setenv=HOME=/root \
  -p StandardOutput=append:/opt/vibe/logs/self-update.log \
  -p StandardError=append:/opt/vibe/logs/self-update.log \
  bash /opt/vibe/appliance/lib/self-update.sh
```

It keeps running if your SSH session drops. Follow it with
`tail -f /opt/vibe/logs/self-update.log`; it is done when
`/opt/vibe/logs/self-update.status.json` says `"state": "success"`.
Expect 10–15 minutes. From v0.5.0 on, the button works.

### 2. Vibe Connect and Vibe Practice Management are removed

Both apps are no longer part of the appliance. On the update, a box that
runs either one:

- stops and removes its containers;
- no longer shows it on the Apps page;
- **keeps its data**: the data folder under `/opt/vibe/data/`, the env file
  under `/opt/vibe/env/` and its database in Postgres are left in place.

Nothing in the console says the data was kept; this note is the record.
Email & SMS settings that used to live under Connect are now on the
appliance's Settings page and keep their values.

### 3. If you need to go back to v0.4.0

The status file's `rollback_cmd` puts the code back on v0.4.0. Because
that command was written by v0.4.0, it does **not** restart Vibe Connect
or the Cloudflare tunnel. After it finishes, run:

```
sudo bash /opt/vibe/appliance/lib/enable-app.sh vibe-connect        # if you ran Connect
sudo bash /opt/vibe/appliance/infra/cloudflared-up.sh               # if you use the Cloudflare tunnel
```

Connect comes back with its data. To update forward again, use the SSH
command in step 1 (the box is back on v0.4.0's button).

### 4. The firewall is turned on

Setup now turns on UFW with SSH (22), 80 and 443 allowed. On an upgraded
box this happens once. **Keep a second SSH session open while you
update**, and check you can still connect before closing it. To keep UFW
off, re-run bootstrap with `--no-firewall`; the choice is remembered.

---

## What's new

- **Single sign-on through Vibe Auth** for MyBooks (#26) and Tax Research
  (#12). The firm name appears on every product's sign-in button once the
  Vibe Auth wizard is done (#36). `vibe identity status` now tests each
  product's break-glass password and re-tests it after every database
  restore the appliance performs (#29).
- **Tax Research requires MFA for Vibe Auth sign-in**
  (`VIBE_OIDC_REQUIRE_MFA_AMR=true`): staff who sign in to Tax Research
  through Vibe Auth need MFA set up in Vibe Auth. Local sign-in is not
  affected. It is a per-app setting on the Tax Research Settings page.
- **Faster first install:** the console and standby images no longer
  compile their database driver from source. That step made a first
  install take close to an hour on a small box; the two image builds now
  take about 5 minutes together (#34).
- **Clearer failures** when an image download or build fails: the last
  lines of the error, common causes, and the command to diagnose it (#34).
- **Vibe Backup 0.6.1**, pulled as `:latest`: refuses cross-site form
  posts; a backup key restricted to one bucket no longer shows as
  "rejected" or marks the paper restore kit out of date.

## Fixes

- **Update the appliance** button now actually updates (#37).
- The console refuses admin requests that another website makes your
  browser send (#30).
- MyBooks on a LAN box keeps you signed in past 15 minutes (#33) and gets
  up to 5 minutes for its first start (#35).
- Firewall, rollback and app-retire fixes from the pre-release review
  (#31): the firewall start time is recorded on boxes where UFW was
  already on; a rollback from a later release restores the Cloudflare
  tunnel and only re-enables apps the older release had.
- Removed apps are gone from the guides, settings and docs (#32).

## Known limitations

- The first update from v0.4.0 must be run from SSH (above).
- A rollback of that first update needs the manual commands above.
- Removed apps' data is kept but not shown anywhere in the console.
- Each bootstrap re-run recreates the app containers (brief restart).
