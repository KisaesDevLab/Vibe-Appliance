// What the appliance tells Vibe QMS: console/lib/qms-summary.js, over real HTTP.
'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const { PATH, createSummaryServer, facts, tailscaleOn, standbyFacts, updatedSince, reachOf } = require('../../console/lib/qms-summary');

const KEY = 'k'.repeat(64);
const ok = (at) => ({ at, status: 'succeeded' });
const STATE = {
  config: { mode: 'domain', domain: 'firm.example' },
  apps: {
    'vibe-tb': { enabled: true, at: '2026-12-20T00:00:00Z', update_history: [ok('2026-11-01T00:00:00Z'), ok('2026-12-01T00:00:00Z')] },
    'reader': { enabled: true, update_history: [ok('2026-12-05T00:00:00Z')] },
    'vibe-notes': { enabled: false },
  },
};
const primary = (more) => ({ role: 'primary', pairing: { mode: 'direct' }, standbyVisible: true, standbyReport: null, lastCapture: null, ...more });
function deps(over = {}) {
  const env = { appliance: { ANTHROPIC_API_KEY: 'sk-secret', SMTP_HOST: ' ' }, reader: { READ_KEY: KEY }, 'vibe-tb': { TWILIO_AUTH_TOKEN: 't' },
    'vibe-notes': { TEXTLINK_API_KEY: 'off' } };
  return {
    readState: () => STATE, readEnv: (n) => env[n] || {}, tunnelRunning: async () => true,
    tailscaleStatus: async () => ({ code: 125, stdout: '', stderr: 'invalid mount config for type "bind": bind source path does not exist: /var/run/x' }),
    standbyStatus: async () => ({ role: 'primary', pairing: null }), ...over,
  };
}

test('the facts: only apps that are on, and names of services but never a value', async () => {
  const f = await facts(deps());
  assert.deepEqual(f, {
    apps: ['reader', 'vibe-tb'], reach: ['cloudflare'], updated: '2026-12-01T00:00:00Z',
    standby: { on: false, lastCopy: null }, providers: ['anthropic', 'cloudflare', 'twilio'],
  });
  assert.doesNotMatch(JSON.stringify(f), /sk-secret|firm\.example/);
});

test('what cannot be read stops the answer: it is never sent as "no"', async () => {
  const broken = async () => { throw new Error('down'); };
  for (const over of [
    { readState: () => ({ _error: 'EACCES' }) }, { tunnelRunning: broken }, { standbyStatus: broken },
    { standbyStatus: async () => ({ error: 'x' }) },
    { tailscaleStatus: async () => ({ code: 125, stdout: '', stderr: 'toomanyrequests: rate limit' }) },
    { tailscaleStatus: async () => ({ code: 0, stdout: 'not json', stderr: '' }) },
  ]) await assert.rejects(facts(deps(over)));
});

test('Tailscale: running, stopped, and not there', () => {
  assert.equal(tailscaleOn({ code: 0, stdout: '{"BackendState":"Running"}' }), true);
  assert.equal(tailscaleOn({ code: 0, stdout: '{"BackendState":"NeedsLogin"}' }), false);
  assert.equal(tailscaleOn({ code: 1, stderr: 'failed to connect to local tailscaled; it doesn\'t appear to be running' }), false);
});

test('updated: the oldest of each app\'s latest update, and nothing unless every app has one', () => {
  const s = (apps) => updatedSince({ apps });
  const on = (...update_history) => ({ enabled: true, update_history });
  assert.equal(s({ a: on(ok('2026-12-02T00:00:00Z')), b: on(ok('2026-10-02T00:00:00Z')) }), '2026-10-02T00:00:00Z');
  assert.equal(s({ a: on(ok('2026-12-02T00:00:00Z')), b: { enabled: true, at: '2026-12-02T00:00:00Z' } }), null);
  assert.equal(s({ a: on(ok('2026-12-02T00:00:00Z'), { at: '2026-12-03T00:00:00Z', status: 'rolled-back' }) }), null);
  // A failed try puts the version before it back, which is the one from the last good update.
  assert.equal(s({ a: on(ok('2026-12-02T00:00:00Z'), { at: '2026-12-03T00:00:00Z', status: 'failed-rolled-back' }) }), '2026-12-02T00:00:00Z');
  assert.equal(s({}), null);
});

