// tests/selfupdate/retry.test.js — an appliance update that downloaded but did
// not install must install when it is run again, although git has nothing new.

'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { execFileSync, spawnSync } = require('node:child_process');

const REPO = path.resolve(__dirname, '..', '..');
const fwd = (p) => p.replace(/\\/g, '/');

test('update again after a failed install runs the installer and keeps the way back', { timeout: 90_000 }, () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-retry-'));
  const up = path.join(dir, 'up'); const box = path.join(dir, 'box');
  const git = (cwd, ...a) => execFileSync('git', ['-c', 'user.name=t', '-c', 'user.email=t@t', '-c', 'core.autocrlf=false', ...a], { cwd, encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim();
  fs.mkdirSync(path.join(up, 'lib'), { recursive: true });
  for (const f of ['self-update.sh', 'log.sh', 'state.sh']) fs.copyFileSync(path.join(REPO, 'lib', f), path.join(up, 'lib', f));
  fs.writeFileSync(path.join(up, 'bootstrap.sh'), `#!/bin/bash\necho ran >> "${fwd(dir)}/ran"\nexit \${BRC:-0}\n`);
  git(up, 'init', '-q', '-b', 'main'); git(up, 'add', '.'); git(up, 'commit', '-qm', 'v1');
  fs.mkdirSync(path.join(box, 'logs'), { recursive: true });
  git(dir, 'clone', '-q', up, path.join(box, 'appliance'));
  const old = git(up, 'rev-parse', 'HEAD');
  fs.writeFileSync(path.join(up, 'new'), 'x'); git(up, 'add', '.'); git(up, 'commit', '-qm', 'v2');
  // The health wait after the install is answered at once.
  fs.mkdirSync(path.join(dir, 'bin'));
  fs.writeFileSync(path.join(dir, 'bin', 'docker'), '#!/bin/bash\n', { mode: 0o755 });
  fs.writeFileSync(path.join(dir, 'bin', 'curl'), '#!/bin/bash\nprintf 200\n', { mode: 0o755 });
  const run = (BRC) => {
    spawnSync('bash', [`${fwd(box)}/appliance/lib/self-update.sh`], { encoding: 'utf8', timeout: 40_000, env: { ...process.env, BRC, VIBE_DIR: fwd(box), PATH: `${path.join(dir, 'bin')}${path.delimiter}${process.env.PATH}` } });
    return JSON.parse(fs.readFileSync(path.join(box, 'logs', 'self-update.status.json'), 'utf8'));
  };
  const first = run('1');
  assert.equal(first.state, 'failed');
  const ran = () => fs.readFileSync(path.join(dir, 'ran'), 'utf8').split('\n').length - 1;
  assert.equal(ran(), 1);
  const second = run('0');
  assert.equal(ran(), 2, 'the installer ran again');
  assert.match(second.rollback_cmd, new RegExp(old), 'and the way back is still the version that worked');
});
