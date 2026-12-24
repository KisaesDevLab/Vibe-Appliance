# Vibe Appliance — Admin Chat Addendum

> **Implementation status:** 10A and 10B are built. Neither has been tried with a real Anthropic key or on a fresh host; the steps are in `docs/ADMIN_CHAT_TEST.md`.

Companion to `docs/PLAN.md`. Adds a support chat to the admin page. Claude can look at the appliance's status and logs by itself, and can propose a small set of changes. Every change needs a click from the admin and runs through the endpoint its button already uses.

## 1. Decisions

Settled by Kurt on 2026-12-16:

| Question | Decision |
|---|---|
| Where data goes | Anthropic, using the firm's own API key |
| First release | Read tools, plus enable, disable and update check as proposals |
| Default model | Claude Opus 5.5 (`claude-opus-5-5`), changeable in Settings |
| Chat history | Memory only. Lost on console restart, never in a backup |

The chat is never the only way to recover. It needs the console, an API key and internet access, so `doctor.sh` and `docs/TROUBLESHOOTING.md` stay the primary path.

## 2. What exists already

"Ask Claude" on the Logs page (`POST /api/v1/admin/analyze-log`) sends one log tail and returns one answer. The chat reuses its API key setting, `ok:false` error envelope, `ai-support` audit category and `renderMarkdownSafe`. Ask Claude itself stays as it is.

Do not reuse `_testFetch` for the chat. It replaces every non-ASCII character in a response with `?`, and the chat has to send Claude's replies back unchanged.

## 3. How a question is answered

1. The browser posts the question. The server starts a job and returns its id, and the browser polls for progress, as it does for host actions. Closing the tab does not stop the job.
2. The server runs the tool loop: call Claude, run any read tools, send the results back, repeat.
3. If Claude proposes a change, the server validates it, stores it under a random id and tells Claude it is waiting for the admin. The loop never runs a change itself.
4. The browser shows a card. The server builds its text from the stored action and app, never from Claude's wording.
5. On the click, the browser claims the card, calls the existing endpoint, then asks the server to settle it. The server reads the outcome from `state.json` itself and sends it to Claude, which carries on or explains the failure. If another question is being answered, the outcome goes with the next one.

A proposal works once and expires after 10 minutes. The browser claims it on the server just before calling the endpoint, and the server refuses a claim that is expired, used or unknown. This stops stale cards. It is not a security boundary, because the admin can always use the normal buttons. If the tab reloads after the click, the script still runs. The page keeps asking until the script's lock is released, then shows how it ended. If the endpoint refused because something else was running, nothing ran, so the card stays usable.

## 4. Tools

### Read tools (run automatically)

| Tool | Source |
|---|---|
| `get_status` | `collectStatus()` and the self-update status |
| `list_apps` | Chosen fields only: name, enabled, status, error, version, update flags |
| `run_doctor` | `doctor.sh --json`, one run at a time |
| `read_log` | Names in `LOG_NAMES`, filtered as in §5 |
| `get_network_status` | Tunnel, Tailscale, hostnames, infra and host services |
| `get_backup_status` | Vibe Backup's own status page and Duplicati's job list. Vibe Backup is found by the shape of its status, not its name |
| `get_standby_status` | The Standby service's status page |
| `get_recent_changes` | Settings audit rows: names and results, never values |

No tool accepts a path, URL, container name or command. The console can read all of `/opt/vibe`, so a general file or shell tool would expose every secret on the box.

### Proposal tools (need a click)

| Tool | Endpoint |
|---|---|
| `propose_enable` | `POST /api/v1/enable/:slug` |
| `propose_disable` | `POST /api/v1/disable/:slug` |
| `propose_update_check` | `POST /api/v1/update/check` |
| `propose_prune_images` | `POST /api/v1/admin/prune-images` |

Calling the existing endpoints keeps admin auth, the cross-site guard, rate limits, app locks and the standby refusal. The disable card says that staff lose access and that data is kept.

The list of apps comes from the loaded manifests (rule 3). Apps whose `runtime` is not `appliance` cannot be proposed in this release, because disabling one may need the Security Six form. The chat points to the app's own card instead. No change to `manifest.schema.json` is needed.

### Never tools

Env edits, secret rotation, password changes, volume recreation and restores are shown as copy-paste commands only (rule 4). App update, rollback, customer visibility and manifest `adminActions` are left for a later phase.

## 5. Secrets and client data

`lib/log.sh` has no scrubber, so one filter covers every tool result before it leaves the box.

- **Never available:** env files, `CREDENTIALS.txt`, first-login and break-glass data, and the result of any `output: "secret"` action.
- **Redacted by value:** every secret value found in the env files or the console's own environment, wherever it appears. Short values are skipped so ordinary words are not blanked.
- **Redacted by pattern:** API keys, bearer tokens, passwords inside URLs, and query strings.
- **Raw output withheld:** the scripts append command output to the same log files as their own entries. That includes the last 50 lines of container logs when an app fails, and migration and seed output, so it may hold client data. The rule is the same for every log: `read_log` returns only lines in the exact format `lib/log.sh` writes (`ts`, `phase`, `level`, `msg`, all strings) and says how many others it held back. Being valid JSON is not enough, because some apps log in JSON too.
- **What that still covers:** tunnel problems and the cause of a failed image pull are logged in that format. `self-update.log` is almost all raw, so the chat reads the self-update status instead, which carries the reason for a failure. Output from a failed `compose up` is held back and needs sharing.
- **Backup and sync errors:** these can quote a database row or a file name, so the text is held back like raw log lines. Claude gets the result, the times and each service's own health sentence.
- **Sharing raw output:** sometimes it holds the actual error. Claude can ask for it, and the admin sees the redacted text on a card before choosing to send it.

