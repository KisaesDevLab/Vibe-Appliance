// tests/console/redact.test.js
//
// "Ask Claude" used to send the raw log tail. The scripts copy an app's
// last 50 container log lines into the same files, so client data and any
// secret an app printed went to Anthropic. console/lib/redact.js decides
// what may leave the box; these tests pin what may not.

const test   = require('node:test');
const assert = require('node:assert/strict');
const fs     = require('node:fs');
const os     = require('node:os');
const path   = require('node:path');

const R = require('../../console/lib/redact');

const own = (msg, extra = '') =>
  `{"ts":"2026-12-16T10:00:00Z","phase":"enable-app","level":"error","msg":${JSON.stringify(msg)}${extra}}`;

test('splitLog keeps appliance lines and withholds everything else', () => {
  const raw = [
    own('pulling images'),
    'a1b2c3: Pull complete',
    'vibe-tb  | client Jane Roe balance 1200.50',
    '{"level":30,"time":1765880000000,"msg":"invoice for Jane Roe"}',          // pino
    '{"ts":"2026-12-16T10:00:00Z","level":"info","msg":"invoice for Jane Roe"}', // app JSON, no phase
    '{"ts":"2026-12-16T10:00:00Z","phase":7,"level":"info","msg":"Jane Roe"}',
    own('health check timeout', ',"slug":"vibe-tb"'),
    '',
  ].join('\n');
  const out = R.splitLog(raw);
  assert.equal(out.linesKept, 2);
  assert.equal(out.withheldCount, 5);
  assert.doesNotMatch(out.text, /Jane Roe/);
  assert.match(out.text, /pulling images[\s\S]*health check timeout/, 'kept lines stay in order');
  assert.match(out.withheldText, /Pull complete[\s\S]*Jane Roe/);
});

test('splitLog looks past a long raw block to find the appliance entries', () => {
  const raw = [own('the cause'), ...Array(400).fill('Downloading layer')].join('\n');
  const out = R.splitLog(raw, { lines: 50 });
  assert.match(out.text, /the cause/);
  assert.equal(out.withheldCount, 400);
});

test('splitLog reports an all-raw log as nothing kept', () => {
  const out = R.splitLog('10:00:00Z fetching\nsomething else\n');
  assert.equal(out.linesKept, 0);
  assert.equal(out.withheldCount, 2);
});

test('the digest changes when the withheld text does, and only then', () => {
  const a = R.splitLog([own('x'), 'raw one'].join('\n'));
  assert.equal(a.digest, R.splitLog([own('x'), 'raw one', own('y')].join('\n')).digest);
  assert.notEqual(a.digest, R.splitLog([own('x'), 'raw one', 'raw two'].join('\n')).digest);
  assert.equal(R.splitLog(own('x')).digest, null);
});

test('secrets are removed from the withheld text too, before it is trimmed', () => {
  const secret = 'correct-horse-battery';
  const raw = [own('x'), 'a'.repeat(50), `login with ${secret} failed`, 'tail'].join('\n');
  for (let max = 5; max < 90; max++) {
    const out = R.splitLog(raw, { secretValues: [secret], maxWithheldChars: max });
    assert.doesNotMatch(out.withheldText, /horse|battery/, `cut at ${max}`);
  }
});

test('known secret values are removed in every form they are printed in', () => {
  const s = 'p@ss"word/9+x';
  const line = [s, JSON.stringify(s), encodeURIComponent(s), Buffer.from(s).toString('base64')].join(' | ');
  const out = R.redactText(line, [s]);
  assert.equal(out, '[REDACTED] | "[REDACTED]" | [REDACTED] | [REDACTED]');
});

test('a secret containing another secret is removed whole', () => {
  assert.equal(R.redactText('k=abcdef123456', ['abcdef', 'abcdef123456']), 'k=[REDACTED]');
});

// Token-shaped strings are joined at run time. Written out whole, a made-up
// key sets off GitHub secret scanning (it did, on the Tailscale one).
const fake = (...parts) => parts.join('');

