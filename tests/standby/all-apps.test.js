// Vibe Standby copies every database, /opt/vibe/data and /opt/vibe/env, and
// proves an app on the standby with a practice drill. That covers an app only
// if it keeps its files there and the drill can isolate it. These tests hold
// every overlay in apps/ to that, so a new app cannot be missed quietly.
'use strict';
const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { test } = require('node:test');

const REPO = path.resolve(__dirname, '..', '..');
const read = (...p) => fs.readFileSync(path.join(REPO, ...p), 'utf8').replace(/\r\n/g, '\n');
const DATA = '/opt/vibe/data/apps/';

// Apps the standby leaves out on purpose, from the code that does it.
const SKIP_APPS = /^SKIP_APPS="([^"]*)"/m.exec(read('lib', 'standby-host.sh'))[1].trim().split(/\s+/);

/** Every mount source in an overlay, and the host folder behind each named volume. No YAML library: line-based, as in overlay-closure.test.js. */
function mounts(text) {
  const lines = text.split('\n').filter((l) => l.trim() && !/^\s*#/.test(l));
  const sources = [], volumes = {};
  let block = null, top = '', vol = '';
  for (const line of lines) {
    const indent = line.search(/\S/);
    let m;
    if (indent === 0) { top = line.replace(/:.*$/, ''); block = null; vol = ''; }
    if (top === 'volumes' && indent > 0) {
      if ((m = /^  ([\w.-]+):/.exec(line))) { vol = m[1]; volumes[vol] = ''; }
      if ((m = /device:\s*["']?([^\s"',}]+)/.exec(line))) volumes[vol] = m[1];
      continue;
    }
    if (block !== null && (indent < block || (indent === block && !/^\s*- /.test(line)))) block = null;
    if (block !== null) {
      if ((m = /^\s*- ["']?([^:"'\s]+):/.exec(line))) {
        assert.notEqual(m[1], 'type', 'long mount syntax: teach this test to read it');
        sources.push(m[1]);
      }
      continue;
    }
    if (/^\s+volumes:\s*$/.test(line)) block = indent;
    else if ((m = /^\s+volumes:\s*\[(.*)\]/.exec(line))) sources.push(...m[1].split(',').map((s) => s.trim().replace(/^["']/, '').split(':')[0]));
  }
  return { sources, volumes };
}

const overlays = fs.readdirSync(path.join(REPO, 'apps')).filter((f) => f.endsWith('.yml')).map((f) => f.slice(0, -4));

test('the mount reader sees lists, inline lists and volumes over a folder', () => {
  const { sources, volumes } = mounts('services:\n  a:\n    volumes:\n      # note\n      - /x/y:/z:ro\n      - files:/f\n    image: i\n  b:\n    volumes: ["/q:/q", "plain:/p"]\nvolumes:\n  files:\n    driver_opts:\n      device: /d/files\n  plain:\n');
  assert.deepEqual(sources, ['/x/y', 'files', '/q', 'plain']);
  assert.deepEqual(volumes, { files: '/d/files', plain: '' });
});

test('every app keeps its files where the standby copies them', () => {
  assert.ok(overlays.length > 10);
  let seen = 0;
  for (const slug of overlays.filter((s) => !SKIP_APPS.includes(s))) {
    const { sources, volumes } = mounts(read('apps', `${slug}.yml`));
    for (const src of sources) {
      const host = src.startsWith('/') ? src : volumes[src];
      assert.ok(host, `apps/${slug}.yml: the volume "${src}" lives inside Docker, where Vibe Standby does not copy it. Bind it to a folder under ${DATA}${slug}/`);
      assert.ok(host === `${DATA}${slug}` || host.startsWith(`${DATA}${slug}/`), `apps/${slug}.yml: ${host} is outside ${DATA}${slug}/, so Vibe Standby does not copy it as this app's data`);
      seen++;
    }
  }
  assert.ok(seen > 15, `only ${seen} mounts found: the reader no longer understands the overlays`);
});

test('every database an app declares is one the copy takes', () => {
  // standby/src/pg/pg.ts listDatabases leaves these names out.
  for (const slug of overlays) {
    const db = JSON.parse(read('console', 'manifests', `${slug}.json`)).database;
    if (db) assert.doesNotMatch(db.name, /^postgres$|__incoming$|__old$/, slug);
  }
});

function build(volumes, mount) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'vs-all-'));
  const d = path.join(root, 'drill'), appl = path.join(root, 'appl'), bin = path.join(root, 'bin');
  const w = (p, body, mode) => { fs.mkdirSync(path.dirname(p), { recursive: true }); fs.writeFileSync(p, typeof body === 'string' ? body : JSON.stringify(body), mode ? { mode } : undefined); };
  w(path.join(bin, 'docker'), '#!/bin/sh\nexit 0\n', 0o755);
  w(path.join(d, 'render', '_core.json'), { services: {} });
  w(path.join(d, 'render', 'vibe-x.json'), { volumes, services: { 'vibe-x': { image: 'i', container_name: 'vibe-x', networks: { vibe_net: {} }, volumes: [mount] } } });
  w(path.join(appl, 'console', 'manifests', 'vibe-x.json'), { slug: 'vibe-x', health: '/health', routing: { default_upstream: 'vibe-x:1' } });
  const r = spawnSync('python3', [path.join(REPO, 'lib', 'standby_drill.py'), 'render', d, '/opt/vibe', appl], { encoding: 'utf8', env: { ...process.env, PATH: `${bin}:${process.env.PATH}` } });
  assert.equal(r.status, 0, r.stderr);
  const json = (f) => JSON.parse(fs.readFileSync(path.join(d, f), 'utf8'));
  return { d, compose: json('compose.json'), plan: json('plan.json') };
}
const onFolder = (device, o = 'bind') => ({ files: { name: 'vibe-x-files', driver: 'local', driver_opts: { type: 'none', o, device } } });
const mount = (extra = {}) => ({ type: 'volume', source: 'files', target: '/data/files', volume: {}, ...extra });

test('drill: a named volume over an app folder gets the drill\'s copy of it, never the folder', () => {
  const { d, compose } = build(onFolder('/opt/vibe/data/apps/vibe-x/files'), mount());
  assert.deepEqual(compose.services['vibe-x'].volumes, [{ type: 'bind', source: `${d}/data/apps/vibe-x/files`, target: '/data/files', read_only: false, bind: { create_host_path: true } }]);
  assert.equal(compose.volumes, undefined, 'the volume itself is not carried into the drill');
  assert.equal(JSON.stringify(compose).includes('/opt/vibe/data'), false);
});

test('drill: read-only stays read-only, from the mount or from the volume', () => {
  const p = '/opt/vibe/data/apps/vibe-x/files';
  assert.equal(build(onFolder(p), mount({ read_only: true })).compose.services['vibe-x'].volumes[0].read_only, true);
  assert.equal(build(onFolder(p, 'bind,ro'), mount()).compose.services['vibe-x'].volumes[0].read_only, true);
});

test('drill: a volume it cannot copy makes the app "not drilled", with the reason', () => {
  for (const [volumes, why] of [
    [onFolder('/srv/elsewhere'), /outside the app data/],
    [{ files: { driver: 'local', driver_opts: { type: 'nfs', o: 'addr=10.0.0.1,rw', device: ':/x' } } }, /another disk or server/],
    [{ files: { driver: 'rclone' } }, /its own driver/],
  ]) {
    const { plan } = build(volumes, mount());
    assert.deepEqual(plan.apps, []);
    assert.match(plan.skipped[0].reason, why);
  }
});

test('drill: a plain Docker volume is still the drill\'s own, empty one', () => {
  const { compose } = build({ files: { name: 'vibe-x-files' } }, mount());
  assert.equal(compose.services['vibe-x'].volumes[0].type, 'volume');
  assert.deepEqual(compose.volumes, { files: {} });
});

test('app test: the apps an app needs are started with it, by requiredApps and by capability', () => {
  // The selection is inline in lib/standby-host.sh; run it as it is there.
  const src = read('lib', 'standby-host.sh');
  const from = src.indexOf("<<'PYEOF'\n", src.indexOf('slugs="$(python3 - "$SRC/state.json"')) + "<<'PYEOF'\n".length;
  const code = src.slice(from, src.indexOf('\nPYEOF\n', from));
  const apps = Object.fromEntries(overlays.map((s) => [s, { enabled: true }]));
  const state = path.join(fs.mkdtempSync(path.join(os.tmpdir(), 'vs-only-')), 'state.json');
  const pick = (only, enabled = apps) => {
    fs.writeFileSync(state, JSON.stringify({ apps: enabled }));
    const r = spawnSync('python3', ['-', state, REPO, SKIP_APPS.join(' '), only], { input: code, encoding: 'utf8' });
    assert.equal(r.status, 0, r.stderr);
    return r.stdout.trim().split('\n');
  };
  for (const slug of overlays.filter((s) => !SKIP_APPS.includes(s))) {
    const m = JSON.parse(read('console', 'manifests', `${slug}.json`));
    const got = pick(slug);
    assert.ok(got.includes(slug), slug);
    for (const need of m.requiredApps || []) assert.ok(got.includes(need), `${slug} needs ${need}, which an app test left out: ${got}`);
    if ((m.requires || []).includes('identity')) assert.ok(got.includes('vibe-auth'), `${slug} signs in through vibe-auth: ${got}`);
  }
  assert.deepEqual(pick('vibe-1040', { 'vibe-1040': { enabled: true } }), ['vibe-1040'], 'an app that is off is not started');
});
