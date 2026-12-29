// tests/console/server-live.test.js — the real console, started with a fake
// docker: what it does when something it depends on fails.

'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const net = require('node:net');
const http = require('node:http');
const path = require('node:path');
const { spawn } = require('node:child_process');

const REPO = path.resolve(__dirname, '..', '..');
const freePort = () => new Promise((ok) => { const s = net.createServer().listen(0, '127.0.0.1', () => { const { port } = s.address(); s.close(() => ok(port)); }); });

async function box(t, { state = { config: { mode: 'lan' }, apps: {} }, env = {} } = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-live-'));
  const tree = path.join(dir, 'appliance');
  for (const d of ['bin', 'env', 'logs', 'data/console', 'data/caddy']) fs.mkdirSync(path.join(dir, d), { recursive: true });
  fs.cpSync(path.join(REPO, 'lib'), path.join(tree, 'lib'), { recursive: true });
  fs.writeFileSync(path.join(dir, 'bin', 'docker'), '#!/bin/bash\nexit 0\n', { mode: 0o755 });
  fs.writeFileSync(path.join(dir, 'state.json'), JSON.stringify(state));
  let child;
  const start = async (password = 'first-password') => {
    const port = await freePort();
    child = spawn(process.execPath, ['server.js'], {
      cwd: path.join(REPO, 'console'), stdio: 'ignore',
      env: { ...process.env, ...env, PATH: `${path.join(dir, 'bin')}${path.delimiter}${process.env.PATH}`, VIBE_DIR: dir, APPLIANCE_DIR: tree, CONSOLE_PORT: String(port), CONSOLE_ADMIN_PASSWORD: password },
    });
    const base = `http://127.0.0.1:${port}`;
    for (let i = 0; ; i += 1) {
      try { await fetch(`${base}/health`); break; } catch (e) { if (i > 100) throw e; await new Promise((r) => setTimeout(r, 100)); }
    }
    return (p, { body, pass = password, signal } = {}) => fetch(base + p, {
      method: body ? 'POST' : 'GET', signal, body: body && JSON.stringify(body),
      headers: { authorization: 'Basic ' + Buffer.from(`admin:${pass}`).toString('base64'), ...(body ? { 'content-type': 'application/json' } : {}) },
    });
  };
  const stop = () => new Promise((ok) => { child.once('exit', ok); child.kill('SIGKILL'); });
  t.after(stop);
  return { dir, tree, start, stop };
}

test('a handler that throws answers 500 and lets go of the operation lock', async (t) => {
  const b = await box(t);
  const call = await b.start();
  const bad = await call('/api/v1/admin/network/exit-domain-mode', { body: { confirm: 1 } });
  assert.equal(bad.status, 500);
  assert.match((await bad.json()).error, /unexpected error/);
  const next = await call('/api/v1/admin/network/exit-domain-mode', { body: { confirm: 'no' } });
  assert.equal(next.status, 400, 'not 409: nothing is running');
});

test('admin password: a change holds across a restart, and a new one on the server wins', async (t) => {
  const b = await box(t);
  let call = await b.start('first-password');
  const status = async (pass) => (await call('/api/v1/first-login', { pass })).status;
  const r = await call('/api/v1/admin/change-admin-password', { body: { currentPassword: 'first-password', newPassword: 'chosen-password' } });
  assert.equal(r.status, 200);
  await b.stop(); call = await b.start('first-password');
  assert.equal(await status('chosen-password'), 200);
  assert.equal(await status('first-password'), 401);
  await b.stop(); call = await b.start('reset-on-server');
  assert.equal(await status('reset-on-server'), 200, 'a forgotten password can be reset');
  assert.equal(await status('chosen-password'), 401);
  await b.stop(); call = await b.start('reset-on-server');
  assert.equal(await status('reset-on-server'), 200);
});

test('a network mode switch that fails puts the bind address back', async (t) => {
  const b = await box(t, { state: { config: { mode: 'tailscale' }, apps: {} } });
  fs.writeFileSync(path.join(b.tree, 'lib', 'render-caddyfile.sh'), 'render_caddyfile() { echo "caddy validate failed" >&2; return 1; }\nreload_caddyfile() { :; }\n');
  const envFile = path.join(b.tree, '.env');
  fs.writeFileSync(envFile, 'HOST_BIND_HTTP=127.0.0.1\nHOST_BIND_HTTPS=127.0.0.1\n');
  const call = await b.start();
  // The route sources /opt/vibe/appliance; where that is missing it fails too.
  const r = await call('/api/v1/admin/network-mode/switch', { body: { mode: 'lan' } });
  assert.equal(r.status, 500);
  assert.equal(fs.readFileSync(envFile, 'utf8'), 'HOST_BIND_HTTP=127.0.0.1\nHOST_BIND_HTTPS=127.0.0.1\n');
  assert.equal(JSON.parse(fs.readFileSync(path.join(b.dir, 'state.json'), 'utf8')).config.mode, 'tailscale');
});

test('a proxied panel that dies halfway ends the response, and is told when the visitor leaves', async (t) => {
  let left; const gone = new Promise((ok) => { left = ok; });
  const panel = http.createServer((q, r) => {
    r.writeHead(200, { 'content-length': '100000' }); r.write('part');
    if (q.url.includes('slow')) r.on('close', left); else setTimeout(() => q.socket.destroy(), 100);
  }).listen(0, '127.0.0.1');
  await new Promise((ok) => panel.once('listening', ok));
  t.after(() => { panel.closeAllConnections(); panel.close(); });
  const b = await box(t, { env: { VIBE_STANDBY_UPSTREAM: `127.0.0.1:${panel.address().port}` } });
  const call = await b.start();
  await assert.rejects(async () => (await call('/admin/standby/x', { signal: AbortSignal.timeout(8000) })).text(), (e) => e.name !== 'TimeoutError');
  const ac = new AbortController();
  const res = await call('/admin/standby/slow', { signal: ac.signal });
  assert.equal(res.status, 200);
  ac.abort();
  await Promise.race([gone, new Promise((_, no) => { setTimeout(() => no(new Error('the panel still works for a visitor who left')), 5000).unref(); })]);
});

// The commands the console runs on the server, through both shells for real.
test('a command for the server arrives unchanged', () => {
  const src = fs.readFileSync(path.join(REPO, 'console', 'server.js'), 'utf8').replace(/\r\n/g, '\n');
  const a = src.indexOf('function runOnHost(');
  let argv;
  // eslint-disable-next-line no-new-func
  const runOnHost = new Function('dockerCapture', `${src.slice(a, src.indexOf('\n}\n', a) + 3)}\nreturn runOnHost;`)((args) => { argv = args; });
  runOnHost(`printf 'a b\\n' | awk '{print $2; exit}'; echo "it's $(echo fine)"`);
  const inner = argv.at(-1).replace(/^.*?nsenter .*? sh -c /, 'sh -c ');
  assert.notEqual(inner, argv.at(-1));
  const { stdout } = require('node:child_process').spawnSync('sh', ['-c', inner], { encoding: 'utf8' });
  assert.equal(stdout, "b\nit's fine\n");
});
