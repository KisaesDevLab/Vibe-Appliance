// The sentinel-install host action, run for real against a stand-in
// installer: a transcript that holds the one-time break-glass credential is
// flagged also when the install fails after printing it, and only then.
'use strict';
const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { test } = require('node:test');

const REPO = path.resolve(__dirname, '..', '..');
const skip = spawnSync('sh', ['-c', 'command -v flock']).status === 0 ? false : 'flock not installed';

function install(script) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'si-install-'));
  const vibe = path.join(root, 'vibe'), appl = path.join(root, 'appliance'), inst = path.join(root, 'installer');
  for (const d of [path.join(appl, 'lib'), inst, path.join(root, 'bin'), path.join(vibe, 'host-actions/queue'), path.join(vibe, 'host-actions/payloads')]) fs.mkdirSync(d, { recursive: true });
  for (const f of ['log.sh', 'state.sh', 'host-runner.sh', 'ha-summary.py']) fs.copyFileSync(path.join(REPO, 'lib', f), path.join(appl, 'lib', f));
  const sh = (p, body) => fs.writeFileSync(p, `#!/usr/bin/env bash\n${body}\n`, { mode: 0o755 });
  sh(path.join(appl, 'lib/sentinel-module.sh'), '_sm_ensure_installer() { :; }');
  sh(path.join(appl, 'lib/preflight.sh'), 'preflight_sentinel_host_prereqs() { :; }');
  sh(path.join(appl, 'lib/identity.sh'), ':');
  for (const t of ['git', 'jq']) sh(path.join(root, 'bin', t), ':');
  sh(path.join(inst, 'install.sh'), script);
  fs.writeFileSync(path.join(vibe, 'state.json'), '{"schemaVersion":1,"config":{},"phases":{},"apps":{}}');
  const id = '1700000000001-deadbeef';
  fs.writeFileSync(path.join(vibe, 'host-actions/payloads', `${id}.json`), '{}');
  fs.writeFileSync(path.join(vibe, 'host-actions/queue', `${id}.json`), JSON.stringify({ id, action: 'sentinel-install', slug: 'sentinel-core' }));
  const r = spawnSync('bash', [path.join(appl, 'lib/host-runner.sh')], { encoding: 'utf8',
    env: { ...process.env, PATH: `${path.join(root, 'bin')}${path.delimiter}${process.env.PATH}`, VIBE_DIR: vibe, APPLIANCE_DIR: appl, SENTINEL_INSTALLER_DIR: inst } });
  assert.equal(r.status, 0, r.stderr);
  return { ...JSON.parse(fs.readFileSync(path.join(vibe, 'host-actions/done', `${id}.json`), 'utf8')), vibe };
}

test('an install that fails after showing the credential is flagged', { skip }, () => {
  const done = install('echo "BREAK-GLASS CREDENTIAL ISSUED"; echo later; exit 3');
  assert.equal(done.exit_code, 3);
  assert.equal(done.note, 'transcript-contains-credential');
});

test('so is one that succeeds', { skip }, () => {
  const done = install('echo "BREAK-GLASS CREDENTIAL ROTATED"');
  assert.equal(done.exit_code, 0);
  assert.equal(done.note, 'transcript-contains-credential');
});

test('an install that stops before that is not', { skip }, () => {
  const done = install('echo "preflight failed"; exit 1');
  assert.equal(done.exit_code, 1);
  assert.equal(done.note, undefined);
});

// The console refuses Set up while the host fact says "installed". A setup that
// failed after writing its compose file must not count as that.
function hostFact({ fact, compose, mark, config, health = {}, apps = {}, whole = false }) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'si-fact-'));
  const etc = path.join(root, 'etc');
  fs.mkdirSync(etc);
  if (compose) fs.writeFileSync(path.join(etc, 'compose.yml'), 'services: {}\n');
  if (mark) fs.writeFileSync(path.join(etc, '.install-complete'), '');
  if (config !== undefined) fs.writeFileSync(path.join(etc, 'config.json'), config);
  for (const [mod, body] of Object.entries(health)) {
    fs.mkdirSync(path.join(etc, 'modules', mod), { recursive: true });
    fs.writeFileSync(path.join(etc, 'modules', mod, 'healthcheck.sh'), body);
  }
  const state = path.join(root, 'state.json');
  fs.writeFileSync(state, JSON.stringify({ schemaVersion: 1, config: {}, phases: {}, apps, host_services: fact ? { sentinel: { status: fact } } : {} }));
  const r = spawnSync('bash', ['-c', '. "$R/lib/log.sh"; . "$R/lib/state.sh"; . "$R/lib/preflight.sh"; preflight_sentinel_host_prereqs'], { encoding: 'utf8',
    env: { ...process.env, R: REPO, VIBE_DIR: root, STATE_FILE: state, VIBE_STATE_FILE: state, APPLIANCE_DIR: REPO, VIBE_SENTINEL_ETC: etc, VIBE_CONTAINER_SENTINEL: path.join(root, 'no-container') } });
  assert.equal(r.status, 0, r.stderr);
  const st = JSON.parse(fs.readFileSync(state, 'utf8'));
  return whole ? st : st.host_services.sentinel.status;
}

