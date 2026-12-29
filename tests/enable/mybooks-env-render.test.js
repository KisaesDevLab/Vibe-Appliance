// tests/enable/mybooks-env-render.test.js
//
// What lib/enable-app.sh::_render_app_env writes for Vibe MyBooks, rendered
// for real against a throwaway /opt/vibe.
//
// The bug this pins: the env template set PLAID_ENCRYPTION_KEY from the
// SHARED encryption key on every render. MyBooks wraps Plaid tokens,
// two-factor secrets and OAuth refresh tokens with that key. A firm moving
// an existing MyBooks database into the appliance sets the key the database
// was written with — and the next enable, bootstrap re-run or routing change
// put the shared key back, leaving every encrypted column unreadable, with
// no error until someone opened a bank feed.
//
// Also pinned: PUBLIC_URL (never rendered before, so emailed links pointed
// at http://localhost:5173) and EXPECT_WORKER (the overlay now runs the
// worker, so /health must wait for it).

'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { execFileSync } = require('node:child_process');

const REPO = path.resolve(__dirname, '..', '..');
const fwd = (p) => p.replace(/\\/g, '/');

const SHARED = 'POSTGRES_PASSWORD=pg\nREDIS_PASSWORD=rd\nJWT_SECRET=jwt\nENCRYPTION_KEY=the-shared-key\n';

