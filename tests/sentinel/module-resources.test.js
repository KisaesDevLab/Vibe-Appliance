// The free-memory check is for a module that is about to be installed. One that
// already runs has taken its share, and the enable after a console setup is for
// exactly such a module.
'use strict';
const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { test } = require('node:test');

const LIB = path.resolve(__dirname, '..', '..', 'lib', 'sentinel-module.sh').replace(/\\/g, '/');

function running(mod, { selected, complete }) {
  const etc = fs.mkdtempSync(path.join(os.tmpdir(), 'sm-res-')).replace(/\\/g, '/');
  if (selected) fs.writeFileSync(`${etc}/config.json`, JSON.stringify({ modules: { selected } }));
  if (complete) fs.writeFileSync(`${etc}/.install-complete`, '');
  const src = fs.readFileSync(LIB, 'utf8').replace(/\r\n/g, '\n');
  const fn = src.match(/^_sm_module_running\(\) \{[\s\S]*?^\}$/m)[0];
  return spawnSync('bash', ['-c', `${fn}\n_sm_module_running "$1"`, '_', mod], { encoding: 'utf8', env: { ...process.env, VIBE_SENTINEL_ETC: etc } }).status === 0;
}

test('a module of a finished install counts as running; anything else is checked', () => {
  assert.equal(running('core', { selected: ['core', 'edge'], complete: true }), true);
  assert.equal(running('mesh', { selected: ['core', 'edge'], complete: true }), false);
  assert.equal(running('core', { selected: ['core'], complete: false }), false);
  assert.equal(running('core', {}), false);
});

test('after a setup every module the firm selected is recorded as enabled', () => {
  const root = path.resolve(__dirname, '..', '..').replace(/\\/g, '/');
  const etc = fs.mkdtempSync(path.join(os.tmpdir(), 'sm-rec-')).replace(/\\/g, '/');
  fs.writeFileSync(`${etc}/config.json`, JSON.stringify({ modules: { selected: ['core', 'edge', 'no-such-module', '../x'] } }));
  fs.writeFileSync(`${etc}/state.json`, JSON.stringify({ schemaVersion: 1, config: {}, phases: {}, apps: { 'sentinel-mesh': { enabled: false } } }));
  const r = spawnSync('bash', ['-c', '. "$APPLIANCE_DIR/lib/log.sh"; . "$APPLIANCE_DIR/lib/state.sh"; . "$APPLIANCE_DIR/lib/sentinel-module.sh"; _sm_record_installed'], { encoding: 'utf8',
    env: { ...process.env, APPLIANCE_DIR: root, VIBE_DIR: etc, VIBE_STATE_FILE: `${etc}/state.json`, VIBE_SENTINEL_ETC: etc } });
  assert.equal(r.status, 0, r.stderr);
  const apps = JSON.parse(fs.readFileSync(`${etc}/state.json`, 'utf8')).apps;
  assert.deepEqual(Object.entries(apps).filter(([, a]) => a.enabled).map(([s]) => s).sort(), ['sentinel-core', 'sentinel-edge']);
});

test('unmet requirements stop a module that is not running, and only warn for one that is', () => {
  const src = fs.readFileSync(LIB, 'utf8').replace(/\r\n/g, '\n');
  const fn = src.match(/^sentinel_module_enable\(\) \{[\s\S]*?^\}$/m)[0];
  const enable = (isRunning) => spawnSync('bash', ['-c', `
    _sm_require_sentinel() { :; }; _sm_module_id() { echo core; }; log_step() { :; }; log_ok() { :; }; log_error() { :; }
    log_warn() { echo "warn: $1"; }; die() { echo "die: $1"; exit 1; }; _sm_state_set() { echo "state $*"; }
    _sm_module_running() { return ${isRunning ? 0 : 1}; }; _sm_check_resources() { echo resources; return 1; }; _sm_check_host_prereqs() { return 1; }
    state_in_container() { return 1; }; _sm_ensure_installer() { :; }; _sm_installed() { :; }; _sm_delegate() { echo delegate; }
    ${fn}
    sentinel_module_enable sentinel-core`], { encoding: 'utf8' });
  const on = enable(true);
  assert.equal(on.status, 0, on.stdout + on.stderr);
  assert.match(on.stdout, /warn: sentinel-core is already running[\s\S]*delegate/);
  assert.doesNotMatch(on.stdout, /resources/);
  const off = enable(false);
  assert.equal(off.status, 1);
  assert.match(off.stdout, /resources[\s\S]*die: pre-flight failed/);
  assert.doesNotMatch(off.stdout, /delegate/);
});
