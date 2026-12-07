// tests/routing/log-redact.test.js
//
// Caddy's logs must not hold credentials. On this appliance they travel in
// URLs: OIDC ?code=&state= on callbacks, id_token_hint on logout, magic-link
// and password-reset ?token=, and the SSO hand-off redirect that carries
// access and refresh tokens in a fragment (Location: /#sso_token=...). The
// renderer gives every site block a `format filter` access log that keeps the
// path and replaces the query and fragment of the request URI, the Referer
// and the Location response header with [REDACTED]; the template's global
// log (which carries handler-error lines with the request URI and headers)
// is rendered by the same helper, with the enabled apps' logRedact headers.
// Cookie, Set-Cookie and Authorization are redacted by Caddy itself unless a
// server sets log_credentials.
//
// Rendered with the REAL embedded python, template and shipped manifests
// (every routable app enabled), in each routing mode, so a new site block
// that forgets the filter fails here.

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { execFileSync } = require('node:child_process');

const REPO = path.resolve(__dirname, '..', '..');
const MANIFESTS = path.join(REPO, 'console', 'manifests');
const URL_FILTER = 'regexp ([?#]).*$ "${1}[REDACTED]"';

function extractPyeof(scriptPath, marker) {
  const src = fs.readFileSync(scriptPath, 'utf8');
  const re = /<<'PYEOF'[^\n]*\n([\s\S]*?)\nPYEOF/g;
  let m;
  while ((m = re.exec(src)) !== null) if (m[1].includes(marker)) return m[1];
  throw new Error(`no PYEOF block containing ${marker}`);
}

function routableApps() {
  const apps = {};
  for (const f of fs.readdirSync(MANIFESTS)) {
    if (!f.endsWith('.json')) continue;
    const m = JSON.parse(fs.readFileSync(path.join(MANIFESTS, f), 'utf8'));
    if ((m.routing || {}).default_upstream) apps[f.slice(0, -5)] = { enabled: true, status: 'running' };
  }
  return apps;
}

const CASES = {
  lan: [{ mode: 'lan', host_ip: '192.168.1.50' }, 'CLOUDFLARE_TUNNEL_ENABLED=false\n'],
  'single-host': [{ mode: 'domain', domain: 'firm.com', email: 'a@firm.com', tunnel_subdomain: 'vibe' },
    'CLOUDFLARE_TUNNEL_ENABLED=false\nDOMAIN_ROUTING_MODE=single-host\n'],
  'subdomain-per-app': [{ mode: 'domain', domain: 'firm.com', email: 'a@firm.com', tunnel_subdomain: 'vibe' },
    'CLOUDFLARE_TUNNEL_ENABLED=true\nDOMAIN_ROUTING_MODE=subdomain-per-app\n'],
};

function render(name) {
  const [config, env] = CASES[name];
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-logredact-'));
  let py = extractPyeof(path.join(REPO, 'lib', 'render-caddyfile.sh'), 'render_domain_app_vhost');
  py = py.replace(/"\/opt\/vibe\/env\/appliance\.env"/, 'os.environ["TEST_APPLIANCE_ENV"]');
  const pyFile = path.join(dir, 'render.py');
  fs.writeFileSync(pyFile, py);
  const envFile = path.join(dir, 'appliance.env');
  fs.writeFileSync(envFile, env);
  const stateFile = path.join(dir, 'state.json');
  fs.writeFileSync(stateFile, JSON.stringify({ schemaVersion: 1, config, apps: routableApps() }));
  const out = path.join(dir, 'Caddyfile');
  execFileSync('python3', [pyFile, path.join(REPO, 'caddy', 'Caddyfile.tmpl'), path.join(REPO, 'caddy', 'snippets'),
    MANIFESTS, stateFile, out], {
    env: { ...process.env, TEST_APPLIANCE_ENV: envFile, PYTHONPATH: path.join(REPO, 'lib') },
    stdio: ['ignore', 'ignore', 'ignore'],
  });
  // Python writes CRLF on a Windows dev box; the host renders LF.
  return fs.readFileSync(out, 'utf8').replace(/\r\n/g, '\n');
}

