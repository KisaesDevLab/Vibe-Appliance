// The sentinel-identity host action, run for real: a request goes into the
// queue and lib/host-runner.sh runs a stand-in identity.sh. Checks the verb
// allowlist, that only Sentinel units are accepted, and that stdout (which
// can hold a break-glass password shown once) goes to done/<id>.out, never
// into the transcript.
'use strict';
const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { test } = require('node:test');

const REPO = path.resolve(__dirname, '..', '..');
const haveFlock = spawnSync('sh', ['-c', 'command -v flock']).status === 0;
const skip = haveFlock ? false : 'flock not installed';

function setup() {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'si-runner-'));
  const vibe = path.join(root, 'vibe'), appl = path.join(root, 'appliance');
  fs.mkdirSync(path.join(appl, 'lib'), { recursive: true });
  fs.mkdirSync(path.join(appl, 'console', 'manifests'), { recursive: true });
  fs.mkdirSync(path.join(vibe, 'host-actions/queue'), { recursive: true });
  for (const f of ['log.sh', 'state.sh', 'host-runner.sh', 'ha-summary.py']) fs.copyFileSync(path.join(REPO, 'lib', f), path.join(appl, 'lib', f));
  for (const f of ['sentinel-core.json', 'vibe-tb.json']) {
    fs.copyFileSync(path.join(REPO, 'console', 'manifests', f), path.join(appl, 'console', 'manifests', f));
  }
  fs.writeFileSync(path.join(appl, 'lib/identity.sh'),
    `#!/usr/bin/env bash\necho "$*" >> "${root}/calls"\necho "log line for $1" >&2\n[ "$1" = report-host ] && exit 0\necho "password:   S3CRET-ONCE"\n`, { mode: 0o755 });
  fs.writeFileSync(path.join(vibe, 'state.json'), '{"schemaVersion":1,"config":{},"phases":{},"apps":{}}');
  let n = 0;
  const queue = (req) => {
    const id = `17000000000${String(++n).padStart(2, '0')}-deadbeef`;
    fs.writeFileSync(path.join(vibe, 'host-actions/queue', `${id}.json`), JSON.stringify({ id, ...req }));
    return id;
  };
  const drain = () => spawnSync('bash', [path.join(appl, 'lib/host-runner.sh')], { encoding: 'utf8', env: { ...process.env, VIBE_DIR: vibe, APPLIANCE_DIR: appl } });
  const done = (id) => JSON.parse(fs.readFileSync(path.join(vibe, 'host-actions/done', `${id}.json`), 'utf8'));
  const out = (id) => fs.readFileSync(path.join(vibe, 'host-actions/done', `${id}.out`), 'utf8');
  const transcript = (id) => fs.readFileSync(path.join(vibe, 'logs/host-actions', `${id}.log`), 'utf8');
  const calls = () => (fs.existsSync(path.join(root, 'calls')) ? fs.readFileSync(path.join(root, 'calls'), 'utf8').trim().split('\n') : []);
  return { vibe, queue, drain, done, out, transcript, calls };
}

test('register runs on the host; stdout goes to the result file, not the transcript', { skip }, () => {
  const h = setup();
  const id = h.queue({ action: 'sentinel-identity', slug: 'sentinel-core', args: { verb: 'register' } });
  const r = h.drain();
  assert.equal(r.status, 0, r.stderr);
  assert.deepEqual(h.calls(), ['register sentinel-core', 'report-host sentinel-core']);
  assert.equal(h.done(id).exit_code, 0);
  assert.match(h.out(id), /S3CRET-ONCE/);
  assert.doesNotMatch(h.transcript(id), /S3CRET-ONCE/);
  assert.match(h.transcript(id), /log line for register/);
  if (process.platform !== 'win32') {
    assert.equal(fs.statSync(path.join(h.vibe, 'host-actions/done', `${id}.out`)).mode & 0o777, 0o600);
  }
});

test('mode and status map to their identity.sh arguments', { skip }, () => {
  const h = setup();
  h.queue({ action: 'sentinel-identity', slug: 'sentinel-core', args: { verb: 'mode:oidc_only' } });
  h.queue({ action: 'sentinel-identity', slug: 'sentinel-core', args: { verb: 'status' } });
  assert.equal(h.drain().status, 0);
  assert.deepEqual(h.calls(), ['mode sentinel-core oidc_only', 'report-host sentinel-core',
    'status sentinel-core --no-verify', 'report-host sentinel-core']);
});

test('rejected without running: an unknown verb, a mode outside the list', { skip }, () => {
  const h = setup();
  const ids = [
    h.queue({ action: 'sentinel-identity', slug: 'sentinel-core', args: { verb: 'rebase' } }),
    h.queue({ action: 'sentinel-identity', slug: 'sentinel-core', args: { verb: 'mode:off; reboot' } }),
  ];
  assert.equal(h.drain().status, 0);
  assert.deepEqual(h.calls(), []);
  for (const id of ids) assert.equal(h.done(id).exit_code, 97);
});

test('an appliance app is refused: sentinel-identity is for Sentinel units only', { skip }, () => {
  const h = setup();
  const id = h.queue({ action: 'sentinel-identity', slug: 'vibe-tb', args: { verb: 'register' } });
  assert.equal(h.drain().status, 0);
  assert.deepEqual(h.calls(), []);
  assert.equal(h.done(id).exit_code, 96);
});

test('a result nobody collected for an hour is deleted; a fresh one is kept', { skip }, () => {
  const h = setup();
  const done = path.join(h.vibe, 'host-actions/done');
  fs.mkdirSync(done, { recursive: true });
  fs.writeFileSync(path.join(done, 'old.out'), 'password: stale');
  fs.writeFileSync(path.join(done, 'new.out'), 'password: fresh');
  const hourAgo = new Date(Date.now() - 2 * 60 * 60 * 1000);
  fs.utimesSync(path.join(done, 'old.out'), hourAgo, hourAgo);
  assert.equal(h.drain().status, 0);
  assert.ok(!fs.existsSync(path.join(done, 'old.out')));
  assert.ok(fs.existsSync(path.join(done, 'new.out')));
});
