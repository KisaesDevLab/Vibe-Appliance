// console/lib/admin-chat-tools.js — what the admin chat may look at.
//
// Every tool is read-only and takes at most a name from a fixed list and a
// number. None accepts a path, URL, container name or command: the console
// can read all of /opt/vibe, so a general file or shell tool would expose
// every secret on the box.
//
// Tool results leave the box only through `clean` (redact.js). It throws
// when the secrets cannot be read; run() lets that through as an error
// result with no data in it.

'use strict';

const { splitLog } = require('./redact');

const MAX_RESULT = 16384;
const APP_FIELDS = ['slug', 'name', 'runtime', 'enabled', 'status', 'error', 'visible_to_customers',
  'version', 'update_available', 'update_error', 'last_changed'];

const NO_INPUT = { type: 'object', properties: {}, additionalProperties: false };

const pick = (o, keys) => Object.fromEntries(keys.filter((k) => o && o[k] != null && o[k] !== '').map((k) => [k, o[k]]));

// One row per manifest, built from the manifests and state.json so a new app
// appears with no change here.
function appRows(manifests, state) {
  return Object.values(manifests).map((m) => {
    const s = (state.apps || {})[m.slug] || {};
    return pick({
      slug: m.slug, name: m.displayName, runtime: m.runtime || 'appliance', enabled: s.enabled === true,
      status: s.status || 'not-installed', error: s.error, visible_to_customers: s.visibleToCustomers === true,
      version: s.image_tag, update_available: s.update_available === true, update_error: s.update_error,
      last_changed: s.at,
    }, APP_FIELDS);
  }).sort((a, b) => a.slug.localeCompare(b.slug));
}

