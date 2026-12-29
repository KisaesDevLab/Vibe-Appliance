// tests/bootstrap/host-checks.test.js — checks that run on a box that is
// already installed must not stop its repair, or advise the wrong thing.

'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const REPO = path.resolve(__dirname, '..', '..');
const fwd = (p) => p.replace(/\\/g, '/');
const read = (f) => fs.readFileSync(path.join(REPO, f), 'utf8').replace(/\r\n/g, '\n');
const fn = (src, name) => { const a = src.indexOf(`\n${name}() {`); assert.ok(a > 0, name); return src.slice(a, src.indexOf('\n}\n', a) + 3); };
const bash = (body, env = {}) => { const r = spawnSync('bash', ['-c', body], { encoding: 'utf8', env: { ...process.env, ...env } }); return r.stdout + r.stderr; };

test('pre-flight disk: 20 GiB for a new box, a warning on an installed one, never below 5', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-disk-'));
  const run = (free, installed) => {
    fs.rmSync(path.join(dir, 'env'), { recursive: true, force: true });
    if (installed) { fs.mkdirSync(path.join(dir, 'env')); fs.writeFileSync(path.join(dir, 'env', 'shared.env'), 'A=1\n'); }
    return bash(`df() { printf 'Avail\\n${free}G\\n'; }; log_check_start() { :; }; log_check_pass() { echo PASS; }; log_check_warn() { echo WARN; }; log_check_fail() { echo FAIL; }
${fn(read('lib/preflight.sh'), 'preflight_disk')}
VIBE_DIR="${fwd(dir)}"; unset VIBE_ENV_SHARED; preflight_disk || true`).trim().split('\n').pop();
  };
  assert.equal(run(100, false), 'PASS');
  assert.equal(run(15, false), 'FAIL');
  assert.equal(run(15, true), 'WARN');
  assert.equal(run(3, true), 'FAIL');
});

test('doctor: Redis stopped on a standby is right; elsewhere the fix names the compose service', () => {
  const run = (standby) => bash(`_check_begin() { :; }; _check_pass() { echo "PASS $*"; }; _check_fail() { echo "FAIL $*"; }; _check_warn() { echo "WARN $*"; }
_container_state() { echo "exited"; }; state_standby_mode() { return ${standby ? 0 : 1}; }
${fn(read('doctor.sh'), 'check_core_container')}
check_core_container vibe-redis Redis`);
  assert.match(run(true), /PASS stopped, as it should be on a standby/);
  const out = run(false);
  assert.match(out, /FAIL/);
  assert.match(out, /up -d redis$/m);
});

test('doctor: every check is on its own line', () => {
  const out = bash(`DOCTOR_JSON=0\n${fn(read('doctor.sh'), '_human_out')}\n_human_out "$(printf 'one\\n')"; _human_out "$(printf 'two\\n')"`);
  assert.equal(out, 'one\ntwo\n');
});
