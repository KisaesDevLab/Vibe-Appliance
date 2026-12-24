// tests/enable/app-log-files.test.js
//
// The Logs page lists enable-app.log and disable-app.log, but nothing wrote
// them: run as scripts, both fell back to lib/log.sh's bootstrap.log.

const test   = require('node:test');
const assert = require('node:assert/strict');
const fs     = require('node:fs');
const os     = require('node:os');
const path   = require('node:path');
const { spawnSync } = require('node:child_process');

const ROOT = path.join(__dirname, '..', '..');
const fwd = (p) => p.replace(/\\/g, '/');

function run(script, env = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'applog-'));
  const r = spawnSync('bash', [fwd(path.join(ROOT, 'lib', script)), 'no-such-app'], {
    encoding: 'utf8',
    env: { ...process.env, VIBE_LOG_FILE: '', VIBE_LOG_PHASE: '', VIBE_DIR: fwd(dir), NO_COLOR: '1', ...env(dir) },
  });
  assert.notEqual(r.status, 0, 'an unknown app must be refused');
  const logs = path.join(dir, 'logs');
  return { files: fs.readdirSync(logs).filter((f) => f.endsWith('.log')), read: (f) => fs.readFileSync(path.join(logs, f), 'utf8') };
}

for (const name of ['enable-app', 'disable-app']) {
  test(`${name}.sh run as a script writes ${name}.log`, () => {
    const out = run(`${name}.sh`, () => ({}));
    assert.deepEqual(out.files, [`${name}.log`]);
    const line = JSON.parse(out.read(`${name}.log`).trim().split('\n')[0]);
    assert.equal(line.phase, name);
    assert.match(line.msg, /manifest not found/);
  });

  test(`${name}.sh keeps a log file its caller exported`, () => {
    const out = run(`${name}.sh`, (dir) => ({ VIBE_LOG_FILE: fwd(path.join(dir, 'logs', 'bootstrap.log')) }));
    assert.deepEqual(out.files, ['bootstrap.log']);
  });
}