test('patterns catch secrets the env files do not hold', () => {
  const cases = {
    'postgresql://vibetb:hunter22@postgres:5432/db': /hunter22/,
    'redis://:hunter22@redis:6379/1': /hunter22/,
    'GET https://x.test/cb?code=abc123&state=zz HTTP': /abc123|zz/,
    'Authorization: Bearer abc.def-123456789': /abc\.def/,
    '{"Authorization":["Basic dXNlcjpwYXNz"]}': /dXNlcjpwYXNz/,
    'Set-Cookie: sid=s3cr3tvalue; Path=/': /s3cr3tvalue/,
    [fake('sk-', 'ant-api03-abcdefghijklmnop_qrst')]: /abcdefgh/,
    [fake('gh', 'p_abcdefghijklmnopqrstuvwxyz0123')]: /abcdefgh/,
    [fake('ts', 'key-auth-kABCDEF12345-xyz')]: /ABCDEF/,
    [fake('jwt ey', 'JhbGciOiJIUzI1NiJ9.ey', 'JzdWIiOiIxIn0.sig_nature')]: /eyJ|sig_nature/,
    'POSTGRES_PASSWORD=abcd': /abcd/,
    '{\\"password\\":\\"tulips\\"}': /tulips/,
    'token: a8f7c6d5e4': /a8f7c6d5e4/,
    'SSN 123-45-6789, EIN 12-3456789': /\d{3}-\d{2}|\d{7}/,
    [fake('-----BEGIN PRIVATE', ' KEY-----\\nMIIEabc\\n-----END PRIVATE', ' KEY-----')]: /MIIE/,
  };
  for (const [input, leak] of Object.entries(cases)) {
    const out = R.redactText(input);
    assert.match(out, /\[REDACTED\]/, input);
    assert.doesNotMatch(out, leak, input);
  }
});

test('ordinary diagnostic text survives', () => {
  for (const s of [
    'Cloudflare token: rejected',
    'image pull failed: denied by ghcr.io/kisaesdevlab/vibe-tb',
    'http://vibe-caddy/tb/health returned 502 after 120s',
    'check that REDIS_PASSWORD in /opt/vibe/env/shared.env matches',
    'digest sha256:0b1c2d3e4f5061728394a5b6c7d8e9f00112233445566778899aabbccddeeff0',
    'host 192.168.1.50 port 5432 refused the connection',
  ]) assert.equal(R.redactText(s), s);
});

test('collectSecretValues reads every env file and the password inside URLs', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'redact-'));
  try {
    fs.writeFileSync(path.join(dir, 'shared.env'),
      '# c\nJWT_SECRET="quoted-jwt-value"\nCONSOLE_ADMIN_USER=administrator\nCOOKIE_SECURE=true\nSHORT_TOKEN=ab\n');
    fs.writeFileSync(path.join(dir, 'vibe-x.env'), 'DATABASE_URL=postgresql://u:db-pa%2Fss@postgres/x\nODD_NAME=declared-value\n');
    fs.writeFileSync(path.join(dir, 'shared.env.bak'), 'JWT_SECRET=older-jwt-value\n');
    const v = R.collectSecretValues({
      envDir: dir, extraEnv: { TUNNEL_TOKEN: 'from-process' }, extraValues: ['admin-pass', null],
      declaredSecret: (k) => k === 'ODD_NAME',
    });
    assert.deepEqual([...v].sort(), ['admin-pass', 'db-pa%2Fss', 'db-pa/ss', 'declared-value',
      'from-process', 'older-jwt-value', 'quoted-jwt-value']);
  } finally { fs.rmSync(dir, { recursive: true, force: true }); }
});

test('collectSecretValues throws when the env folder cannot be read', () => {
  assert.throws(() => R.collectSecretValues({ envDir: path.join(os.tmpdir(), 'no-such-env-dir') }));
});

test('every secret setting in the shipped templates is treated as secret', () => {
  const dir = path.join(__dirname, '..', '..', 'env-templates');
  const files = [...fs.readdirSync(dir), ...fs.readdirSync(path.join(dir, 'per-app')).map((f) => path.join('per-app', f))]
    .filter((f) => f.endsWith('.tmpl'));
  const keys = new Set(files.flatMap((f) =>
    [...fs.readFileSync(path.join(dir, f), 'utf8').matchAll(/^#? ?([A-Z][A-Z0-9_]+)=/gm)].map((m) => m[1])));
  const sensitive = [...keys].filter((k) => /PASSWORD|_PASS$|PASSPHRASE|SECRET|TOKEN$|_KEY$|SALT/.test(k) && k !== 'LICENSE_PUBLIC_KEY');
  assert.ok(sensitive.length > 20);
  assert.deepEqual(sensitive.filter((k) => !R.isSecretKey(k)), []);
});