// Every `log {` block (global and per site), comments dropped, up to the
// closing brace at its own indent.
function logBlocks(caddy) {
  const lines = caddy.split('\n').filter((l) => !/^\s*#/.test(l));
  const blocks = [];
  for (let i = 0; i < lines.length; i++) {
    const m = /^(\s*)log \{$/.exec(lines[i]);
    if (!m) continue;
    const end = lines.indexOf(`${m[1]}}`, i);
    assert.notEqual(end, -1, `unclosed log block at line ${i + 1}`);
    blocks.push(lines.slice(i, end + 1).join('\n'));
  }
  return blocks;
}

function siteBlock(caddy, host) {
  const start = caddy.indexOf(`\n${host} {\n`);
  assert.notEqual(start, -1, `no site block for ${host}`);
  return caddy.slice(start, caddy.indexOf('\n}\n', start));
}

for (const name of Object.keys(CASES)) {
  test(`${name}: every log block strips the query and fragment from URLs`, () => {
    const caddy = render(name);
    const blocks = logBlocks(caddy);
    // The global block, plus one per site block in domain mode.
    assert.ok(blocks.length >= (name === 'lan' ? 1 : 5), `only ${blocks.length} log blocks rendered`);
    for (const b of blocks) {
      assert.match(b, /format filter \{/, b);
      assert.match(b, /wrap console/, b);
      assert.ok(b.includes(`request>uri ${URL_FILTER}`), b);
      assert.ok(b.includes(`request>headers>Referer ${URL_FILTER}`), b);
      // The SSO hand-off's /#sso_token=... and logout's ?id_token_hint=...
      assert.ok(b.includes(`resp_headers>Location ${URL_FILTER}`), b);
      // One filter per field: a `request>uri query {...}` beside the
      // regexp would make Caddy keep only one of them.
      assert.doesNotMatch(b, /request>uri query/, b);
    }
    // The global (default) logger also gets handler-error lines (a 502),
    // which carry request headers: the apps' logRedact headers go there too.
    assert.match(blocks[0], /request>headers>X-Kiosk-Device-Token delete/, blocks[0]);
    assert.match(blocks[0], /request>headers>X-Vibe-Name delete/, blocks[0]);
    assert.doesNotMatch(caddy, /format console/, 'an unfiltered log block is left');
    // Caddy redacts Cookie / Set-Cookie / Authorization unless this is set.
    assert.doesNotMatch(caddy, /log_credentials/);
  });
}

test('routing.logRedact.headers are still deleted, on the app vhost', () => {
  const caddy = render('subdomain-per-app');
  const files = siteBlock(caddy, 'files.firm.com');
  assert.match(files, /request>headers>X-Vibe-Name delete/);
  assert.match(files, /request>headers>X-Vibe-Note delete/);
  assert.ok(files.includes(`request>uri ${URL_FILTER}`), 'and its URI is filtered like every other vhost');
});

test('Vibe Payroll & Time kiosk credentials are deleted from its logs, in both routing modes', () => {
  const time = siteBlock(render('subdomain-per-app'), 'time.firm.com');
  assert.match(time, /request>headers>X-Kiosk-Device-Token delete/);
  assert.match(time, /request>headers>X-Kiosk-Employee-Session delete/);
  // Single-host: path-mounted under the shared vhost, which carries the
  // union of the enabled apps' headers.
  const shared = siteBlock(render('single-host'), 'vibe.firm.com');
  assert.match(shared, /request>headers>X-Kiosk-Device-Token delete/);
  assert.match(shared, /request>headers>X-Kiosk-Employee-Session delete/);
});

test('the filter keeps the path and drops everything after ? or #', () => {
  // The same expression Caddy runs (RE2 and JS agree on this one).
  const re = /([?#]).*$/;
  const redact = (s) => s.replace(re, '$1[REDACTED]');
  assert.equal(redact('/oidc/callback?code=abc&state=def'), '/oidc/callback?[REDACTED]');
  assert.equal(redact('/#sso_token=abc&sso_refresh=def'), '/#[REDACTED]');
  assert.equal(redact('https://vibe.firm.com/auth/end-session/?id_token_hint=x'),
    'https://vibe.firm.com/auth/end-session/?[REDACTED]');
  assert.equal(redact('/reset?token=abc#x'), '/reset?[REDACTED]');
  assert.equal(redact('/api/health'), '/api/health');
});
