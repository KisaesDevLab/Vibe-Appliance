// tests/bootstrap/secrets-render.test.js — shared.env holds the database
// password and the encryption keys, so writing it again must never lose one.

'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const REPO = path.resolve(__dirname, '..', '..');
const fwd = (p) => p.replace(/\\/g, '/');

function box() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-secrets-'));
  for (const d of ['env', 'logs/host-actions']) fs.mkdirSync(path.join(dir, d), { recursive: true });
  const file = path.join(dir, 'env', 'shared.env');
  const sh = (body) => spawnSync('bash', ['-c', `set -euo pipefail
. "$APPLIANCE_DIR/lib/log.sh"; . "$APPLIANCE_DIR/lib/state.sh"; . "$APPLIANCE_DIR/lib/secrets.sh"; log_init
${body}`], { encoding: 'utf8', env: { ...process.env, VIBE_DIR: fwd(dir), APPLIANCE_DIR: fwd(REPO), NO_COLOR: '1' } });
  const read = () => Object.fromEntries(fs.readFileSync(file, 'utf8').split('\n')
    .filter((l) => /^[A-Z]/.test(l)).map((l) => [l.slice(0, l.indexOf('=')), l.slice(l.indexOf('=') + 1)]));
  return { dir, file, sh, read };
}
const BOUND = ['POSTGRES_PASSWORD', 'ENCRYPTION_KEY', 'SETTINGS_ENCRYPTION_KEY', 'DUPLICATI_PASSPHRASE'];

test('a re-render keeps every secret and the keys other scripts added', () => {
  const b = box();
  assert.equal(b.sh('secrets_render "" false').status, 0);
  fs.appendFileSync(b.file, 'TUNNEL_TOKEN=connector\nCLOUDFLARE_API_TOKEN=dns\n');
  const before = b.read();
  assert.equal(b.sh('secrets_render "" false').status, 0);
  assert.deepEqual(b.read(), before);
  assert.equal(before.TUNNEL_TOKEN, 'connector');
});

test('--reset-env changes the sign-in secrets and keeps those bound to stored data', () => {
  const b = box();
  b.sh('secrets_render "" false');
  fs.appendFileSync(b.file, 'TUNNEL_TOKEN=connector\n');
  const before = b.read();
  assert.equal(b.sh('secrets_render "" true').status, 0);
  const after = b.read();
  for (const k of [...BOUND, 'TUNNEL_TOKEN']) { assert.ok(before[k], k); assert.equal(after[k], before[k], k); }
  assert.notEqual(after.CONSOLE_ADMIN_PASSWORD, before.CONSOLE_ADMIN_PASSWORD);
  assert.equal(fs.readdirSync(path.join(b.dir, 'env')).filter((f) => f.includes('.bak.')).length, 1);
});

test('a render that cannot make a key, or cannot write, fails and leaves the file alone', () => {
  const b = box();
  b.sh('secrets_render "" false');
  const before = fs.readFileSync(b.file, 'utf8');
  // Called the way bootstrap does: inside `if`, where errexit is off.
  const call = 'if secrets_render "" true; then echo OK; else echo FAILED; fi';
  assert.match(b.sh(`_gen_hex32() { return 1; }; ${call}`).stdout, /FAILED/);
  assert.equal(fs.readFileSync(b.file, 'utf8'), before);
  assert.match(b.sh(`mv() { return 1; }; ${call}`).stdout, /FAILED/);
  assert.match(b.sh(`cat() { echo short; }; ${call}`).stdout, /FAILED/, 'a cut-off write is noticed');
  assert.equal(fs.readFileSync(b.file, 'utf8'), before);
});

test('passwords that an earlier version wrote to a log are blanked', () => {
  const b = box();
  b.sh('secrets_render "" false');
  const s = b.read();
  const logs = ['self-update.log', 'host-actions/a1.log'].map((f) => path.join(b.dir, 'logs', f));
  for (const l of logs) fs.writeFileSync(l, `Password:  ${s.CONSOLE_ADMIN_PASSWORD}\nkeep this line\n`);
  assert.equal(b.sh('secrets_scrub_logs').status, 0);
  for (const l of logs) {
    const t = fs.readFileSync(l, 'utf8');
    assert.ok(!t.includes(s.CONSOLE_ADMIN_PASSWORD));
    assert.match(t, /keep this line/);
  }
});

test('bootstrap refuses to invent new keys for a box that already has a database', () => {
  const src = fs.readFileSync(path.join(REPO, 'bootstrap.sh'), 'utf8').replace(/\r\n/g, '\n');
  const fn = src.slice(src.indexOf('phase_secrets() {'), src.indexOf('# --reset-env vs. the initialized database')) + '\necho WENT-ON\n}\n';
  const b = box();
  const run = () => b.sh(`CONFIG_RESET_ENV=false; log_phase_banner() { :; }; state_set_phase() { :; }\n${fn}\nphase_secrets`);
  assert.match(run().stdout, /WENT-ON/, 'a new box goes on');
  fs.mkdirSync(path.join(b.dir, 'data', 'postgres'), { recursive: true });
  fs.writeFileSync(path.join(b.dir, 'data', 'postgres', 'PG_VERSION'), '16');
  fs.writeFileSync(b.file + '.bak.20260101000000', 'POSTGRES_PASSWORD=x\n');
  const r = run();
  assert.notEqual(r.status, 0);
  assert.doesNotMatch(r.stdout, /WENT-ON/);
  assert.match(r.stdout + r.stderr, /shared\.env\.bak\.20260101000000/, 'and names the copy to put back');
  assert.ok(!fs.existsSync(b.file));
});

test('leaving domain mode does not replace a damaged state.json', () => {
  const b = box();
  const state = path.join(b.dir, 'state.json');
  fs.writeFileSync(state, '{"apps":{"vibe-tb":{"enabled":true}},}');
  const r = spawnSync('bash', [fwd(path.join(REPO, 'lib', 'exit-domain-mode.sh'))], {
    encoding: 'utf8', input: 'lan\n', env: { ...process.env, VIBE_DIR: fwd(b.dir), APPLIANCE_DIR: fwd(REPO), VIBE_FORCE_YES: '1' },
  });
  assert.notEqual(r.status, 0);
  assert.equal(fs.readFileSync(state, 'utf8'), '{"apps":{"vibe-tb":{"enabled":true}},}');
});
