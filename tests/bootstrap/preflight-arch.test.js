// lib/preflight.sh preflight_arch: most app images are amd64 only, so a new
// ARM host is refused, and one that is already installed is only warned.
'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync } = require('child_process');

const LIB = path.join(__dirname, '..', '..', 'lib').replace(/\\/g, '/');

function arch(machine, installed) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'arch-'));
  if (installed) {
    fs.mkdirSync(path.join(dir, 'env'));
    fs.writeFileSync(path.join(dir, 'env', 'shared.env'), '');
  }
  const r = spawnSync('bash', ['-c',
    `set -uo pipefail; . "${LIB}/log.sh"; log_init; . "${LIB}/preflight.sh"; uname() { echo ${machine}; }; preflight_arch`],
  { encoding: 'utf8', env: { ...process.env, VIBE_DIR: dir.replace(/\\/g, '/') } });
  fs.rmSync(dir, { recursive: true, force: true });
  return { code: r.status, out: r.stdout + r.stderr };
}

test('x86_64 passes', () => assert.equal(arch('x86_64', false).code, 0));

test('a new ARM host is refused with a fix', () => {
  const r = arch('aarch64', false);
  assert.equal(r.code, 1);
  assert.match(r.out, /x86_64 \(Intel\/AMD\) only/);
});

test('an installed ARM host is warned, not blocked', () => {
  const r = arch('aarch64', true);
  assert.equal(r.code, 0, r.out);
  assert.match(r.out, /will not start here/);
});
