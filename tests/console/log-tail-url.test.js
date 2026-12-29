// tests/console/log-tail-url.test.js
//
// The log pages must not put a ".log" file name in a URL: filters in front of
// a site commonly answer those with 403. Runs the real allowlist and handler,
// cut out of console/server.js, and the URL each page builds.

const test   = require('node:test');
const assert = require('node:assert/strict');
const fs     = require('node:fs');
const os     = require('node:os');
const path   = require('node:path');

const ROOT = path.join(__dirname, '..', '..', 'console');
const read = (...p) => fs.readFileSync(path.join(ROOT, ...p), 'utf8');
const SERVER = read('server.js');
const cut = (from, to) => {
  const a = SERVER.indexOf(from);
  assert.ok(a > 0, from);
  return SERVER.slice(a, SERVER.indexOf(to, a) + to.length);
};
const NAMES   = cut('const LOG_NAMES = new Set([', '\n]);');
const HELPERS = cut('function logNameAllowed', '\n}\n') + cut('function logFileFor', '\n}\n');
const HANDLER = cut("app.get('/api/v1/logs/:name'", '\n});');

function harness() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'logtail-'));
  let handler;
  const deps = {
    app: { get: (_p, _auth, h) => { handler = h; } },
    requireAdmin: null, path, LOGS_DIR: dir, tailFile: (p) => fs.readFileSync(p, 'utf8'),
  };
  // eslint-disable-next-line no-new-func
  const names = new Function(...Object.keys(deps), `${NAMES}\n${HELPERS}\n${HANDLER}\nreturn [...LOG_NAMES];`)(...Object.values(deps));
  for (const n of names) for (const f of [n, `${n}.1`]) fs.writeFileSync(path.join(dir, f), `body of ${f}`);
  const get = (name) => {
    const out = { status: 200 };
    const res = { status(c) { out.status = c; return res; }, type: () => res, send(b) { out.body = b; } };
    handler({ params: { name }, query: {} }, res);
    return out;
  };
  return { get, files: names.flatMap((n) => [n, `${n}.1`]) };
}

// The expression each page passes to encodeURIComponent for the log name.
const PAGES = { 'admin.html': read('ui', 'admin.html'), 'logs.js': read('ui', 'static', 'logs.js') };
for (const [page, src] of Object.entries(PAGES)) {
  test(`${page}: every log loads through a URL without ".log"`, () => {
    const m = src.match(/\/api\/v1\/logs\/(?:' \+ |\$\{)encodeURIComponent\((name.*?)\)(?: \+ '|\})\?lines=/);
    assert.ok(m, 'the page builds a log URL');
    // eslint-disable-next-line no-new-func
    const idFor = new Function('name', `return ${m[1]};`);
    const h = harness();
    for (const f of h.files) {
      const id = idFor(f);
      assert.doesNotMatch(id, /\.log/);
      assert.deepEqual(h.get(id), { status: 200, body: `body of ${f}` });
    }
  });
}

test('full file names still work, anything else is still refused', () => {
  const h = harness();
  for (const f of h.files) assert.equal(h.get(f).body, `body of ${f}`);
  for (const bad of ['', '.1', '.log', 'nope', '../state.json', '../logs/bootstrap', 'bootstrap.2', 'bootstrap.log.log', 'bootstrap.1.1']) {
    assert.equal(h.get(bad).status, 404, bad);
  }
});