If the filter fails, the tool returns an error and nothing is sent.

Ask Claude on the Logs page uses the same filter and review step.

**Consent.** The API key's help text mentions only the Logs page. Widen it, and show a one-time notice the first time the chat opens, because a firm may have set the key for another feature.

**Hostile text.** Logs are untrusted and could contain text written to steer Claude. The click requirement, server-built cards and narrow tools limit the damage to bad advice. Commands in a reply are advice the admin runs by hand, so the chat says to check them first, and the prompt requires a warning above anything that destroys data.

## 6. Calling Claude

- **SDK:** add `@anthropic-ai/sdk` and write the tool loop by hand. Approvals and local tools make a hosted agent a poor fit.
- **Model setting:** add `ADMIN_CHAT_MODEL` to `_appliance.json`, default `claude-opus-5-5`, using the existing live model list. Do not change the default of `ANTHROPIC_MODEL`. `vibe-tx-converter` inherits it, so that would change another app's model and cost.
- **Any model must work:** the admin can pick any model on the list. Leave out `thinking`, sampling and effort settings, use automatic tool choice only, and validate tool input on the server.
- **Append-only history:** fix the model, system prompt and tool list when a conversation starts, and send Claude's replies back exactly as received. Opus 5.5 ties its thinking to an unchanged history.
- **Docs in the prompt:** include `docs/TROUBLESHOOTING.md` (about 33 KB) from `APPLIANCE_DIR`, with prompt caching. If the file is missing, continue without it.
- **Reply size:** set `max_tokens` to 16,000 and stream from Anthropic to the server. Opus 5.5 always thinks, and thinking counts toward that limit. Ask Claude's old limit of 1,024 cut answers off; it now uses 8,000.
- **Stop reasons:** check why a reply ended before running tools. A refusal or cut-off reply runs nothing and shows a plain message. Logs about tunnels and failed sign-ins could trip a safety filter by mistake, so consider Anthropic's automatic fallback model if 10A testing shows it. It is off at first because it is in beta and not every model on the list supports it.

## 7. Limits

Starting values, to be tuned from real use in Phase 10:

| Limit | Value |
|---|---|
| Claude calls per question | 12 |
| Time per question | 5 minutes |
| Question length | 8,000 characters |
| Jobs running at once | 1 |
| Conversations held | 5, each dropped after 2 idle hours |
| One tool result | 16 KB, keeping the end |

A conversation that grows too long asks the admin to start a new one. Each answer shows its token use.

**Audit.** Each question, proposal, approval, dismissal and outcome writes an `ai-support` row with the action, app, model and token counts. The question's text is stored, after redaction, so the record shows what was asked. Replies and tool results are not stored. These rows are in the console database and so may be in backups, unlike the chat itself.

## 8. Failures

| Case | What the admin sees |
|---|---|
| No API key | Link to Settings → AI |
| No internet, or Anthropic down | The reason, the diagnose command, and a link to doctor |
| Key rejected, or out of credit | Anthropic's message and where to fix it |
| Another action is running | The endpoint's own 409 text |
| Box is a standby | Read tools and the update check work. Enable and disable are not offered |
| Console restarted | "This chat was lost when the console restarted", and a new chat |

## 9. Code layout

- `console/lib/admin-chat.js`: loop, conversations and limits.
- `console/lib/admin-chat-tools.js`: the read tools.
- `console/lib/admin-chat-actions.js`: the proposal tools, their cards and how an outcome is read.
- `console/lib/doctor-run.js`: one shared doctor run, with a time limit.
- `console/lib/redact.js`: the filter, as pure functions.
- `console/ui/static/admin-chat.js`: the drawer. Claude's text never reaches `innerHTML`.
- `console/server.js`: route registration only, passing dependencies in as `identity.js` does.

Reverse: clear the API key and the chat stops. It keeps no state on disk beyond audit rows.

## 10. Success criteria

**10A. Read-only chat**

1. With an app deliberately broken on a fresh host, the chat names the cause and a working fix.
2. Secret values planted in logs, doctor output and app errors never appear in a captured request to Anthropic.
3. Planted container output, in plain text and in JSON, is withheld until the admin shares it.
4. A tunnel failure and a failed image pull are diagnosed without sharing raw output.
5. Each failure in §8 shows its message, and the rest of the admin page keeps working.
6. The chat works on Haiku 5.5, Sonnet 5.5 and Opus 5.5.
7. A fixture manifest appears in the chat with no code change.

**10B. Proposed actions**

1. No path from a Claude response to a changed box exists without the admin's click.
2. A log line telling Claude to disable an app produces, at most, a card.
3. Claiming an expired, reused or invented proposal id is refused, and nothing runs.
4. Enable, disable and update check each work from a card, and a busy lock shows the 409 text.
5. Killing the console mid-action and retrying converges.

10A ships the redaction filter, so 10B was to wait until 10A passed. The owner chose on 2026-12-16 to build 10B first and test both together. Both are in the first release.
