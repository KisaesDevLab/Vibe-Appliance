// tests/console/analyze-log.test.js
//
// Runs the real POST /api/v1/admin/analyze-log handler, cut out of
// console/server.js, with Anthropic replaced by a recorder: what matters is
// the request body that would have left the box.

const test   = require('node:test');
const assert = require('node:assert/strict');
const fs     = require('node:fs');
const os     = require('node:os');
const path   = require('node:path');

const SERVER = fs.readFileSync(path.join(__dirname, '..', '..', 'console', 'server.js'), 'utf8');
const START  = SERVER.indexOf("app.post('/api/v1/admin/analyze-log'");
const BODY   = SERVER.slice(START, SERVER.indexOf('\n});', START) + 4);
const SECRET = 'planted-secret-value';
const own = (msg) => `{"ts":"2026-12-16T10:00:00Z","phase":"enable-app","level":"error","msg":${JSON.stringify(msg)}}`;

function harness(logText, { secretsThrow = false, reply } = {}) {
  assert.ok(START > 0);
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'analyze-'));
  fs.writeFileSync(path.join(dir, 'enable-app.log'), logText);
  const sent = []; const audits = [];
  let handler;
  const deps = {
    app: { post: (_p, _auth, h) => { handler = h; } },
    requireAdmin: null, path, process: { env: {} }, ENV_DIR: dir, LOGS_DIR: dir, ADMIN_USER: 'admin',
    LOG_NAMES: new Set(['enable-app.log']), logNameAllowed: (n) => n === 'enable-app.log',
    parseEnvFile: () => ({ ANTHROPIC_API_KEY: 'sk-test' }),
    tailFile: (p) => fs.readFileSync(p, 'utf8'),
    log: () => {}, redact: require('../../console/lib/redact'),
    knownSecretValues: () => { if (secretsThrow) throw new Error('EACCES'); return [SECRET]; },
    ANALYZE_LOG_SYSTEM_PROMPT: 'sys',
    ANALYZE_LOG_AUDIT_STMT: { run: (...a) => audits.push(JSON.parse(a[7])) },
    _testFetch: async (_u, o) => {
      sent.push(o.body);
      if (reply === 'abort') return { ok: false, status: 0, error: 'This operation was aborted' };
      return { ok: true, status: 200,
               body: JSON.stringify(reply || { content: [{ type: 'text', text: 'answer' }], stop_reason: 'end_turn' }) };
    },
  };
  // eslint-disable-next-line no-new-func
  new Function(...Object.keys(deps), BODY)(...Object.values(deps));
  const ask = (body) => new Promise((resolve, reject) => {
    const res = { status() { return res; }, json: resolve };
    handler({ body: { log: 'enable-app.log', ...body } }, res).catch(reject);
  });
  return { ask, sent, audits, append: (t) => fs.appendFileSync(path.join(dir, 'enable-app.log'), t) };
}

const MIXED = [own(`password was ${SECRET}`), 'vibe-tb | client Jane Roe', own('health check timeout')].join('\n') + '\n';

test('app output and secrets do not leave the box', async () => {
  const h = harness(MIXED);
  const r = await h.ask({ context: { what_i_was_doing: `typed ${SECRET}` } });
  assert.equal(r.ok, true);
  assert.equal(h.sent.length, 1);
  assert.doesNotMatch(h.sent[0], /Jane Roe|planted-secret/);
  assert.match(h.sent[0], /health check timeout/);
  assert.equal(r.withheld.count, 1);
  assert.match(r.withheld.text, /Jane Roe/, 'the admin can read what was held back');
  assert.deepEqual([h.audits[0].withheld, h.audits[0].withheld_shared], [1, false]);
});

test('reviewed lines are sent only with their digest', async () => {
  const h = harness(MIXED);
  const { withheld } = await h.ask({});
  const r = await h.ask({ share_withheld: withheld.digest });
  assert.equal(r.withheld_shared, true);
  assert.match(h.sent[1], /Jane Roe/);
  assert.doesNotMatch(h.sent[1], /planted-secret/);
  assert.equal(h.audits[1].withheld_shared, true);
});

test('lines that arrived after the review are not sent', async () => {
  const h = harness(MIXED);
  const { withheld } = await h.ask({});
  h.append('vibe-tb | client John Doe\n');
  const r = await h.ask({ share_withheld: withheld.digest });
  assert.equal(r.code, 'withheld-changed');
  assert.match(r.withheld.text, /John Doe/);
  assert.equal(h.sent.length, 1);
});

test('a log of only raw output sends nothing until shared', async () => {
  const h = harness('vibe-tb | client Jane Roe\n');
  const r = await h.ask({});
  assert.equal(r.code, 'only-withheld');
  assert.equal(h.sent.length, 0);
  assert.equal((await h.ask({ share_withheld: r.withheld.digest })).ok, true);
});

test('nothing is sent when the secrets cannot be read', async () => {
  const h = harness(MIXED, { secretsThrow: true });
  assert.equal((await h.ask({})).code, 'redaction-failed');
  assert.equal(h.sent.length, 0);
});

test('the reply has room for thinking and a full answer', async () => {
  const h = harness(MIXED);
  const r = await h.ask({});
  assert.equal(r.truncated, false);
  assert.ok(JSON.parse(h.sent[0]).max_tokens >= 8000);
});

test('a reply that ran out of room says so', async () => {
  const cut = harness(MIXED, { reply: { content: [{ type: 'text', text: 'half an' }], stop_reason: 'max_tokens' } });
  const r = await cut.ask({});
  assert.equal(r.ok, true);
  assert.equal(r.truncated, true);
  const empty = harness(MIXED, { reply: { content: [{ type: 'thinking', thinking: '' }], stop_reason: 'max_tokens' } });
  assert.equal((await empty.ask({})).code, 'too-long');
});

test('a refusal is reported plainly', async () => {
  const h = harness(MIXED, { reply: { content: [], stop_reason: 'refusal' } });
  assert.equal((await h.ask({})).code, 'refused');
});

test('a slow reply stops in time and every failure is audited', async () => {
  const h = harness(MIXED, { reply: 'abort' });
  assert.equal((await h.ask({})).code, 'timeout');
  assert.equal(h.audits[0].error_code, 'timeout');
  const r = harness(MIXED, { reply: { content: [], stop_reason: 'refusal' } });
  await r.ask({});
  assert.equal(r.audits[0].error_code, 'refused');
  assert.match(SERVER.slice(START), /\}, 90_000\);/, 'stays under the 100 seconds Cloudflare allows');
});

test('answers keep their dashes and arrows', () => {
  const start = SERVER.indexOf('async function _testFetch');
  const src = SERVER.slice(start, SERVER.indexOf('\n}\n', start) + 2);
  const re = /body = body\.replace\((\/.*\/g), '\?'\)/.exec(src);
  assert.ok(re, 'found the clean-up line');
  // eslint-disable-next-line no-eval
  const clean = (t) => t.replace(eval(re[1]), '?');
  assert.equal(clean('Restart Caddy — then check → health'), 'Restart Caddy — then check → health');
  assert.equal(clean('bad\x00byte\x1b[31m'), 'bad?byte?[31m');
});
