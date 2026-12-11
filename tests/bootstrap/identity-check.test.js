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

test('Authentik not live is named', () => {
  const out = problems(ROUTED, { 'http://vibe-auth-authentik-server:9000/auth/-/health/live/': '503' });
  assert.deepEqual(out, ['Authentik did not answer http://vibe-auth-authentik-server:9000/auth/-/health/live/ (HTTP 503)']);
});

test('a missing Caddyfile is named', () => {
  assert.ok(problems('').some((l) => /missing or empty/.test(l)));
});

test('the provider is found by provides: identity, not by name', () => {
  const out = execFileSync('bash', ['-c',
    `. "${path.join(REPO, 'lib', 'identity-check.sh').replace(/\\/g, '/')}"; identity_provider_manifests "$1"`,
    'x', path.join(REPO, 'console', 'manifests').replace(/\\/g, '/')], { encoding: 'utf8' });
  const files = out.split(/\r?\n/).filter(Boolean).map((f) => path.basename(f.trim()));
  assert.deepEqual(files, ['vibe-auth.json']);
});
