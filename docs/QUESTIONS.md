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

**Q-A2. sentinel-core.json is behind the installer.**
The appliance's copy still lists `identity` in `ownsInfra` and lacks the
installer's `requires: ["identity"]` and `sso` block (vibe-sentinel-installer
Decision 27, Sentinel QUESTIONS Q-S11). Re-syncing changes how the console
orders and registers Sentinel with Vibe Auth, so it was left out of this
change. *Needed:* a change that re-syncs it and checks the console's
identity handling against it.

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
