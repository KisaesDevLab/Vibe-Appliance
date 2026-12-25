// console/lib/sentinel-identity.js against a real host-actions directory:
// the result is read once and its output deleted, and a request the host
// never picked up is withdrawn so it cannot run later with nobody waiting.
'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { createSentinelIdentity } = require('../../console/lib/sentinel-identity');

function setup({ now = Date.now } = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'si-lib-'));
  const ha = path.join(dir, 'host-actions');
  const logs = path.join(dir, 'logs');
  for (const d of ['queue', 'done']) fs.mkdirSync(path.join(ha, d), { recursive: true });
  fs.mkdirSync(logs);
  const queued = [];
  const enqueueHostAction = (action, slug, args) => {
    const id = `${Date.now()}-deadbeef`;
    fs.writeFileSync(path.join(ha, 'queue', `${id}.json`), JSON.stringify({ id, action, slug, args }));
    queued.push({ id, action, slug, args });
    return id;
  };
  const tailFile = (p) => fs.readFileSync(p, 'utf8');
  const si = createSentinelIdentity({ enqueueHostAction, hostActionsDir: ha, hostActionsLogDir: logs, tailFile, now });
  const finish = (id, done, out, log) => {
    fs.rmSync(path.join(ha, 'queue', `${id}.json`), { force: true });
    if (out != null) fs.writeFileSync(path.join(ha, 'done', `${id}.out`), out);
    if (log != null) fs.writeFileSync(path.join(logs, `${id}.log`), log);
    fs.writeFileSync(path.join(ha, 'done', `${id}.json`), JSON.stringify(done));
  };
  return { ha, si, queued, finish };
}

test('queues a sentinel-identity action with the verb', () => {
  const h = setup();
  const id = h.si.start('sentinel-core', 'mode:both');
  assert.deepEqual(h.queued, [{ id, action: 'sentinel-identity', slug: 'sentinel-core', args: { verb: 'mode:both' } }]);
});

test('pending while the host works; then the result once, and the output is deleted', () => {
  const h = setup();
  const id = h.si.start('sentinel-core', 'register');
  assert.equal(h.si.result(id), null);
  h.finish(id, { exit_code: 0 }, 'password:   ONCE\n', '[ OK ] registered\n');
  const r = h.si.result(id);
  assert.equal(r.code, 0);
  assert.match(r.stdout, /ONCE/);
  assert.match(r.stderr, /registered/);
  assert.ok(!fs.existsSync(path.join(h.ha, 'done', `${id}.out`)), 'the output is gone after one read');
  assert.equal(h.si.result(id).stdout, '', 'a second read has no password');
});

test('a request the host did not pick up is withdrawn and reported; nothing runs later', () => {
  let t = Date.now();
  const h = setup({ now: () => t });
  const id = h.si.start('sentinel-core', 'register');
  t += 60 * 1000;
  assert.equal(h.si.result(id), null, 'still waiting inside 90 s');
  t += 60 * 1000;
  const r = h.si.result(id);
  assert.equal(r.code, null);
  assert.match(r.spawnError, /withdrawn and nothing changed/);
  assert.deepEqual(fs.readdirSync(path.join(h.ha, 'queue')), [], 'the runner will not find it');
});

test('one the runner already claimed is waited for, not reported as lost', () => {
  let t = Date.now();
  const h = setup({ now: () => t });
  const id = h.si.start('sentinel-core', 'register');
  fs.rmSync(path.join(h.ha, 'queue', `${id}.json`)); // the runner moved it to running/
  t += 10 * 60 * 1000;
  assert.equal(h.si.result(id), null);
});

test('a request the host refused comes back as an error with its reason', () => {
  const h = setup();
  const id = h.si.start('sentinel-core', 'rebase');
  h.finish(id, { action: 'rejected', note: 'unknown verb', exit_code: 97 });
  const r = h.si.result(id);
  assert.equal(r.spawnError, 'unknown verb');
});

test('run() waits for the result', async () => {
  const h = setup();
  const p = h.si.run('sentinel-core', 'breakglass-status', { pollMs: 10 });
  await new Promise((r) => setTimeout(r, 30));
  h.finish(h.queued[0].id, { exit_code: 0 }, '{"ok":true}\n');
  const r = await p;
  assert.equal(r.code, 0);
  assert.equal(r.stdout.trim(), '{"ok":true}');
});
