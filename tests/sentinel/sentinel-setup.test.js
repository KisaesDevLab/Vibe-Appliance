// console/lib/sentinel-setup.js: the Sentinel section's catalog state, the
// Set up Sentinel answer checks (which mirror vibe-sentinel-installer's
// lib/validate.sh) and the prerequisites panel's gate.
'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const path = require('path');
const S = require('../../console/lib/sentinel-setup');

const MANIFESTS = {
  'vibe-tb':       { slug: 'vibe-tb' },
  'sentinel-core': { slug: 'sentinel-core', runtime: 'sentinel' },
  'sentinel-keys': { slug: 'sentinel-keys', runtime: 'sentinel' },
};

test('Sentinel counts as installed when the host says so, or a unit is enabled', () => {
  assert.equal(S.sentinelInstalled(MANIFESTS, {}), false);
  assert.equal(S.sentinelInstalled(MANIFESTS, { 'vibe-tb': { enabled: true } }), false);
  assert.equal(S.sentinelInstalled(MANIFESTS, { 'sentinel-keys': { enabled: false } }), false);
  assert.equal(S.sentinelInstalled(MANIFESTS, { 'sentinel-core': { enabled: true } }), true);
  assert.equal(S.sentinelInstalled(MANIFESTS, undefined), false);
  // Installed from a terminal, or an install whose follow-on enable failed:
  // no card is enabled, but the host has the merged compose file.
  assert.equal(S.sentinelInstalled(MANIFESTS, {}, { sentinel: { status: 'installed' } }), true);
  assert.equal(S.sentinelInstalled(MANIFESTS, {}, { sentinel: { status: 'absent' } }), false);
  // An enabled card wins over a stale "absent".
  assert.equal(S.sentinelInstalled(MANIFESTS, { 'sentinel-core': { enabled: true } }, { sentinel: { status: 'absent' } }), true);
});

test('a card shows the real address, and links only what a browser can open', () => {
  const unit = (ingress, runtime = 'sentinel') => ({ slug: 'x', runtime, ingress });
  const host = { sentinel: { status: 'installed', detail: 'firm.example' } };
  const web = unit({ via: 'tunnel', origin: 'http', hostname: 'vault' });
  assert.equal(S.ingressUrl(web, host), 'https://vault.firm.example/');
  // Only computers on the mesh, or only programs: a name, not a link.
  for (const i of [{ via: 'mesh', origin: 'http', hostname: 'p' }, { via: 'tunnel', origin: 'http2', hostname: 'p' }]) {
    assert.equal(S.ingressHost(unit(i), host), 'p.firm.example');
    assert.equal(S.ingressUrl(unit(i), host), null);
  }
  // No domain recorded, or not one: nothing is made up.
  for (const detail of [undefined, '', 'localhost', 'a.example/x', 'javascript:alert(1)', 'a.example\nb']) {
    assert.equal(S.ingressUrl(web, { sentinel: { status: 'installed', detail } }), null, String(detail));
  }
  assert.equal(S.ingressUrl(web, undefined), null);
  assert.equal(S.ingressHost(unit({ via: 'none' }), host), null);
  assert.equal(S.ingressHost(unit(web.ingress, 'appliance'), host), null);
});

test('a compensating control must say what the firm uses', () => {
  assert.match(S.compControlProblem('keys', ''), /required/);
  assert.match(S.compControlProblem('keys', '   '), /required/);
  assert.match(S.compControlProblem('sentinel-print', 'print'), /does not say/);
  assert.match(S.compControlProblem('mesh', 'N/A'), /does not say/);
  assert.match(S.compControlProblem('keys', 'sentinel-keys'), /does not say/);
  assert.match(S.compControlProblem('keys', '1Password'), /too short.*9 characters; at least 15/);
  assert.equal(S.compControlProblem('keys', 'Firm uses 1Password Business with enforced MFA'), null);
  for (const [mod, ex] of Object.entries(S.COMP_CONTROL_EXAMPLES)) {
    for (const e of ex) assert.equal(S.compControlProblem(mod, e), null, `${mod}: ${e}`);
  }
});

test('subnets: a network passes, host bits get the network, junk is refused', () => {
  assert.deepEqual(S.checkCidr('192.168.1.0/24'), { ok: true, network: '192.168.1.0/24' });
  assert.deepEqual(S.checkCidr(' 10.0.0.0/8 '), { ok: true, network: '10.0.0.0/8' });
  assert.deepEqual(S.checkCidr('192.168.1.5/24'), { ok: false, network: '192.168.1.0/24' });
  assert.deepEqual(S.checkCidr('192.168.1.0/22'), { ok: false, network: '192.168.0.0/22' });
  assert.deepEqual(S.checkCidr('0.0.0.0/0'), { ok: true, network: '0.0.0.0/0' });
  assert.match(S.checkCidr('300.1.1.0/24').error, /above 255/);
  assert.match(S.checkCidr('10.0.0.0/33').error, /above \/32/);
  assert.match(S.checkCidr('office').error, /not a subnet/);
  assert.deepEqual(S.subnetProblems(['192.168.1.0/24', '10.1.1.1/16', 'x']), [
    '10.1.1.1/16 is not a network address; use 10.1.0.0/16.',
    '"x" is not a subnet in CIDR form (for example 192.168.1.0/24).',
  ]);
});

