// lib/ha-summary.py picks the lines that say why a host action failed.
// They go into done/<id>.json (the console's failure summary) and into the
// runner's JSONL log, which the operator cannot clear - so the secret
// filter matters as much as the choice of lines.
'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { execFileSync } = require('child_process');

const SCRIPT = path.resolve(__dirname, '..', '..', 'lib', 'ha-summary.py');
const PY = process.env.PYTHON || (process.platform === 'win32' ? 'python' : 'python3');

function summarize(text, ...flags) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'ha-sum-'));
  const f = path.join(dir, 'x.log');
  fs.writeFileSync(f, text);
  try {
    return JSON.parse(execFileSync(PY, [SCRIPT, ...flags, f], { encoding: 'utf8' }));
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

const RED = '\x1b[31m', OFF = '\x1b[0m';

test("the installer's numbered summary is taken whole", () => {
  const out = summarize([
    `${RED}PASS${OFF}  Docker is fine.`,
    `${RED}FAIL${OFF}  auditd is not installed.`,
    '      Do this: sudo apt-get install -y auditd',
    '',
    `${RED}Preflight found 2 problem(s):${OFF}`,
    '  1. auditd is not installed.',
    '     Do this: sudo apt-get install -y auditd',
    '  2. Missing permission: Zone > Zone WAF > Edit.',
    '     Do this: Edit the token and add it.',
    `${RED}[ FAIL ]${OFF} Preflight did not pass (host). Nothing was installed.`,
    '',
    'What to do: Do the steps above, then run: sudo bash /opt/vibe-sentinel-installer/install.sh --preflight-only',
  ].join('\n'));
  assert.deepEqual(out, [
    'Preflight found 2 problem(s):',
    '1. auditd is not installed.',
    'Do this: sudo apt-get install -y auditd',
    '2. Missing permission: Zone > Zone WAF > Edit.',
    'Do this: Edit the token and add it.',
    'What to do: Do the steps above, then run: sudo bash /opt/vibe-sentinel-installer/install.sh --preflight-only',
  ]);
});

test('without a numbered summary, the FAIL lines and their steps', () => {
  const out = summarize([
    '[sentinel] Starting core',
    '[ FAIL ] sentinel-api failed its /api/healthz.',
    '',
    'What to do: logs: sudo docker compose -p vibe-sentinel logs sentinel-api',
    '[sentinel] cleanup',
  ].join('\n'));
  assert.deepEqual(out, [
    '[ FAIL ] sentinel-api failed its /api/healthz.',
    'What to do: logs: sudo docker compose -p vibe-sentinel logs sentinel-api',
  ]);
});

test('otherwise the last 20 non-blank lines', () => {
  const lines = Array.from({ length: 30 }, (_, i) => `line ${i + 1}`);
  const out = summarize(lines.join('\n\n'));
  assert.equal(out.length, 20);
  assert.equal(out[0], 'line 11');
  assert.equal(out[19], 'line 30');
});

test('a line that looks like a secret never passes', () => {
  const out = summarize([
    'FAIL  SMTP login refused',
    'password: hunter2-not-real',
    'CLOUDFLARE token=abc123',
    'setup key: XXXX-YYYY',
    'FAIL  token check failed',
  ].join('\n'));
  assert.deepEqual(out, ['FAIL  SMTP login refused', 'FAIL  token check failed']);
  const tail = summarize('a\npassword=x\nb\n');
  assert.deepEqual(tail, ['a', 'b']);
});

test('a missing transcript gives an empty list', () => {
  const out = JSON.parse(execFileSync(PY, [SCRIPT, path.join(os.tmpdir(), 'no-such-ha.log')], { encoding: 'utf8' }));
  assert.deepEqual(out, []);
});

test("lib/log.sh's [fail] lines are failure lines", () => {
  const out = summarize(['12:00:00Z [step] enabling sentinel-core', 'noise',
    '12:00:01Z [fail] sentinel-core did not become healthy', '12:00:02Z [info] done'].join('\n'));
  assert.deepEqual(out, ['12:00:01Z [fail] sentinel-core did not become healthy']);
});

test('credential-looking lines are dropped in any form', () => {
  const out = summarize([
    'IMPORTANT: Break-glass recovery credential (shown once): ABCD-1234',
    '"password": "x"', 'admin pass: s3cr3t', "'token': abc", 'recovery key = Q',
    'Your one-time code: 999', 'a plain line',
  ].join('\n'));
  assert.deepEqual(out, ['a plain line']);
});

test('--no-tail (Sentinel actions): no failure lines means nothing, not the tail', () => {
  assert.deepEqual(summarize('a\nb\nadmin: XYZ-UNRECOGNISED\n', '--no-tail'), []);
  assert.deepEqual(summarize('FAIL: x\n', '--no-tail'), ['FAIL: x']);
});
