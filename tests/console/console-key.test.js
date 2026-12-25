// The key that proves to a console-proxied app that a request came through
// the console's login: console/lib/console-key.js and its two callers.
'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { HEADER, consoleKeyHeaders } = require('../../console/lib/console-key');

const ROOT = path.join(__dirname, '../..');
const app = { slug: 'app', routing: { default_upstream: 'app:1', consoleKey: 'APP_KEY' } };

test('the key comes from the app\'s own env file, read each time', () => {
  let env = {};
  const read = (slug) => { assert.equal(slug, 'app'); return env; };
  assert.deepEqual(consoleKeyHeaders(app, read), {}, 'not made yet');
  env = { APP_KEY: 'abc', OTHER: 'x' };
  assert.deepEqual(consoleKeyHeaders(app, read), { [HEADER]: 'abc' });
});

test('an app that declares no key gets none, and its env is not read', () => {
  const never = () => assert.fail('read');
  assert.deepEqual(consoleKeyHeaders({ slug: 'x', routing: { default_upstream: 'x:1' } }, never), {});
  assert.deepEqual(consoleKeyHeaders(undefined, never), {});
});

test('a declared key is one enable-app.sh makes, marks as secret, and renders', () => {
  const dir = path.join(ROOT, 'console/manifests');
  let n = 0;
  for (const f of fs.readdirSync(dir)) {
    const m = JSON.parse(fs.readFileSync(path.join(dir, f), 'utf8'));
    const name = m.routing && m.routing.consoleKey;
    if (!name) continue;
    n++;
    assert.ok(m.userFacing === false && !(m.subdomains || []).length, `${f}: not a console-proxied app`);
    const e = m.env.required.find((x) => x.name === name);
    assert.ok(e && e.from === 'generated:hex32' && e.secret, `${f}: ${name} is not a generated secret`);
    const tmpl = fs.readFileSync(path.join(ROOT, `env-templates/per-app/${m.slug}.env.tmpl`), 'utf8');
    assert.match(tmpl, new RegExp(`^${name}=@${name}@$`, 'm'));
  }
  assert.ok(n > 0);
});

test('every call the console makes to such an app carries it, and a visitor cannot send their own', () => {
  const src = fs.readFileSync(path.join(ROOT, 'console/server.js'), 'utf8');
  // Both places that turn a manifest's upstream into a request.
  assert.equal(src.split('extraHeaders: consoleKeyFor(m)').length, 2);
  assert.equal(src.split('internalStatus(m.routing.default_upstream, consoleKeyFor(m))').length, 2);
  assert.ok(!/internalStatus\(m\.routing\.default_upstream\)/.test(src));
  assert.match(src, /delete headers\[CONSOLE_KEY_HEADER\];\s+Object\.assign\(headers, extraHeaders\)/);
});
