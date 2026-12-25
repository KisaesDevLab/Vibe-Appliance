# Vibe Appliance v0.6.0 — release notes

**Status:** tagged 2026-12-07 on local and CI evidence (appliance tests
579/580 in `node:24-bookworm`; the one failure, in
`tests/manifests/validate-manifests.test.js`, also fails on v0.5.0). Not
yet run on a real host: see "Not yet verified" below.

Updating from v0.5.0: use **Update the appliance** in the web console, or
`sudo vibe self-update` over SSH.

## What's new

### More in the text menu (`vibe menu`)

- **Core services.** Caddy, Postgres, Redis, the console, Vibe Standby,
  and the tunnel once it is set up. Each one shows whether it is
  running. A stopped one shows Docker's reason and can be started again.
  The main screen warns when one is down. If the web server (Caddy) is
  down, no app address works.
- **Apps.** Restart an app, check its health now, watch its log live
  (Ctrl-C returns to the menu), and update every app that has an update.
- **Network → Diagnose** (`sudo vibe netcheck`). Compares download speed
  from the server and from inside Docker, then checks DNS, the registries,
  MTU, a Tailscale exit node and the firewall. Names the likely cause and
  the fix. It changes nothing.
- **Disk.** Shows disk space and removes images no app uses.
- **Appliance.** Update, how the last update went and how to undo it,
  Vibe Standby and Cloudflare Tunnel status, and the session-cookie
  switch.

The same actions are available as commands: `vibe services`,
`sudo vibe restart <service|app>`, `vibe health <app>`,
`sudo vibe netcheck` and `vibe disk`.

On a standby, Redis and the tunnel connector are stopped on purpose.
They are labelled that way, raise no warning, and cannot be restarted
from the menu.

### Fixes

- **"Undo the last update" works after a clean-up.** Removing unused
  images (the console button and the menu) deleted the saved previous
  version of each app. Those images are now kept.
- **An image download that stops making progress no longer hangs the
  install, an app enable or an update.** After 5 minutes with no
  progress it is stopped and retried once. If it still stalls, the
  error names the likely causes.
- **Tailscale and port 443.** Outside `tailscale` mode, the Tailscale
  address of the appliance is served on port 8443 instead of 443. Port
  443 stays free for Caddy. Before this, a box with Tailscale serve set
  up could not start Caddy; its pre-flight check now explains the clash
  and gives the fix.

## Not yet verified on a real host

- The new menu screens in a real 80x24 terminal, and Ctrl-C in the live
  log when the menu opens at SSH login.
- Image clean-up against real Docker: update an app, clean up, then
  undo the update.
- The thresholds `vibe netcheck` uses to name a cause (1 MB/s; Docker 4x
  slower than the server).
- A download that stalls on a real registry.
- The Tailscale port move on a box whose serve rule was on 443.