test('standby: only a copy that worked counts', () => {
  assert.deepEqual(standbyFacts(primary({ standbyReport: { dataAt: 'T1' }, lastCapture: { ok: true, at: 'T2' } })), { on: true, lastCopy: 'T1' });
  assert.deepEqual(standbyFacts(primary({ lastCapture: { ok: true, at: 'T2' } })), { on: true, lastCopy: null }, 'taken here, but the standby has not said it holds it');
  const bucket = { standbyVisible: false, pairing: { mode: 'bucket' } };
  assert.equal(standbyFacts(primary({ ...bucket, lastCapture: { ok: true, at: 'T2' } })).lastCopy, 'T2');
  assert.equal(standbyFacts(primary({ ...bucket, lastCapture: { ok: false, at: 'T3' } })).lastCopy, null);
});

test('reach: a public address without the tunnel is never left out', () => {
  const r = (over) => reachOf({ config: { mode: 'domain' }, applianceEnv: {}, tunnel: false, tailscale: false, ...over });
  assert.deepEqual(r(), ['domain']);
  assert.deepEqual(r({ tunnel: true, applianceEnv: { DDNS_PROVIDER: 'none' } }), ['cloudflare']);
  assert.deepEqual(r({ tunnel: true, applianceEnv: { DDNS_PROVIDER: 'namecheap' } }), ['cloudflare', 'domain']);
  assert.deepEqual(r({ config: { mode: 'lan' }, tailscale: true }), ['tailscale']);
  assert.deepEqual(r({ config: { mode: 'lan' } }), []);
});

async function serve(over, manifests, fn) {
  const logs = [];
  const s = createSummaryServer({ manifests, version: '1.2.3', log: (...a) => logs.push(JSON.stringify(a)), ...deps(over) });
  await new Promise((r) => s.listen(0, '127.0.0.1', r));
  try {
    const get = (p, key, init) => fetch(`http://127.0.0.1:${s.address().port}${p}`, { ...init, headers: key ? { authorization: `Bearer ${key}` } : {} });
    await fn(get, logs);
  } finally { s.closeAllConnections(); s.close(); }
}
const READER = { reader: { slug: 'reader', summaryReader: 'READ_KEY' }, 'vibe-tb': { slug: 'vibe-tb' } };

test('the address: the reader\'s key and no other, one path, one method', () => serve({}, READER, async (get) => {
  const r = await get(PATH, KEY);
  assert.equal(r.status, 200);
  const b = await r.json();
  assert.deepEqual([b.app, b.version, b.contract, Object.keys(b).length], ['appliance', '1.2.3', 1, 5]);
  assert.equal((await get(PATH)).status, 401);
  assert.equal((await get(PATH, 'x'.repeat(64))).status, 401);
  assert.equal((await get('/admin', KEY)).status, 404);
  assert.equal((await get('/', KEY)).status, 404);
  assert.equal((await get(PATH, KEY, { method: 'POST' })).status, 405);
}));

test('a reader that is off, or has a short key or none, opens nothing', async () => {
  const off = { ...STATE, apps: { ...STATE.apps, reader: { enabled: false } } };
  await serve({ readState: () => off }, READER, async (get) => assert.equal((await get(PATH, KEY)).status, 401));
  await serve({ readEnv: () => ({ READ_KEY: 'short' }) }, READER, async (get) => assert.equal((await get(PATH, 'short')).status, 401));
  await serve({ readEnv: () => ({}) }, READER, async (get) => assert.equal((await get(PATH, KEY)).status, 401));
  await serve({}, {}, async (get) => assert.equal((await get(PATH, KEY)).status, 401));
});

test('a fact that cannot be read is a 503 that says nothing, and no key reaches the log', () =>
  serve({ standbyStatus: async () => { throw new Error('ECONNREFUSED'); } }, READER, async (get, logs) => {
    const r = await get(PATH, KEY);
    assert.equal(r.status, 503);
    assert.doesNotMatch(await r.text(), /ECONNREFUSED|facts/);
    assert.equal(logs.length, 1);
    assert.match(logs[0], /Standby service did not answer.*docker logs vibe-standby/, 'the log says which part to look at');
    assert.doesNotMatch(logs[0], new RegExp(KEY));
  }));