test('a setup that failed part-way stays incomplete until the installer finishes', { skip }, () => {
  assert.equal(hostFact({ fact: 'incomplete', compose: true }), 'incomplete');
  assert.equal(hostFact({ fact: 'incomplete', compose: true, mark: true }), 'installed');
  assert.equal(hostFact({ fact: 'incomplete' }), 'absent');
  // Installed before the finished mark existed.
  assert.equal(hostFact({ compose: true }), 'installed');
  assert.equal(hostFact({ fact: 'installed', compose: true }), 'installed');
});

test('the firm domain is recorded with the fact, for the addresses on the cards', { skip }, () => {
  const detail = (o) => hostFact({ whole: true, ...o }).host_services.sentinel.detail;
  const config = '{"firm":{"domain":"firm.example","qi_email":"qi@firm.example"}}';
  assert.equal(detail({ compose: true, config }), 'firm.example');
  assert.equal(detail({ fact: 'incomplete', compose: true, config }), 'firm.example');
  assert.equal(detail({ compose: true }), undefined);
  assert.equal(detail({ compose: true, config: 'not json' }), undefined);
  assert.equal(detail({ config }), undefined);
});

test('only a failed setup is recorded as incomplete, and that allows Set up again', { skip }, () => {
  const S = require('../../console/lib/sentinel-setup.js');
  const status = (script) => {
    const done = install(script);
    return JSON.parse(fs.readFileSync(path.join(done.vibe, 'state.json'), 'utf8')).host_services?.sentinel?.status;
  };
  assert.equal(status('exit 3'), 'incomplete');
  assert.equal(status(':'), undefined);
  assert.equal(S.sentinelInstalled({}, {}, { sentinel: { status: 'incomplete' } }), false);
});

test('after Sentinel is removed its modules read as off, and no other app changes', { skip }, () => {
  const apps = { 'sentinel-core': { enabled: true, status: 'running' }, 'vibe-tb': { enabled: true, status: 'running' } };
  const gone = hostFact({ fact: 'installed', apps, whole: true });
  assert.equal(gone.apps['sentinel-core'].enabled, false);
  assert.deepEqual(gone.apps['vibe-tb'], apps['vibe-tb']);
  assert.equal(hostFact({ compose: true, apps, whole: true }).apps['sentinel-core'].enabled, true);
});

// The state that left every card without its buttons: a console setup failed,
// a terminal finished it, and nothing told this appliance.
test('a setup finished in a terminal gives its modules their on and off state', { skip }, () => {
  const S = require('../../console/lib/sentinel-setup.js');
  const config = JSON.stringify({ firm: { domain: 'firm.example' }, modules: { selected: ['core', 'keys', 'edge', 'ai', 'pulse', 'mesh', 'gone'] } });
  const apps = {
    'sentinel-core': { status: 'blocked', error: 'too small' },
    'sentinel-edge': { enabled: true, status: 'running', at: 'x' },
    'sentinel-pulse': { status: 'enabling' },
    'sentinel-scan': { enabled: true, status: 'running' },
    'vibe-tb': { enabled: false, status: 'stopped' },
  };
  const health = { core: 'exit 0', keys: 'exit 1', edge: 'exit 1', pulse: 'exit 0', mesh: 'exit 0' };
  const st = hostFact({ fact: 'incomplete', compose: true, mark: true, config, health, apps, whole: true });
  const on = (slug) => [st.apps[slug].enabled, st.apps[slug].status];
  assert.equal(S.sentinelInstalled({}, {}, st.host_services), true);
  assert.deepEqual(on('sentinel-core'), [true, 'running']);
  assert.equal(st.apps['sentinel-core'].error, '');
  assert.deepEqual(on('sentinel-mesh'), [true, 'running']);
  assert.deepEqual(on('sentinel-ai'), [true, 'running'], 'it declares no health check');
  assert.deepEqual(on('sentinel-keys'), [true, 'failed'], 'on, but never called running without its health check');
  assert.match(st.apps['sentinel-keys'].error, /module\.sh health keys/);
  assert.deepEqual(st.apps['sentinel-edge'], apps['sentinel-edge'], 'already known as running: left alone');
  assert.deepEqual(st.apps['sentinel-pulse'], apps['sentinel-pulse'], 'being switched right now: left alone');
  assert.deepEqual(on('sentinel-scan'), [false, 'stopped'], 'switched off in a terminal');
  assert.deepEqual(st.apps['vibe-tb'], apps['vibe-tb']);
  assert.equal(st.apps['sentinel-gone'], undefined);

  // Again: nothing changes. Once its health check passes, the failed one is well.
  const again = hostFact({ compose: true, mark: true, config, health, apps: st.apps, whole: true });
  assert.deepEqual(again.apps, st.apps);
  const well = hostFact({ compose: true, mark: true, config, health: { ...health, keys: 'exit 0' }, apps: st.apps, whole: true });
  assert.equal(well.apps['sentinel-keys'].status, 'running');
});

test('an unfinished setup, or a config that cannot be read, switches nothing', { skip }, () => {
  const apps = { 'sentinel-core': { enabled: true, status: 'running' } };
  const config = JSON.stringify({ modules: { selected: ['keys'] } });
  assert.deepEqual(hostFact({ fact: 'incomplete', compose: true, config, apps, whole: true }).apps, apps);
  assert.deepEqual(hostFact({ compose: true, mark: true, config: 'not json', apps, whole: true }).apps, apps);
});
