// console/lib/admin-chat-actions.js — the changes Claude may PROPOSE.
//
// Nothing here changes the box. A proposal becomes a card; the admin's click
// makes the browser call the endpoint the normal button uses, with all of
// its guards and locks. The card is built from the action and the manifest,
// never from Claude's wording, so text planted in a log cannot disguise it.
//
// Only appliance apps qualify. Turning off a Sentinel module may need a
// compensating-control form, so those stay on their own cards.

'use strict';

const { appRows } = require('./admin-chat-tools');

// disable-app.sh clears `enabled` first and stops the containers after, so
// an app left in one of these states is not off yet, and can be tried again.
const HALF_OFF = ['stopping', 'failed'];

// deps: manifests, readState(), isBusy(kind, slug), readLog(name)
function createChatActions(deps) {
  const row = (slug) => appRows(deps.manifests, deps.readState()).find((r) => r.slug === slug) || {};
  const eligible = Object.values(deps.manifests).filter((m) => (m.runtime || 'appliance') === 'appliance');
  const appInput = {
    type: 'object',
    properties: { app: { type: 'string', enum: eligible.map((m) => m.slug).sort(), description: 'The app slug, from list_apps.' } },
    required: ['app'],
    additionalProperties: false,
  };
  const common = ' This only shows the admin a card with a Run button. Nothing happens unless they press it, and you are told the result.';

  // What prune-images.sh logged as freed since `since` (ms), or null.
  function reclaimed(since) {
    let lines = [];
    try { lines = deps.readLog('prune-images.log').split('\n'); } catch { /* never ran */ }
    for (const line of lines.reverse()) {
      try {
        const o = JSON.parse(line);
        // Log times are whole seconds.
        if (o.msg === 'image prune complete' && Date.parse(o.ts) >= Math.floor(since / 1000) * 1000) return String(o.reclaimed || 'unknown');
      } catch { /* not a log entry */ }
    }
    return null;
  }

  const kinds = {
    enable: {
      tool: 'propose_enable',
      description: 'Propose turning an app on, or starting it again after a failed start.' + common,
      input_schema: appInput,
      refuse: (m, r) => (r.enabled && r.status === 'running' ? `${m.displayName} is already on and running.` : null),
      card(m) {
        const twin = m.sameProductAs && deps.manifests[m.sameProductAs];
        const both = twin && row(twin.slug).enabled
          ? ` ${twin.displayName} is the same product and is already on. Running both means two separate copies.` : '';
        return { title: `Turn on ${m.displayName}?`, button: 'Turn on',
          text: `Downloads the app if needed, starts it and checks that it is healthy. This can take a few minutes.${both}` };
      },
      result(m, r, exit) {
        if (!exit && r.enabled && r.status === 'running') return { ok: true, summary: `${m.displayName} is on and running.` };
        return { ok: false, summary: `${m.displayName} did not start. Status: ${r.status || 'unknown'}.${r.error ? ` Error: ${r.error}` : ''}` };
      },
    },
    disable: {
      tool: 'propose_disable',
      description: 'Propose turning an app off. Staff lose access until it is turned on again; its data is kept.' + common,
      input_schema: appInput,
      refuse: (m, r) => (r.enabled || HALF_OFF.includes(r.status) ? null : `${m.displayName} is already off.`),
      card: (m) => ({ title: `Turn off ${m.displayName}?`, button: 'Turn off',
        text: 'Everyone using it loses access until it is turned on again. Its data is kept.' }),
      result: (m, r, exit) => (!exit && !r.enabled && !HALF_OFF.includes(r.status)
        ? { ok: true, summary: `${m.displayName} is off. Its data is kept.` }
        : { ok: false, summary: `${m.displayName} was not turned off cleanly. Status: ${r.status || 'unknown'}.${r.error ? ` Error: ${r.error}` : ''}` }),
    },
    'update-check': {
      tool: 'propose_update_check',
      description: 'Propose checking whether app updates are available. It installs nothing.' + common,
      input_schema: { type: 'object', properties: {}, additionalProperties: false },
      card: () => ({ title: 'Check for app updates?', button: 'Check now', text: 'Looks for newer versions of your apps. It installs nothing.' }),
      result(_m, _r, exit) {
        if (exit) return { ok: false, summary: 'The update check did not finish.' };
        const names = appRows(deps.manifests, deps.readState()).filter((r) => r.update_available).map((r) => r.name);
        return { ok: true, summary: names.length ? `Updates are available for: ${names.join(', ')}.` : 'No updates were found.' };
      },
    },
    'prune-images': {
      tool: 'propose_prune_images',
      description: 'Propose deleting unused Docker images to free disk space. It does not touch data, backups, logs or settings. Check the free space with get_status first.' + common,
      input_schema: { type: 'object', properties: {}, additionalProperties: false },
      card: () => ({ title: 'Delete unused app images?', button: 'Delete unused images',
        text: (deps.readState().config || {}).standby_mode
          ? 'Removes leftover pieces of old downloads. The app images this standby keeps ready are not touched.'
          : 'Deletes downloaded images that no container uses, including any that are not part of Vibe. Your data, running apps and the copies kept for undoing an update are not touched. An app that is off may need to download again.' }),
      result(_m, _r, exit, p) {
        const freed = reclaimed(p.started_at);
        return !exit && freed !== null
          ? { ok: true, summary: `Unused images deleted. Space freed: ${freed}.` }
          : { ok: false, summary: 'The cleanup did not finish. Details are in prune-images.log.' };
      },
    },
  };
  const byTool = Object.fromEntries(Object.entries(kinds).map(([kind, k]) => [k.tool, kind]));

  // { kind, slug, title, text, button } or { error }. Run when Claude
  // proposes and again when the admin clicks, since the box may have changed.
  function check(kind, slug) {
    const k = kinds[kind];
    if (k.input_schema !== appInput) return { kind, slug: null, ...k.card() };
    const m = eligible.find((e) => e.slug === slug);
    if (!m) return { error: 'That app cannot be changed from the chat. Point the admin to its own card under Apps.' };
    if ((deps.readState().config || {}).standby_mode) {
      return { error: 'This box is a standby, so apps are not turned on or off here. That is done on the primary.' };
    }
    const error = k.refuse(m, row(slug));
    return error ? { error } : { kind, slug, ...k.card(m) };
  }

  return {
    definitions: Object.values(kinds).map((k) => ({ name: k.tool, description: k.description, input_schema: k.input_schema })),
    has: (tool) => Object.hasOwn(byTool, tool),
    propose: (tool, input) => check(byTool[tool], input && typeof input === 'object' ? input.app : null),
    recheck: (p) => check(p.kind, p.slug),
    isBusy: (p) => !!deps.isBusy(p.kind, p.slug),
    // What is true now. `exit` is the script's exit code, or null when the
    // browser lost the answer (a reload, a proxy timeout).
    result: (p, exit) => kinds[p.kind].result(deps.manifests[p.slug], p.slug ? row(p.slug) : null, exit, p),
  };
}

module.exports = { createChatActions };