// Render vibe-mybooks.env. `existing` is the env file already on disk (null
// for a first enable); returns the rendered file as a { KEY: value } map.
function render({ config, applianceEnv = '', existing = null }) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-mb-render-'));
  try {
    fs.mkdirSync(path.join(dir, 'env'));
    fs.mkdirSync(path.join(dir, 'logs'));
    fs.writeFileSync(path.join(dir, 'state.json'), JSON.stringify({ config, apps: {} }));
    fs.writeFileSync(path.join(dir, 'env', 'shared.env'), SHARED);
    fs.writeFileSync(path.join(dir, 'env', 'appliance.env'), applianceEnv);
    const src = path.join(dir, 'env', 'vibe-mybooks.env');
    if (existing != null) fs.writeFileSync(src, existing);
    const out = path.join(dir, 'out.env');
    execFileSync('bash', ['-c', `
set -euo pipefail
export APPLIANCE_DIR="${fwd(REPO)}" VIBE_DIR="$1" VIBE_ENV_DIR="$1/env" VIBE_STATE_FILE="$1/state.json"
export VIBE_LOG_DIR="$1/logs" VIBE_LOG_FILE="$1/logs/test.log"
cd "$APPLIANCE_DIR"
. lib/log.sh; . lib/state.sh; . lib/enable-app.sh
set -a; . "$VIBE_ENV_DIR/shared.env"; set +a
RENDER_CHECK_ONLY=1 _render_app_env vibe-mybooks console/manifests/vibe-mybooks.json \\
  env-templates/per-app/vibe-mybooks.env.tmpl "$2" "$3" >/dev/null 2>&1
`, '_', fwd(dir), fwd(out), fwd(src)], { encoding: 'utf8' });
    const text = fs.readFileSync(out, 'utf8').replace(/\r\n/g, '\n');
    assert.doesNotMatch(text, /@[A-Z_][A-Z_0-9]*@/, 'no unfilled markers');
    const rows = {};
    for (const line of text.split('\n')) {
      const m = /^([A-Z0-9_]+)=(.*)$/.exec(line);
      if (m) rows[m[1]] = m[2];
    }
    return rows;
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

const DOMAIN = { mode: 'domain', domain: 'firm.com' };

test('a first enable generates its own PLAID_ENCRYPTION_KEY', () => {
  const env = render({ config: DOMAIN });
  assert.match(env.PLAID_ENCRYPTION_KEY, /^[0-9a-f]{64}$/);
  assert.notEqual(env.PLAID_ENCRYPTION_KEY, 'the-shared-key');
});

test('an adopted PLAID_ENCRYPTION_KEY survives every re-render', () => {
  // The key a standalone install's database was written with, set by the
  // operator before the first enable.
  const adopted = 'a'.repeat(64);
  const env = render({ config: DOMAIN, existing: `PLAID_ENCRYPTION_KEY=${adopted}\n` });
  assert.equal(env.PLAID_ENCRYPTION_KEY, adopted, 'the shared key must not replace it');
});

test('an install from before this change keeps the value it already has', () => {
  // Older renders copied the shared key in. Its data is wrapped with that
  // value, so that value is what must be preserved — not a fresh one.
  const env = render({ config: DOMAIN, existing: 'PLAID_ENCRYPTION_KEY=the-shared-key\n' });
  assert.equal(env.PLAID_ENCRYPTION_KEY, 'the-shared-key');
});

test('PUBLIC_URL is the origin plus the path prefix in single-host routing', () => {
  const env = render({ config: DOMAIN });
  assert.equal(env.ALLOWED_ORIGIN, 'https://vibe.firm.com');
  assert.equal(env.PUBLIC_URL, 'https://vibe.firm.com/mybooks', 'MyBooks derives its base path and cookie Path from this');
  assert.equal(env.VITE_BASE_PATH, '/mybooks/');
});

test('PUBLIC_URL is the app\'s own host in subdomain-per-app routing', () => {
  const env = render({ config: DOMAIN, applianceEnv: 'DOMAIN_ROUTING_MODE=subdomain-per-app\n' });
  assert.equal(env.PUBLIC_URL, 'https://mybooks.firm.com');
  assert.equal(env.ALLOWED_ORIGIN, 'https://mybooks.firm.com');
  assert.equal(env.VITE_BASE_PATH, '/');
});

test('PUBLIC_URL follows an operator-chosen subdomain', () => {
  const env = render({
    config: DOMAIN,
    applianceEnv: 'DOMAIN_ROUTING_MODE=subdomain-per-app\n',
    existing: 'VIBE_APP_SUBDOMAIN=books\n',
  });
  assert.equal(env.PUBLIC_URL, 'https://books.firm.com');
});

test('PUBLIC_URL carries the path prefix on a LAN appliance', () => {
  const env = render({ config: { mode: 'lan', host_ip: '10.0.0.5' } });
  assert.equal(env.PUBLIC_URL, 'http://10.0.0.5/mybooks');
});

test('/health waits for the worker the overlay now runs', () => {
  const env = render({ config: DOMAIN });
  assert.equal(env.EXPECT_WORKER, 'true');
  const overlay = fs.readFileSync(path.join(REPO, 'apps', 'vibe-mybooks.yml'), 'utf8');
  assert.match(overlay, /^  vibe-mybooks-worker:\s*$/m, 'EXPECT_WORKER=true without a worker service would never report healthy');
});

test('the worker and the api mount the same /data tree, including its root', () => {
  // /data/.env.recovery, .sentinel and .host-id live at the root; with only
  // the two subdirectories mounted they were lost on every recreate.
  const overlay = fs.readFileSync(path.join(REPO, 'apps', 'vibe-mybooks.yml'), 'utf8');
  const block = (name) => {
    const start = overlay.indexOf(`\n  ${name}:\n`);
    assert.ok(start >= 0, `${name} is defined`);
    const rest = overlay.slice(start + 1);
    const next = rest.slice(3).search(/\n  [a-z][a-z0-9-]*:\n|\n[a-z]/);
    return next < 0 ? rest : rest.slice(0, next + 3);
  };
  const mounts = (name) => [...block(name).matchAll(/^\s+- (\/opt\/vibe\/data\/apps\/vibe-mybooks\/[a-z]+):(\/\S+)\s*$/gm)]
    .map((m) => `${m[1]}:${m[2]}`).sort();
  const want = [
    '/opt/vibe/data/apps/vibe-mybooks/backups:/data/backups',
    '/opt/vibe/data/apps/vibe-mybooks/data:/data',
    '/opt/vibe/data/apps/vibe-mybooks/uploads:/data/uploads',
  ];
  assert.deepEqual(mounts('vibe-mybooks-api'), want);
  assert.deepEqual(mounts('vibe-mybooks-worker'), want);
});

test('the api container check does not wait for the worker, which waits for it', () => {
  // It used /health, which needs the worker (EXPECT_WORKER=true), while the
  // worker starts only after the api is healthy: no enable could finish.
  const overlay = fs.readFileSync(path.join(REPO, 'apps', 'vibe-mybooks.yml'), 'utf8').replace(/\r\n/g, '\n');
  const service = (name) => overlay.split(`\n  ${name}:\n`)[1].split(/\n  [a-z]/)[0];
  assert.match(service('vibe-mybooks-worker'), /vibe-mybooks-api:\n\s+condition: service_healthy/);
  const probe = service('vibe-mybooks-api').match(/^\s+test: (.*)$/m)[1];
  assert.match(probe, /\/api\/v1\/ping/);
  assert.doesNotMatch(probe, /\/health/);
});
