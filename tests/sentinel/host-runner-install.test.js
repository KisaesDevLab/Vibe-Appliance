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
  return JSON.parse(fs.readFileSync(path.join(vibe, 'host-actions/done', `${id}.json`), 'utf8'));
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