test('a leading zero in a subnet is refused (octal in bash and ufw)', () => {
  assert.equal(S.checkCidr('192.168.08.0/24').ok, false);
  assert.match(S.checkCidr('192.168.08.0/24').error, /leading zero/);
  assert.equal(S.checkCidr('10.0.0.0/08').ok, false);
  assert.equal(S.checkCidr('10.0.0.0/8').ok, true);
  assert.equal(S.checkCidr('0.0.0.0/0').ok, true);
});

test('the Vibe Auth URL is https and a host, nothing else', () => {
  assert.equal(S.normalizeVibeAuthUrl('https://apps.example-cpa.com/'), 'https://apps.example-cpa.com');
  assert.equal(S.normalizeVibeAuthUrl('https://apps.example-cpa.com/vibe-auth/x'), 'https://apps.example-cpa.com');
  assert.equal(S.normalizeVibeAuthUrl('https://apps.example-cpa.com:8443'), 'https://apps.example-cpa.com:8443');
  assert.equal(S.normalizeVibeAuthUrl('http://apps.example-cpa.com'), null);
  assert.equal(S.normalizeVibeAuthUrl('https://u:p@apps.example-cpa.com'), null);
  assert.equal(S.normalizeVibeAuthUrl('file:///etc/passwd'), null);
  assert.equal(S.normalizeVibeAuthUrl('not a url'), null);
});

test('the Vibe Auth verdict names the half that failed', () => {
  assert.equal(S.vibeAuthVerdict(200, 200).ok, true);
  assert.equal(S.vibeAuthVerdict(204, 200).ok, true);
  // The installer's rule: the broker exactly 200, no redirects followed.
  assert.equal(S.vibeAuthVerdict(302, 302).ok, false);
  assert.equal(S.vibeAuthVerdict(200, 301).ok, false);
  assert.match(S.vibeAuthVerdict(0, 0).message, /Nothing answered/);
  assert.match(S.vibeAuthVerdict(200, 404).message, /broker does not.*returned 404/);
  assert.match(S.vibeAuthVerdict(502, 200).message, /Authentik does not.*returned 502/);
  assert.match(S.vibeAuthVerdict(404, 404).message, /not Vibe Auth/);
});

test('Continue needs Vibe Auth answering and both boxes ticked; auditd is not a gate', () => {
  assert.equal(S.prereqsReady({ vibeAuthOk: true, cloudflareConfirmed: true, smtpConfirmed: true }), true);
  assert.equal(S.prereqsReady({ vibeAuthOk: false, cloudflareConfirmed: true, smtpConfirmed: true }), false);
  assert.equal(S.prereqsReady({ vibeAuthOk: true, cloudflareConfirmed: false, smtpConfirmed: true }), false);
  assert.equal(S.prereqsReady({ vibeAuthOk: true, cloudflareConfirmed: true, smtpConfirmed: false }), false);
});

test("the token permissions follow the installer's scopes file", () => {
  const doc = { scopes: [
    { id: 'dns' }, { id: 'tunnel' }, { id: 'access' },
    { id: 'waf', when: { module: 'keys', vaultwarden_mode: 'tunnel' } },
    { id: 'settings', when: { module: 'mesh' } },
    { id: 'workers_scripts', when: { module: 'edge' }, required: false },
  ] };
  const ids = (mods, vw) => S.requiredScopes(doc, mods, vw).map((s) => s.id);
  assert.deepEqual(ids(['core']), ['dns', 'tunnel', 'access']);
  assert.deepEqual(ids(['core', 'sentinel-keys'], 'tunnel'), ['dns', 'tunnel', 'access', 'waf']);
  assert.deepEqual(ids(['core', 'keys']), ['dns', 'tunnel', 'access', 'waf']);
  assert.deepEqual(ids(['core', 'keys'], 'mesh_only'), ['dns', 'tunnel', 'access']);
  assert.deepEqual(ids(['core', 'mesh', 'edge']), ['dns', 'tunnel', 'access', 'settings', 'workers_scripts']);
  assert.deepEqual(S.requiredScopes(null, ['core']), []);
});

test("the installer's real scopes file reads with these rules, when the checkout is beside this repo", (t) => {
  const dir = process.env.SENTINEL_INSTALLER_DIR || path.resolve(__dirname, '..', '..', '..', 'vibe-sentinel-installer');
  const p = path.join(dir, 'preflight', 'cloudflare-scopes.json');
  if (!fs.existsSync(p)) { t.skip('no vibe-sentinel-installer checkout beside this repo'); return; }
  const doc = JSON.parse(fs.readFileSync(p, 'utf8'));
  const ids = S.requiredScopes(doc, ['core', 'keys', 'mesh'], 'tunnel').map((s) => s.id);
  for (const id of ['dns', 'tunnel', 'access', 'waf', 'settings']) assert.ok(ids.includes(id), id);
});
