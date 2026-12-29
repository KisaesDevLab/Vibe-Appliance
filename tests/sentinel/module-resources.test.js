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
  assert.match(fs.readFileSync(LIB, 'utf8'), /_sm_module_running "\$\(_sm_module_id "\$slug"\)" \|\| _sm_check_resources "\$slug"/);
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
