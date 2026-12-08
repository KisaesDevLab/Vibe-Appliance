// tests/bootstrap/tailscale-serve-port.test.js
//
// Tailscale serve fronts local Caddy on 443 only in tailscale mode; in LAN
// and domain mode Caddy publishes 0.0.0.0:443 itself, so serve must use
// 8443 or Docker cannot start Caddy ("address already in use"). Covers:
//   - lib/tailscale-serve.sh against a stand-in `tailscale` CLI
//   - console/lib/tailscale-serve.js with a fake tsHost
//   - bootstrap moving the rule before pre-flight looks at :443

'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const REPO = path.resolve(__dirname, '..', '..');
const HOST = 'box.tail1234.ts.net';
const COCKPIT = { Handlers: { '/': { Proxy: 'https+insecure://localhost:9090' } } };
const CADDY = { Handlers: { '/': { Proxy: 'http://127.0.0.1:80' } } };

function serveJson(web) {
  const tcp = {};
  for (const k of Object.keys(web)) tcp[k.split(':').pop()] = { HTTPS: true };
  return JSON.stringify({ TCP: tcp, Web: web });
}

// Stand-in `tailscale`: `serve status --json` prints the config file;
// `serve --bg --https=P http://127.0.0.1:80` adds a Caddy rule on P;
// `serve --https=P off` removes P. Every call is recorded.
function box(web, { failAdd = false } = {}) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-tss-'));
  const bin = path.join(root, 'bin');
  fs.mkdirSync(bin);
  fs.mkdirSync(path.join(root, 'logs'));
  fs.writeFileSync(path.join(root, 'web.json'), JSON.stringify(web));
  fs.writeFileSync(path.join(bin, 'tailscale'), `#!/usr/bin/env python3
import json, sys
root = ${JSON.stringify(root)}
args = sys.argv[1:]
open(root + "/calls", "a").write(" ".join(args) + "\\n")
web = json.load(open(root + "/web.json"))
if args[:3] == ["serve", "status", "--json"]:
    tcp = {k.split(":")[-1]: {"HTTPS": True} for k in web}
    print(json.dumps({"TCP": tcp, "Web": web})); sys.exit(0)
port = next((a.split("=", 1)[1] for a in args if a.startswith("--https=")), None)
if args and args[-1] == "off":
    web.pop("${HOST}:" + port, None)
elif "--bg" in args:
    if ${failAdd ? 'True' : 'False'}: sys.exit(1)
    web["${HOST}:" + port] = {"Handlers": {"/": {"Proxy": args[-1]}}}
json.dump(web, open(root + "/web.json", "w"))
`, { mode: 0o755 });
  const run = (mode) => {
    const r = spawnSync('bash', ['-c', `
      set -uo pipefail
      source "${REPO}/lib/log.sh"
      source "${REPO}/lib/tailscale-serve.sh"
      ts_serve_converge ${mode}
    `], {
      encoding: 'utf8',
      env: {
        ...process.env, PATH: `${bin}:${process.env.PATH}`, NO_COLOR: '1',
        VIBE_LOG_DIR: path.join(root, 'logs'), VIBE_LOG_FILE: path.join(root, 'logs', 't.log'),
      },
    });
    const calls = fs.existsSync(path.join(root, 'calls'))
      ? fs.readFileSync(path.join(root, 'calls'), 'utf8').trim().split('\n') : [];
    return { ...r, calls, web: JSON.parse(fs.readFileSync(path.join(root, 'web.json'), 'utf8')) };
  };
  return { run };
}

test('shell: lan mode moves our :443 rule to :8443 and keeps cockpit :9090', () => {
  const b = box({ [`${HOST}:443`]: CADDY, [`${HOST}:9090`]: COCKPIT });
  const r = b.run('lan');
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.deepEqual(Object.keys(r.web).sort(), [`${HOST}:8443`, `${HOST}:9090`]);
  assert.equal(r.web[`${HOST}:8443`].Handlers['/'].Proxy, 'http://127.0.0.1:80');
  // Second run is a no-op: status only.
  const again = b.run('lan');
  assert.deepEqual(again.calls.slice(r.calls.length), ['serve status --json']);
});

test('shell: tailscale mode moves :8443 back to :443', () => {
  const r = box({ [`${HOST}:8443`]: CADDY }).run('tailscale');
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.deepEqual(Object.keys(r.web), [`${HOST}:443`]);
});

test('shell: no Caddy rule → nothing is created or removed', () => {
  const r = box({ [`${HOST}:9090`]: COCKPIT }).run('domain');
  assert.equal(r.status, 0);
  assert.deepEqual(r.calls, ['serve status --json']);
});

test('shell: a :443 rule that is not ours is left alone', () => {
  const other = { Handlers: { '/': { Proxy: 'http://127.0.0.1:3000' } } };
  const r = box({ [`${HOST}:443`]: other }).run('lan');
  assert.deepEqual(r.calls, ['serve status --json']);
});

test('shell: lan mode, adding :8443 fails → :443 is still released so Caddy can start', () => {
  const r = box({ [`${HOST}:443`]: CADDY, [`${HOST}:9090`]: COCKPIT }, { failAdd: true }).run('lan');
  assert.notEqual(r.status, 0);
  assert.deepEqual(Object.keys(r.web), [`${HOST}:9090`]);
  assert.match(r.stdout + r.stderr, /could not add the tailscale serve rule on port 8443/);
});

