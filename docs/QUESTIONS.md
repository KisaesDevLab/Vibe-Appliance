# Open questions and recorded decisions

Decisions taken during a change, and items that need someone's answer.
Vibe Standby keeps its own list in `standby/QUESTIONS.md`.

## Sentinel setup hardening (2026-12-10)

**Q-A1. Where auditd is installed. — DECIDED 2026-12-10 (owner).**
By the Sentinel installer, not the appliance's infra phase. The installer's
preflight installs `auditd audispd-plugins` when they are missing (after a
Y/n at a terminal, automatically on the console's unattended run), so an
appliance without Sentinel does not carry auditd. The Set up panel reports
auditd from the host attestation (`state.host_services["pkg:auditd"]`) and
never blocks on it. The fix prompt's "bootstrap logs already present" item
belonged to the infra-phase option and does not apply.

**Q-A2. sentinel-core.json is behind the installer. — DECIDED 2026-12-10 (owner): re-sync, and register Sentinel from the appliance.**
The copy now matches the installer's (`requires: ["identity"]`, the `sso`
block, no `identity` in `ownsInfra`). Registering it needed more than the
manifest: Sentinel's settings live in `/etc/vibe-sentinel/.env` and its own
compose project. `lib/identity.sh` reaches a `runtime: "sentinel"` unit
through accessors (env file, base URL from `VIBE_OIDC_PUBLIC_URL`, recreate
through the installer's `modules/core/apply-identity.sh`, break-glass in its
`sentinel-api` container); the console runs those actions as the
`sentinel-identity` host action and shows the status the host records
(`host_services["sso:sentinel-core"]`). Not yet run against a built Sentinel
image: Sentinel's docs/sso.md says its break-glass command never has been.

**Q-A6. Sentinel's registration slug.**
Sentinel's docs/sso.md shows the broker registration as `vibe-sentinel`;
the appliance registers it under its manifest slug, `sentinel-core` (the
client id, the break-glass key `VIBE_BREAKGLASS_PASSWORD_SENTINEL_CORE`, and
`sudo vibe identity … sentinel-core`). Nothing on Sentinel's side reads the
slug, as far as its docs say. *Needed:* confirm with Sentinel, and update its
docs/sso.md.

**Q-A7. Back-channel logout does not reach Sentinel.**
The broker delivers back-channel logout to `sso.internalUrl`
(`http://sentinel-api:4600`) container to container, and Sentinel's API is
only on its own Docker network. Sign-in works; signing out of Vibe Auth does
not end a Sentinel session at once (Sentinel's own session lifetime applies).
Registration says so. *Needed:* an installer decision on joining
`sentinel-api` to the appliance's network when both run on one host.

**Q-A9. Address changes from the console skip Sentinel.**
`register-all`, `rebase`, `reapply-address` and `sync-idp-name` run inside
the console container, which cannot see `/etc/vibe-sentinel`, so they skip
Sentinel. After the appliance's address or the firm name changes, register
Sentinel again from the Single sign-on panel (or `sudo vibe identity
register sentinel-core`); from a host shell these commands include it.
*Needed:* run them as a host action when Sentinel is installed.

**Q-A8. Sentinel and Vibe Auth on different servers.**
Registration from the appliance needs Vibe Auth and Sentinel on the same
server (it writes Sentinel's `.env` and asks the local broker). When they are
apart, register by hand per Sentinel's docs/sso.md. *Needed:* decide whether
the Vibe Auth appliance should register a remote Sentinel.

**Q-A3. hostPorts `when` is declared, not evaluated here.**
The schema and `sentinel-keys.json` carry it, and the installer's port check
honours it. This appliance runs no host-port conflict check of its own, so
nothing here evaluates it. *Default taken:* do not build one until a second
consumer needs it.

**Q-A4. Vibe Auth's address in LAN or Tailscale mode.**
The panel pre-fills this appliance's Vibe Auth from its public URL, which is
https only in domain mode. In other modes it says so and asks for another
host's address; Sentinel's installer accepts https only. *Needed:* decide
whether Sentinel should accept a tailnet https name.

**Q-A5. Where host-action output lives.**
The fix prompt said per-action logs under `/opt/vibe/host-actions/`. They were
already at `/opt/vibe/logs/host-actions/<id>.log` (the queue lives in
`/opt/vibe/host-actions/`); that path was kept. The failure summary goes to
`/opt/vibe/logs/host-actions.log`, the runner's own JSONL log, rather than
`bootstrap.log`, since the runner runs these actions.
