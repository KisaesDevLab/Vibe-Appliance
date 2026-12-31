// tests/routing/tunnel-client-address.test.js
//
// routing.tunnelClientAddress: behind the Cloudflare Tunnel, Caddy replaced
// X-Forwarded-For with the connector's address, so Vibe 1099 saw every visitor
// as 172.18.0.x. An app that opts in keeps the list Cloudflare wrote, from
// vibe_net only, and never from the network's gateway (docker's port proxy) or
// when vibe_net could not be read. Every other app's vhost stays as it was.
//
// Rendered with the REAL embedded python, template and shipped manifests.

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const REPO = path.resolve(__dirname, '..', '..');
const MANIFESTS = path.join(REPO, 'console', 'manifests');
const NET = { VIBE_NET_SUBNETS: '172.18.0.0/16', VIBE_NET_GATEWAYS: '172.18.0.1' };

function extractPyeof(scriptPath, marker) {
  const src = fs.readFileSync(scriptPath, 'utf8');
  const re = /<<'PYEOF'[^\n]*\n([\s\S]*?)\nPYEOF/g;
  let m;
  while ((m = re.exec(src)) !== null) if (m[1].includes(marker)) return m[1];
  throw new Error(`no PYEOF block containing ${marker}`);
}

function render({ tunnel = true, net = NET, routing = 'subdomain-per-app' } = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-tunnel-ip-'));
  const py = extractPyeof(path.join(REPO, 'lib', 'render-caddyfile.sh'), 'render_domain_app_vhost')
    .replace(/"\/opt\/vibe\/env\/appliance\.env"/, 'os.environ["TEST_APPLIANCE_ENV"]');
  const file = (name, text) => { const p = path.join(dir, name); fs.writeFileSync(p, text); return p; };
  const apps = {};
  for (const f of fs.readdirSync(MANIFESTS)) {
    if (!f.endsWith('.json')) continue;
    const m = JSON.parse(fs.readFileSync(path.join(MANIFESTS, f), 'utf8'));
    if ((m.routing || {}).default_upstream) apps[f.slice(0, -5)] = { enabled: true, status: 'running' };
  }
  const out = path.join(dir, 'Caddyfile');
  const env = { ...process.env, PYTHONPATH: path.join(REPO, 'lib'), ...net };
  env.TEST_APPLIANCE_ENV = file('appliance.env', `CLOUDFLARE_TUNNEL_ENABLED=${tunnel}\nDOMAIN_ROUTING_MODE=${routing}\n`);
  const state = file('state.json', JSON.stringify({
    schemaVersion: 1, apps, config: { mode: 'domain', domain: 'firm.com', email: 'a@firm.com', tunnel_subdomain: 'vibe' },
  }));
  const r = spawnSync('python3', [file('render.py', py), path.join(REPO, 'caddy', 'Caddyfile.tmpl'),
    path.join(REPO, 'caddy', 'snippets'), MANIFESTS, state, out], { env, encoding: 'utf8' });
  assert.equal(r.status, 0, r.stderr);
  return { caddy: fs.readFileSync(out, 'utf8').replace(/\r\n/g, '\n'), stderr: r.stderr };
}

function siteBlock(caddy, host) {
  const start = caddy.indexOf(`\n${host} {\n`);
  assert.notEqual(start, -1, `no site block for ${host}`);
  return caddy.slice(start, caddy.indexOf('\n}\n', start));
}
const count = (s, needle) => s.split(needle).length - 1;

for (const routing of ['subdomain-per-app', 'single-host']) {
  test(`${routing}: every Vibe 1099 upstream keeps the tunnel's X-Forwarded-For, and only Vibe 1099's`, () => {
    const { caddy } = render({ routing });
    const site = siteBlock(caddy, '1099.firm.com');
    assert.equal(count(site, 'reverse_proxy vibe1099-'), 3, site);
    assert.equal(count(site, 'trusted_proxies 172.18.0.0/16\n'), 3, site);
    assert.equal(count(caddy, 'trusted_proxies'), 3, 'another app was given the tunnel address list');
    // Caddy would keep a visitor's own X-Forwarded-Host too; the SSO engine reads it.
    assert.match(site, /\n {4}request_header -X-Forwarded-Host\n/);
    assert.match(site, /\n {4}request_header -X-Forwarded-Proto\n/);
    assert.match(site, /@docker_gateway remote_ip 172\.18\.0\.1\n {4}request_header @docker_gateway -X-Forwarded-For\n/);
  });
}

test('tunnel off: nothing is trusted', () => {
  const { caddy } = render({ tunnel: false });
  assert.doesNotMatch(caddy, /trusted_proxies|docker_gateway/);
  assert.match(siteBlock(caddy, '1099.firm.com'), /\n {8}reverse_proxy vibe1099-app:8210\n/);
});

test('vibe_net or its gateway unknown: nothing is trusted, and the render says so', () => {
  const { caddy, stderr } = render({ net: { VIBE_NET_SUBNETS: '172.18.0.0/16', VIBE_NET_GATEWAYS: '' } });
  assert.doesNotMatch(caddy, /trusted_proxies|docker_gateway/);
  assert.match(stderr, /WARNING: could not read vibe_net's subnet and gateway/);
});

test('emergency ports: every frontend drops the client\'s own X-Forwarded-For', () => {
  // `option forwardfor` only adds a header; the client's stayed in front of it,
  // and Vibe 1099 (two trusted hops) took it as the visitor's address.
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-haproxy-ip-'));
  const pyFile = path.join(dir, 'haproxy.py');
  fs.writeFileSync(pyFile, extractPyeof(path.join(REPO, 'lib', 'render-haproxy.sh'), 'frontend fe_'));
  const state = path.join(dir, 'state.json');
  fs.writeFileSync(state, JSON.stringify({ schemaVersion: 1, config: { mode: 'lan' }, apps: { 'vibe-1099': { enabled: true, status: 'running' } } }));
  const out = path.join(dir, 'haproxy.cfg');
  const r = spawnSync('python3', [pyFile, MANIFESTS, state, out], { encoding: 'utf8' });
  assert.equal(r.status, 0, r.stderr);
  const cfg = fs.readFileSync(out, 'utf8');
  assert.match(cfg, /\n {2}option forwardfor\n/);
  const frontends = cfg.split(/\n(?=frontend )/).filter((b) => b.startsWith('frontend fe_')).map((b) => b.split('\nbackend ')[0]);
  assert.ok(frontends.some((b) => b.startsWith('frontend fe_vibe')), cfg);
  for (const b of frontends) assert.match(b, /\n {2}http-request del-header X-Forwarded-For\n/, b);
});