// deps:
//   manifests      slug -> manifest
//   readState()    parsed state.json
//   collectStatus()
//   selfUpdate()   self-update status object or null
//   tunnel()       { enabled, published, last_run }
//   runDoctor()    { summary, checks }
//   logNames       allowed basenames
//   readLog(name)  raw tail; throws when the file is missing
//   recentChanges(limit)
function createChatTools(deps) {
  const logNames = [...deps.logNames];
  const tools = {
    get_status: {
      description: 'Host, disk and memory, every container with its state and health, network mode, and the last appliance self-update. Call this first for "something is down" questions.',
      input_schema: NO_INPUT,
      async run() {
        const s = await deps.collectStatus();
        const config = (s.state && s.state.config) || {};
        return {
          now: s.now, host: s.host, disk: s.disk, docker: s.docker, containers: s.containers,
          network_mode: config.mode || 'unknown', standby_box: !!config.standby_mode,
          self_update: pick(deps.selfUpdate() || {}, ['state', 'phase', 'message', 'error', 'started_at', 'finished_at']),
        };
      },
    },
    list_apps: {
      description: 'Every app and module in the catalog: enabled or not, status, last error and available updates. Status is from the last action; use get_status or run_doctor for what is true now.',
      input_schema: NO_INPUT,
      async run() { return { apps: appRows(deps.manifests, deps.readState()) }; },
    },
    run_doctor: {
      description: 'Runs the appliance health checks (containers, database, app health, DNS, certificates, disk, network). Takes up to a minute. Problems come first, each with a hint. This is the best single source for diagnosing a fault.',
      input_schema: NO_INPUT,
      async run() {
        const d = await deps.runDoctor();
        const bad = d.checks.filter((c) => c.status !== 'pass');
        return {
          summary: d.summary,
          problems: bad.map((c) => pick(c, ['name', 'status', 'message', 'hint'])),
          passed: d.checks.filter((c) => c.status === 'pass').map((c) => c.name),
        };
      },
    },
    read_log: {
      description: 'The last entries the appliance itself wrote to one of its logs. enable-app.log, disable-app.log and update.log cover app actions; cloudflared.log covers the tunnel; bootstrap.log covers install. A .1 file is the older half of a log. Output from commands and app containers is held back because it can contain client data; the result says how many lines were. If you need them, tell the admin to press "Review held-back lines" below your answer.',
      input_schema: {
        type: 'object',
        properties: {
          name: { type: 'string', enum: logNames.flatMap((n) => [n, `${n}.1`]) },
          lines: { type: 'integer', description: 'How many entries, 20 to 500. Default 150.' },
        },
        required: ['name'],
        additionalProperties: false,
      },
      async run(input, ctx) {
        const name = String(input.name || '');
        if (!logNames.includes(name.replace(/\.1$/, ''))) throw new UserError(`Not a readable log. Use one of: ${logNames.join(', ')}`);
        const lines = Math.min(500, Math.max(20, Number.isInteger(input.lines) ? input.lines : 150));
        let raw;
        try { raw = deps.readLog(name); } catch (err) {
          if (err.code === 'ENOENT') throw new UserError(`${name} does not exist: that action has not run since the log was started.`);
          throw err;
        }
        const part = splitLog(raw, { lines, maxChars: MAX_RESULT - 512, secretValues: ctx.secretValues });
        if (part.withheldCount) {
          ctx.onWithheld({ log: name, count: part.withheldCount, text: part.withheldText, digest: part.digest });
        }
        return `${part.linesKept} entries from ${name}. ${part.withheldCount} lines of command or app output were held back.\n${part.text}`;
      },
    },
    get_network_status: {
      description: 'Network mode and domain, the Cloudflare tunnel, Tailscale, and host services (firewall, name broadcasting, system updates).',
      input_schema: NO_INPUT,
      async run() {
        const s = await deps.collectStatus();
        const state = s.state || {};
        const tunnel = (s.containers || []).find((c) => c.name === 'vibe-cloudflared');
        const services = {};
        for (const [name, v] of Object.entries(state.host_services || {})) {
          services[name] = pick(v || {}, ['status', 'detail', 'message', 'at']);
        }
        return {
          config: pick(state.config || {}, ['mode', 'domain', 'routing_mode', 'host_ip', 'tunnel_subdomain', 'tailscale', 'tailscale_hostname', 'standby_mode']),
          cloudflare_tunnel: { ...deps.tunnel(), container: tunnel ? tunnel.status : 'not present' },
          tailscale: s.tailscale_live, host_services: services,
        };
      },
    },
    get_recent_changes: {
      description: 'The newest entries in the settings audit log: which settings were changed, when, and whether the change worked. Old and new values are not included; ask the admin if one matters.',
      input_schema: {
        type: 'object',
        properties: { limit: { type: 'integer', description: '1 to 50. Default 20.' } },
        additionalProperties: false,
      },
      async run(input) {
        const limit = Math.min(50, Math.max(1, Number.isInteger(input.limit) ? input.limit : 20));
        return { changes: deps.recentChanges(limit).map((r) => pick(r, ['ts', 'category', 'setting', 'result'])) };
      },
    },
  };

  const definitions = Object.entries(tools).map(([name, t]) => ({
    name, description: t.description, input_schema: t.input_schema,
  }));

  // Never throws. ctx: { clean(text), secretValues, onWithheld(info), log }
  async function run(name, input, ctx) {
    const tool = Object.hasOwn(tools, name) ? tools[name] : null;
    if (!tool) return { content: `There is no tool called ${String(name).slice(0, 60)}.`, isError: true };
    try {
      const args = input && typeof input === 'object' && !Array.isArray(input) ? input : {};
      const out = await tool.run(args, ctx);
      const text = ctx.clean(typeof out === 'string' ? out : JSON.stringify(out));
      return { content: text.length > MAX_RESULT ? `${text.slice(0, MAX_RESULT)}\n[cut: result too long]` : text, isError: false };
    } catch (err) {
      if (err instanceof UserError) return { content: err.message, isError: true };
      // The message may quote a path or a value; it goes to the log, not out.
      ctx.log('warn', 'admin-chat tool failed', { tool: name, err: err.code || err.message });
      return { content: 'This check failed inside the appliance and returned nothing. Say so, and use another source.', isError: true };
    }
  }

  return { definitions, run };
}

class UserError extends Error {}

module.exports = { createChatTools, appRows, MAX_RESULT };
