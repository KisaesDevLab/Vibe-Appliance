// tests/console/doctor-run.test.js — one shared run, with a time limit.

const test   = require('node:test');
const assert = require('node:assert/strict');
const { createDoctorRunner } = require('../../console/lib/doctor-run');

const runner = (code, timeoutMs) => createDoctorRunner({ command: process.execPath, args: ['-e', code], env: process.env, timeoutMs });

test('callers share one run, and the next call starts a new one', async () => {
  const run = runner('console.log(process.pid); process.exitCode = 3');
  const [a, b] = await Promise.all([run(), run()]);
  assert.equal(a.code, 3);
  assert.equal(a.stdout, b.stdout);
  assert.notEqual((await run()).stdout, a.stdout);
});

test('a hung run is stopped with a hint, and does not block the next', async () => {
  const run = runner('setInterval(() => {}, 1000)', 300);
  const err = await run().then(() => null, (e) => e);
  assert.equal(err.code, 'DOCTOR_TIMEOUT');
  assert.match(err.message, /run: sudo bash/);
  await assert.rejects(run(), { code: 'DOCTOR_TIMEOUT' }, 'a fresh run starts rather than reusing the failed one');
});
