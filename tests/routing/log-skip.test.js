// tests/routing/log-skip.test.js
//
// routing.logSkip.paths: requests that no log may tie to a visitor (vibe-qms
// lets staff report a concern without being identified). Two loggers see a
// request. The access log is told to skip the path. Caddy's handler-error
// line (a 502 while the app restarts) ignores that, so those lines of that
// vhost go to a logger that drops the address, the headers and the path.
//
// Rendered with the REAL embedded python and template. An app that does not
// declare the setting must render exactly as before.

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { execFileSync } = require('node:child_process');

const REPO = path.resolve(__dirname, '..', '..');

function renderer() {
  const src = fs.readFileSync(path.join(REPO, 'lib', 'render-caddyfile.sh'), 'utf8');
  const re = /<<'PYEOF'[^\n]*\n([\s\S]*?)\nPYEOF/g;
  let m;
  while ((m = re.exec(src)) !== null) if (m[1].includes('render_domain_app_vhost')) return m[1];
  throw new Error('renderer not found');
}

const app = (slug, port, routing = {}) => ({
  slug, displayName: slug, subdomain: slug.replace('vibe-', ''),
  image: { server: `example/${slug}`, defaultTag: 'latest' },
  routing: { default_upstream: `${slug}:${port}`, ...routing },
});

function render(manifests, { env = 'CLOUDFLARE_TUNNEL_ENABLED=true\nDOMAIN_ROUTING_MODE=subdomain-per-app\n',
  config = { mode: 'domain', domain: 'firm.com', email: 'a@firm.com', tunnel_subdomain: 'vibe' } } = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-logskip-'));
  const apps = {};
  fs.mkdirSync(path.join(dir, 'manifests'));
  for (const m of manifests) {
    fs.writeFileSync(path.join(dir, 'manifests', `${m.slug}.json`), JSON.stringify(m));
    apps[m.slug] = { enabled: true, status: 'running' };
  }
  fs.writeFileSync(path.join(dir, 'render.py'),
    renderer().replace(/"\/opt\/vibe\/env\/appliance\.env"/, 'os.environ["TEST_APPLIANCE_ENV"]'));
  fs.writeFileSync(path.join(dir, 'appliance.env'), env);
  fs.writeFileSync(path.join(dir, 'state.json'), JSON.stringify({ schemaVersion: 1, config, apps }));
  const out = path.join(dir, 'Caddyfile');
  execFileSync('python3', [path.join(dir, 'render.py'), path.join(REPO, 'caddy', 'Caddyfile.tmpl'),
    path.join(REPO, 'caddy', 'snippets'), path.join(dir, 'manifests'), path.join(dir, 'state.json'), out], {
    env: { ...process.env, TEST_APPLIANCE_ENV: path.join(dir, 'appliance.env'), PYTHONPATH: path.join(REPO, 'lib') },
    stdio: ['ignore', 'ignore', 'inherit'],
  });
  return fs.readFileSync(out, 'utf8').replace(/\r\n/g, '\n');
}
const block = (caddy, start) => {
  const at = caddy.indexOf(start);
  assert.notEqual(at, -1, `no ${start.trim()}`);
  return caddy.slice(at, caddy.indexOf(`\n${/^\n?(\s*)/.exec(start)[1]}}\n`, at));
};
const quiet = app('vibe-quiet', 8250, { logSkip: { paths: ['/api/concerns', '/api/concerns/*'] } });

test('the access log skips the paths, on that app only', () => {
  const caddy = render([app('vibe-plain', 80), quiet]);
  assert.match(block(caddy, '\nquiet.firm.com {'), /log_skip \/api\/concerns\n\s*log_skip \/api\/concerns\/\*/);
  assert.doesNotMatch(block(caddy, '\nplain.firm.com {'), /log_skip|private_/);
});

test('handler errors of that app leave the default log for one with no visitor in it', () => {
  const caddy = render([app('vibe-plain', 80), quiet]);
  const name = 'http.log.error.private_vibe_quiet';
  assert.match(block(caddy, '\nquiet.firm.com {'), /log private_vibe_quiet \{/);
  assert.ok(block(caddy, '\n\tlog {').includes(`exclude ${name}\n`));
  const errors = block(caddy, '\n\tlog private_errors {');
  assert.ok(errors.includes(`include ${name}\n`));
  for (const f of ['remote_ip', 'remote_port', 'client_ip', 'headers', 'uri', 'tls'])
    assert.match(errors, new RegExp(`request>${f} delete`));
});

test('without the setting nothing is added', () => {
  assert.doesNotMatch(render([app('vibe-plain', 80)]), /log_skip|private_|exclude/);
});

test('path-mounted modes share one log, so the setting is not applied there', () => {
  const caddy = render([quiet], { config: { mode: 'lan', host_ip: '192.168.1.50' }, env: 'CLOUDFLARE_TUNNEL_ENABLED=false\n' });
  assert.doesNotMatch(caddy, /log_skip|private_/);
});

test('a path that could break out of the line is dropped', () => {
  const bad = app('vibe-bad', 80, { logSkip: { paths: ['/a b', '/a\n}', '/ok'] } });
  const site = block(render([bad]), '\nbad.firm.com {');
  assert.deepEqual(site.match(/log_skip .*/g), ['log_skip /ok']);
});
