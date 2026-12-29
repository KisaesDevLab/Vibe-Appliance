// lib/identity-check.sh: after an identity provider is enabled (and from
// doctor), is it routed and answering the way Vibe Sentinel reaches it?
// The real functions run against a fixture Caddyfile, the real vibe-auth
// manifest and a stub probe_http_code.
'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { execFileSync } = require('child_process');

const REPO = path.resolve(__dirname, '..', '..');
const MANIFEST = path.join(REPO, 'console', 'manifests', 'vibe-auth.json');

const ROUTED = [
  'vibe.example-cpa.com {',
  '\t# vibe-auth',
  '\thandle /vibe-auth/* {',
  '\t\thandle {',
  '\t\t\treverse_proxy vibe-auth:8080',
  '\t\t}',
  '\t}',
  '\t# vibe-auth mount /auth (no prefix strip)',
  '\t@vibe_auth_mount0 path /auth',
  '\tredir @vibe_auth_mount0 /auth/ permanent',
  '\thandle /auth/* {',
  '\t\treverse_proxy vibe-auth-authentik-server:9000',
  '\t}',
  '}',
].join('\n') + '\n';

// codes: { url: code }; anything else answers 200.
function problems(caddyfile, codes = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'idchk-'));
  const cf = path.join(dir, 'Caddyfile');
  fs.writeFileSync(cf, caddyfile);
  const stub = Object.entries(codes)
    .map(([u, c]) => `[[ "$1" == "${u}" ]] && { printf '%s' '${c}'; return; }`).join('\n');
  const script = `
probe_http_code() {
${stub}
  printf 200
}
. "${path.join(REPO, 'lib', 'identity-check.sh').replace(/\\/g, '/')}"
identity_routes_problems "$1" "$2"
`;
  try {
    const out = execFileSync('bash', ['-c', script, 'x', MANIFEST.replace(/\\/g, '/'), cf.replace(/\\/g, '/')],
      { encoding: 'utf8', env: { ...process.env, PYTHONIOENCODING: 'utf-8' } });
    return out.split('\n').filter(Boolean);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

test('routed and answering: no problems', () => {
  assert.deepEqual(problems(ROUTED), []);
});

test('a render without the /auth/ mount is named', () => {
  const noAuth = ROUTED.split('\n').filter((l) => !/auth\/\*|authentik|mount0/.test(l)).join('\n');
  const out = problems(noAuth);
  assert.ok(out.some((l) => /no route to Authentik/.test(l)), out.join('\n'));
  assert.ok(out.some((l) => /no \/auth\/ path handler/.test(l)), out.join('\n'));
});

test('a render without the broker is named', () => {
  const out = problems(ROUTED.replace('reverse_proxy vibe-auth:8080', 'reverse_proxy other:8080'));
  assert.deepEqual(out, ['the Caddyfile has no route to the broker (vibe-auth:8080), so /vibe-auth/ is not served']);
});

test('a broker that does not answer /vibe-auth/health is named', () => {
  const out = problems(ROUTED, { 'http://vibe-auth:8080/vibe-auth/health': '502' });
  assert.deepEqual(out, ['the broker did not answer http://vibe-auth:8080/vibe-auth/health (HTTP 502)']);
});

test('a healthy broker that lacks only the shared address is told to update, not to re-render', () => {
  const out = problems(ROUTED, { 'http://vibe-auth:8080/vibe-auth/health': '404' });
  assert.equal(out.length, 1);
  assert.match(out[0], /healthy but too old .*Update Vibe Auth/);
  // Down altogether is still reported as down.
  assert.deepEqual(problems(ROUTED, { 'http://vibe-auth:8080/vibe-auth/health': '404', 'http://vibe-auth:8080/health': '503' }),
    ['the broker did not answer http://vibe-auth:8080/vibe-auth/health (HTTP 404)']);
});

test('Authentik not live is named', () => {
  const out = problems(ROUTED, { 'http://vibe-auth-authentik-server:9000/auth/-/health/live/': '503' });
  assert.deepEqual(out, ['Authentik did not answer http://vibe-auth-authentik-server:9000/auth/-/health/live/ (HTTP 503)']);
});

test('a missing Caddyfile is named', () => {
  assert.ok(problems('').some((l) => /missing or empty/.test(l)));
});

// The REAL renderer (lib/render-caddyfile.sh's embedded Python, as
// tests/routing/subdomain-per-app.test.js runs it) with the real Vibe Auth
// manifest, in each mode: the check must pass on what it actually writes.
const PY = process.env.PYTHON || (process.platform === 'win32' ? 'python' : 'python3');
function extractPyeof(scriptPath, marker) {
  const src = fs.readFileSync(scriptPath, 'utf8');
  const re = /<<'PYEOF'[^\n]*\n([\s\S]*?)\nPYEOF/g;
  let m;
  while ((m = re.exec(src)) !== null) if (m[1].includes(marker)) return m[1];
  throw new Error('no renderer block');
}
function renderReal(mode, routingMode) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'idr-'));
  const man = path.join(dir, 'manifests'), sn = path.join(dir, 'snippets');
  fs.mkdirSync(man); fs.mkdirSync(sn);
  fs.copyFileSync(MANIFEST, path.join(man, 'vibe-auth.json'));
  fs.writeFileSync(path.join(dir, 'state.json'), JSON.stringify({ schemaVersion: 1,
    config: { mode, domain: 'firm.com', email: 'a@firm.com', tunnel_subdomain: 'vibe' },
    apps: { 'vibe-auth': { enabled: true, status: 'running' } } }));
  const tmpl = path.join(dir, 'Caddyfile.tmpl');
  fs.writeFileSync(tmpl, '{\n@VIBE_GLOBAL_SNIPPET@\n}\n@VIBE_LISTEN@ {\n@VIBE_TLS_DIRECTIVE@\n' +
    '\thandle /caddy-health { respond "ok" 200 }\n@VIBE_PATH_HANDLERS@\n' +
    '\thandle { reverse_proxy console:3000 }\n}\n@VIBE_VHOSTS@\n');
  for (const f of ['domain.conf', 'lan.conf', 'tailscale.conf']) fs.writeFileSync(path.join(sn, f), '');
  let py = extractPyeof(path.join(REPO, 'lib', 'render-caddyfile.sh'), 'render_domain_app_vhost');
  py = py.replace(/"\/opt\/vibe\/env\/appliance\.env"/, 'os.environ["TEST_APPLIANCE_ENV"]');
  fs.writeFileSync(path.join(dir, 'r.py'), py);
  const env = path.join(dir, 'a.env');
  fs.writeFileSync(env, `CLOUDFLARE_TUNNEL_ENABLED=true\nDOMAIN_ROUTING_MODE=${routingMode}\n`);
  const out = path.join(dir, 'Caddyfile');
  execFileSync(PY, [path.join(dir, 'r.py'), tmpl, sn, man, path.join(dir, 'state.json'), out],
    { env: { ...process.env, TEST_APPLIANCE_ENV: env, PYTHONPATH: path.join(REPO, 'lib') } });
  const text = fs.readFileSync(out, 'utf8');
  fs.rmSync(dir, { recursive: true, force: true });
  return text;
}

for (const [mode, routingMode] of [['domain', 'single-host'], ['domain', 'subdomain-per-app'], ['lan', 'single-host']]) {
  test(`the real ${mode}/${routingMode} render passes the check`, () => {
    assert.deepEqual(problems(renderReal(mode, routingMode)), []);
  });
}

test('the provider is found by provides: identity, not by name', () => {
  const out = execFileSync('bash', ['-c',
    `. "${path.join(REPO, 'lib', 'identity-check.sh').replace(/\\/g, '/')}"; identity_provider_manifests "$1"`,
    'x', path.join(REPO, 'console', 'manifests').replace(/\\/g, '/')], { encoding: 'utf8' });
  const files = out.split(/\r?\n/).filter(Boolean).map((f) => path.basename(f.trim()));
  assert.deepEqual(files, ['vibe-auth.json']);
});
