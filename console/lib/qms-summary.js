// qms-summary.js — what this appliance tells Vibe QMS about itself.
//
// One address, GET /api/qms-summary, on a port of its own. Never a route
// on the console's port: Caddy publishes that one, and with the tunnel on
// it reaches the internet. This port is on vibe_net only and serves
// nothing else (tests/manifests INTERNAL_PORTS keeps it that way).
//
// Who may read it: an enabled app whose manifest names `summaryReader`, an
// env var of its own that enable-app.sh fills with a generated key. The
// env file is read on each request, so nothing here needs a restart.
//
// Counts, dates, yes or no, and names from fixed lists. No address, no
// host name, no key, no name of a person or a firm.
//
// A fact that cannot be read is never sent as "no" or "none": Vibe QMS
// writes these down for a security plan. Then the whole answer is a 503.
'use strict';

const http = require('node:http');
const { createHash, timingSafeEqual } = require('node:crypto');

const PORT = 3009;
const PATH = '/api/qms-summary';
const MIN_KEY = 32;

// Which setting shows that an outside service has a key here. A key kept
// in an app's own database is not visible from here, so this list is what
// the appliance knows of and not every service in use.
const PROVIDER_KEYS = {
  anthropic: ['ANTHROPIC_API_KEY'],
  openai:    ['OPENAI_API_KEY'],
  cloudflare: ['CLOUDFLARE_API_TOKEN', 'CLOUDFLARE_TUNNEL_API_TOKEN', 'CLOUDFLARE_TUNNEL_TOKEN'],
  tailscale: ['TAILSCALE_AUTHKEY'],
  twilio:    ['TWILIO_AUTH_TOKEN'],
  textlink:  ['TEXTLINK_API_KEY'],
  resend:    ['RESEND_API_KEY'],
  postmark:  ['POSTMARK_SERVER_TOKEN'],
  emailit:   ['EMAILIT_API_KEY'],
  smtp:      ['SMTP_HOST', 'VIBE_BACKUP_SMTP_HOST'],
};

const enabledSlugs = (state) =>
  Object.entries(state.apps || {}).filter(([, a]) => a && a.enabled === true).map(([slug]) => slug).sort();

// The day since which every enabled app has had an update: the oldest of
// each one's latest. Null unless all of them have one. An app that was
// rolled back by hand since then is on the older version again.
// Not apps.<slug>.at: any change of state rewrites that.
function updatedSince(state) {
  let oldest = null;
  for (const slug of enabledSlugs(state)) {
    const last = (state.apps[slug].update_history || [])
      .filter((h) => h && (h.status === 'succeeded' || h.status === 'rolled-back')).pop();
    if (!last || last.status !== 'succeeded' || !Number.isFinite(Date.parse(last.at))) return null;
    if (oldest === null || Date.parse(last.at) < Date.parse(oldest)) oldest = last.at;
  }
  return oldest;
}

// Whether the host is on a tailnet, from `tailscale status --json`. No
// tailscale on the host, or a stopped one, is a plain no. Anything else
// that went wrong is not known.
function tailscaleOn({ code, stdout, stderr }) {
  if (code === 0) return JSON.parse(stdout).BackendState === 'Running';
  if (/bind source path does not exist|failed to connect to local tailscale/i.test(stderr || '')) return false;
  throw new Error('the state of Tailscale could not be read');
}

// From the Standby service's /api/status. In direct mode the standby
// itself says what it holds. Through a bucket only this box's own nightly
// copy is known. A copy that failed is not a copy.
function standbyFacts(s) {
  if (!s || typeof s.role !== 'string' || !('pairing' in s)) throw new Error('the Standby service gave no status');
  const on = s.role === 'primary' && !!s.pairing;
  if (!on) return { on, lastCopy: null };
  if (s.standbyVisible) return { on, lastCopy: (s.standbyReport && s.standbyReport.dataAt) || null };
  return { on, lastCopy: s.lastCapture && s.lastCapture.ok ? s.lastCapture.at : null };
}

function reachOf({ config, applianceEnv, tunnel, tailscale }) {
  // Domain mode without the tunnel, or with public DNS kept up to date:
  // the server answers at an address of its own. Vibe QMS has no word for
  // it, and says that there is a way it does not know.
  const open = config.mode === 'domain' && (!tunnel || /^(?!none$).+/i.test((applianceEnv.DDNS_PROVIDER || '').trim()));
  return [tunnel && 'cloudflare', tailscale && 'tailscale', open && 'domain'].filter(Boolean);
}

function providersOf(envs, reach) {
  const has = (names) => envs.some((e) => names.some((n) => (e[n] || '').trim() !== ''));
  return Object.entries(PROVIDER_KEYS)
    .filter(([name, keys]) => has(keys) || reach.includes(name)).map(([name]) => name);
}

/**
 * The facts. deps:
 *   readState()        state.json; an unreadable one carries _error
 *   readEnv(name)      env/<name>.env as a map
 *   tunnelRunning()    is the tunnel's container running and not paused
 *   tailscaleStatus()  { code, stdout, stderr } of `tailscale status --json`
 *   standbyStatus()    the Standby service's /api/status
 */
async function facts(deps) {
  const state = deps.readState();
  if (!state || state._error) throw new Error('state.json could not be read');
  const [tunnel, tailscale, standby] = await Promise.all([
    deps.tunnelRunning(),
    deps.tailscaleStatus().then(tailscaleOn),
    deps.standbyStatus().catch((err) => {
      throw new Error(`the Standby service did not answer (${err.message}). Diagnose: sudo docker logs vibe-standby --tail 50`);
    }).then(standbyFacts),
  ]);
  const apps = enabledSlugs(state);
  const applianceEnv = deps.readEnv('appliance');
  const reach = reachOf({ config: state.config || {}, applianceEnv, tunnel, tailscale });
  return {
    apps, reach, updated: updatedSince(state), standby,
    providers: providersOf([applianceEnv, ...apps.map(deps.readEnv)], reach),
  };
}

/** The keys that open the address now. A short one opens nothing. */
function readerKeys(manifests, deps) {
  const state = deps.readState();
  return Object.values(manifests)
    .filter((m) => m.summaryReader && ((state.apps || {})[m.slug] || {}).enabled === true)
    .map((m) => deps.readEnv(m.slug)[m.summaryReader] || '')
    .filter((k) => k.length >= MIN_KEY);
}

const digest = (s) => createHash('sha256').update(s).digest();
function allowed(header, keys) {
  const given = /^Bearer (\S+)$/.exec(header || '');
  if (!given) return false;
  const d = digest(given[1]);
  return keys.map((k) => timingSafeEqual(d, digest(k))).some(Boolean);
}

function createSummaryServer({ manifests, version, log, ...deps }) {
  return http.createServer(async (req, res) => {
    const send = (code, body) => {
      res.writeHead(code, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store' });
      res.end(JSON.stringify(body));
    };
    try {
      if (req.url !== PATH) return send(404, { error: 'Not found.' });
      if (req.method !== 'GET') return send(405, { error: 'GET only.' });
      if (!allowed(req.headers.authorization, readerKeys(manifests, deps))) return send(401, { error: 'A key is needed.' });
      const f = await facts(deps);
      return send(200, { app: 'appliance', version, contract: 1, at: new Date().toISOString(), facts: f });
    } catch (err) {
      log('warn', 'qms summary: a fact could not be read, so none was sent', { err: err.message });
      return send(503, { error: 'This appliance cannot tell right now.' });
    }
  });
}

module.exports = { PORT, PATH, createSummaryServer, facts, tailscaleOn, standbyFacts, updatedSince, reachOf, providersOf };
