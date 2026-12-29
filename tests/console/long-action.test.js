// tests/console/long-action.test.js — an enable that outlives its request.
//
// Cloudflare drops a request after 100 seconds and a first enable can take
// minutes. The page used to call that a failure while the install went on.

'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const ROOT = path.resolve(__dirname, '..', '..', 'console');
const SERVER = fs.readFileSync(path.join(ROOT, 'server.js'), 'utf8').replace(/\r\n/g, '\n');
const PAGE = fs.readFileSync(path.join(ROOT, 'ui', 'admin.html'), 'utf8').replace(/\r\n/g, '\n');
const cut = (src, from, to) => {
  const a = src.indexOf(from); assert.ok(a > 0, from);
  return src.slice(a, src.indexOf(to, a) + to.length);
};

function server() {
  let handler;
  const app = { get: (_p, _a, h) => { handler = h; } };
  const code = cut(SERVER, 'const LAST_APP_ACTION = new Map();', '\n});\n');
  // eslint-disable-next-line no-new-func
  const api = new Function('app', 'requireAdmin', 'SLUG_RE', 'MANIFESTS', 'SLUG_LOCKS',
    `${code}\nreturn { recordAppAction };`);
  const locks = new Map();
  const { recordAppAction } = api(app, null, /^[a-z0-9-]+$/, { 'vibe-x': {} }, locks);
  const ask = (slug) => {
    const out = { status: 200 };
    const res = { status(c) { out.status = c; return res; }, json(b) { out.body = b; } };
    handler({ params: { slug } }, res);
    return out;
  };
  return { locks, recordAppAction, ask };
}

test('the console says whether an app action is running, then how it ended', () => {
  const s = server();
  assert.deepEqual(s.ask('vibe-x').body, { running: false, action: null, last: null });
  s.locks.set('vibe-x', { action: 'enable', since: Date.now() - 2000 });
  assert.equal(s.ask('vibe-x').body.running, true);
  s.recordAppAction('vibe-x', { action: 'customer-visibility', exit_code: 0 });
  assert.equal(s.ask('vibe-x').body.last, null, 'not the action that holds the lock');
  s.recordAppAction('vibe-x', { action: 'enable', exit_code: 1, stdout: 'o', stderr: 'e' });
  s.locks.delete('vibe-x');
  const { running, last } = s.ask('vibe-x').body;
  assert.equal(running, false);
  assert.equal(last.exit_code, 1);
  assert.ok(last.started_ago_ms >= 2000);
  assert.equal(s.ask('nope').status, 404);
});

test('both runners record before they let go of the lock', () => {
  for (const [from, free] of [["log('info', 'toggle finished'", 'release();'], ["child.on('exit', (code) => {\n    if (extra.slug)", 'done();']]) {
    const body = cut(SERVER, from, free);
    assert.match(body, /recordAppAction\(/);
  }
});

function page(answers) {
  const shown = [];
  const fn = cut(PAGE, 'async function watchAppAction', '\n    }\n');
  // eslint-disable-next-line no-new-func
  const watch = new Function('fetch', 'setTimeout', `${fn}\nreturn watchAppAction;`)(
    async () => { const a = answers.shift(); if (a instanceof Error) throw a; return { ok: true, json: async () => a }; },
    (f) => f());
  return { shown, run: () => watch('vibe-x', (t) => shown.push(t), Date.now() - 100000) };
}

test('the page waits for the real result', async () => {
  const p = page([{ running: true }, new Error('down'), { running: false, last: { exit_code: 0, started_ago_ms: 100000 } }]);
  assert.equal((await p.run()).exit_code, 0);
  assert.match(p.shown[0], /Still working on the server \(1 min\)/);
  assert.match(p.shown[1], /No answer from the server/);
});

test('an earlier result is not taken for this one', async () => {
  await assert.rejects(page([{ running: false, last: { exit_code: 0, started_ago_ms: 900000 } }]).run(), /no record/);
  await assert.rejects(page([{ running: false, last: null }]).run(), /no record/);
});
