// tests/enable/link-base-url.test.js
//
// The setting a path-mounted app builds its emailed links from must carry the
// path prefix. With the bare origin, a password-reset link opened the console
// on a single-address install. Rendered for real by lib/enable-app.sh.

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

// Render <slug>.env for real; returns it as a { KEY: value } map.
function render(slug, { config, applianceEnv = '' }) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-link-render-'));
  try {
    fs.mkdirSync(path.join(dir, 'env'));
    fs.mkdirSync(path.join(dir, 'logs'));
    fs.writeFileSync(path.join(dir, 'state.json'), JSON.stringify({ config, apps: {} }));
    fs.writeFileSync(path.join(dir, 'env', 'shared.env'), SHARED);
    fs.writeFileSync(path.join(dir, 'env', 'appliance.env'), applianceEnv);
    const src = path.join(dir, 'env', `${slug}.env`);
    const out = path.join(dir, 'out.env');
    execFileSync('bash', ['-c', `
set -euo pipefail
export APPLIANCE_DIR="${fwd(REPO)}" VIBE_DIR="$1" VIBE_ENV_DIR="$1/env" VIBE_STATE_FILE="$1/state.json"
export VIBE_LOG_DIR="$1/logs" VIBE_LOG_FILE="$1/logs/test.log"
cd "$APPLIANCE_DIR"
. lib/log.sh; . lib/state.sh; . lib/enable-app.sh
set -a; . "$VIBE_ENV_DIR/shared.env"; set +a
RENDER_CHECK_ONLY=1 _render_app_env ${slug} console/manifests/${slug}.json \\
  env-templates/per-app/${slug}.env.tmpl "$2" "$3" >/dev/null 2>&1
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
const PER_APP = 'DOMAIN_ROUTING_MODE=subdomain-per-app\n';

for (const [slug, key, prefix, sub] of [
  ['vibe-tb', 'APP_BASE_URL', 'tb', 'tb'],
  ['vibe-payroll', 'PUBLIC_URL', 'time', 'time'],
  ['vibe-mybooks', 'PUBLIC_URL', 'mybooks', 'mybooks'],
]) {
  test(`${slug}: ${key} is the address staff open, in every layout`, () => {
    assert.equal(render(slug, { config: DOMAIN })[key], `https://vibe.firm.com/${prefix}`);
    assert.equal(render(slug, { config: DOMAIN, applianceEnv: PER_APP })[key], `https://${sub}.firm.com`);
    assert.equal(render(slug, { config: { mode: 'lan', host_ip: '10.0.0.5' } })[key], `http://10.0.0.5/${prefix}`);
  });
}

test('the CORS origin stays a bare origin', () => {
  for (const slug of ['vibe-tb', 'vibe-payroll']) {
    assert.equal(render(slug, { config: DOMAIN }).ALLOWED_ORIGIN, 'https://vibe.firm.com');
  }
});