test('shell: tailscale mode, adding :443 fails → the harmless :8443 rule is kept', () => {
  const r = box({ [`${HOST}:8443`]: CADDY }, { failAdd: true }).run('tailscale');
  assert.notEqual(r.status, 0);
  assert.deepEqual(Object.keys(r.web), [`${HOST}:8443`]);
});

// ---- console/lib/tailscale-serve.js ------------------------------------

const tss = require(path.join(REPO, 'console', 'lib', 'tailscale-serve.js'));

test('js: port and URL by mode', () => {
  assert.equal(tss.servePortForMode('tailscale'), 443);
  assert.equal(tss.servePortForMode('lan'), 8443);
  assert.equal(tss.servePortForMode('domain'), 8443);
  assert.equal(tss.tailnetBaseUrl(HOST, 443), `https://${HOST}`);
  assert.equal(tss.tailnetBaseUrl(HOST, 8443), `https://${HOST}:8443`);
  assert.match(tss.serveCommand('lan'), /--https=8443 http:\/\/127\.0\.0\.1:80$/);
});

test('js: caddyServePorts ignores a lone cockpit rule and bad JSON', () => {
  assert.deepEqual(tss.caddyServePorts(serveJson({ [`${HOST}:9090`]: COCKPIT })), []);
  assert.deepEqual(tss.caddyServePorts(serveJson({ [`${HOST}:9090`]: COCKPIT, [`${HOST}:8443`]: CADDY })), [8443]);
  assert.deepEqual(tss.caddyServePorts('No serve config'), []);
  assert.deepEqual(tss.caddyServePorts('{}'), []);
});

function fakeTsHost(web, { failAdd = false } = {}) {
  const calls = [];
  const fn = async (...args) => {
    calls.push(args.join(' '));
    if (args.join(' ') === 'serve status --json') return { code: 0, stdout: serveJson(web), stderr: '' };
    const port = (args.find(a => a.startsWith('--https=')) || '').split('=')[1];
    if (args[args.length - 1] === 'off') { delete web[`${HOST}:${port}`]; return { code: 0, stdout: '', stderr: '' }; }
    if (failAdd) return { code: 1, stdout: '', stderr: 'boom' };
    web[`${HOST}:${port}`] = CADDY;
    return { code: 0, stdout: '', stderr: '' };
  };
  return { fn, calls, web };
}

test('js: convergeServe moves 443 → 8443 in lan mode, keeps cockpit', async () => {
  const t = fakeTsHost({ [`${HOST}:443`]: CADDY, [`${HOST}:9090`]: COCKPIT });
  const r = await tss.convergeServe(t.fn, 'lan');
  assert.deepEqual(r.errors, []);
  assert.deepEqual(Object.keys(t.web).sort(), [`${HOST}:8443`, `${HOST}:9090`]);
  assert.ok(!t.calls.includes('serve reset'));
});

test('js: convergeServe without create leaves an absent rule absent; with create adds it', async () => {
  const t = fakeTsHost({});
  await tss.convergeServe(t.fn, 'lan');
  assert.deepEqual(t.web, {});
  await tss.convergeServe(t.fn, 'lan', { create: true });
  assert.deepEqual(Object.keys(t.web), [`${HOST}:8443`]);
});

test('js: lan mode, add fails → :443 still released (Caddy must be able to start)', async () => {
  const t = fakeTsHost({ [`${HOST}:443`]: CADDY }, { failAdd: true });
  const r = await tss.convergeServe(t.fn, 'lan');
  assert.equal(r.errors.length, 1);
  assert.deepEqual(r.removed, [443]);
  assert.deepEqual(t.web, {});
});

test('js: tailscale mode, add fails → the :8443 rule is kept', async () => {
  const t = fakeTsHost({ [`${HOST}:8443`]: CADDY }, { failAdd: true });
  const r = await tss.convergeServe(t.fn, 'tailscale');
  assert.equal(r.errors.length, 1);
  assert.deepEqual(Object.keys(t.web), [`${HOST}:8443`]);
});

// ---- wiring --------------------------------------------------------------

test('bootstrap moves the serve rule before pre-flight', () => {
  const src = fs.readFileSync(path.join(REPO, 'bootstrap.sh'), 'utf8');
  const conv = src.indexOf('ts_serve_converge "$CONFIG_MODE"');
  const pf = src.indexOf('\n  phase_preflight\n');
  assert.ok(conv > 0 && pf > 0 && conv < pf, 'ts_serve_converge must run before phase_preflight');
  assert.match(src, /tailscale-serve\.sh/);
});

test('no code path serves Caddy on a hard-coded :443 any more', () => {
  for (const f of ['console/server.js', 'infra/tailscale-up.sh', 'doctor.sh', 'console/ui/static/settings.js']) {
    const src = fs.readFileSync(path.join(REPO, f), 'utf8');
    assert.doesNotMatch(src, /'--https=443'|--https=443 http:\/\/127\.0\.0\.1:80['"\]]/, f);
  }
});
