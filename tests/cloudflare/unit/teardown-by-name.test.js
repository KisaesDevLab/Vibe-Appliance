// tests/cloudflare/unit/teardown-by-name.test.js — infra/cloudflared-down.sh
// on a box that no longer knows its tunnel's id and finds one by name. Two
// appliances in one Cloudflare account can both use the default name: a tunnel
// that serves other hostnames must not be deleted. Also: the API token never
// appears in a command's arguments, which every user on the box can read.

'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const REPO = path.resolve(__dirname, '..', '..', '..');
const fwd = (p) => p.replace(/\\/g, '/');

const CURL = `#!/bin/bash
args="$*"; [[ "$args" == *"-H @-"* ]] && auth="$(cat)"
echo "$args" >> "$CALLS"; echo "\${auth:-none}" >> "$CALLS.auth"
case "$args" in
  *"-X DELETE"*) echo '{"success":true,"result":{}}';;
  */configurations*) printf '%s' "$CONFIG";;
  */cfd_tunnel*name=*) echo '{"success":true,"result":[{"id":"11111111-2222-3333-4444-555555555555","name":"vibe-appliance","deleted_at":null}],"result_info":{"total_pages":1}}';;
  *) echo '{"success":true,"result":[],"result_info":{"total_pages":1}}';;
esac
`;

function teardown(config) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-cfdown-'));
  for (const d of ['bin', 'env', 'logs', 'data/caddy']) fs.mkdirSync(path.join(dir, d), { recursive: true });
  fs.writeFileSync(path.join(dir, 'bin', 'curl'), CURL, { mode: 0o755 });
  fs.writeFileSync(path.join(dir, 'bin', 'docker'), '#!/bin/bash\nexit 0\n', { mode: 0o755 });
  fs.writeFileSync(path.join(dir, 'env', 'shared.env'), 'TUNNEL_TOKEN=x\n');
  fs.writeFileSync(path.join(dir, 'env', 'appliance.env'), 'CLOUDFLARE_TUNNEL_API_TOKEN=cf-secret-token\nCLOUDFLARE_ACCOUNT_ID=acc\nCLOUDFLARE_ZONE_ID=zone\nCLOUDFLARE_TUNNEL_ENABLED=true\n');
  fs.writeFileSync(path.join(dir, 'state.json'), JSON.stringify({ config: { mode: 'domain', domain: 'firm.test' }, apps: {} }));
  const calls = path.join(dir, 'calls'); fs.writeFileSync(calls, '');
  const r = spawnSync('bash', [fwd(path.join(REPO, 'infra', 'cloudflared-down.sh'))], {
    encoding: 'utf8', timeout: 60_000,
    env: { ...process.env, PATH: `${path.join(dir, 'bin')}${path.delimiter}${process.env.PATH}`, VIBE_DIR: fwd(dir), APPLIANCE_DIR: fwd(REPO), CALLS: fwd(calls), CONFIG: config, NO_COLOR: '1' },
  });
  return { status: r.status, out: r.stdout + r.stderr, calls: fs.readFileSync(calls, 'utf8'), auth: fs.readFileSync(calls + '.auth', 'utf8') };
}
const ingress = (host) => JSON.stringify({ success: true, result: { config: { ingress: [{ hostname: host, service: 'http://caddy:80' }, { service: 'http_status:404' }] } } });

test('another appliance\'s tunnel with the same name is left alone', () => {
  const r = teardown(ingress('vibe.other-firm.test'));
  assert.doesNotMatch(r.calls, /-X DELETE/);
  assert.match(r.out, /NOT deleted/);
  assert.match(r.out, /vibe\.other-firm\.test/);
  assert.equal(r.status, 1);
});

test('a tunnel whose hostnames cannot be read is left alone', () => {
  const r = teardown('');
  assert.doesNotMatch(r.calls, /-X DELETE/);
  assert.match(r.out, /NOT deleted/);
});

test('this box\'s own tunnel is deleted, with the token on stdin only', () => {
  const r = teardown(ingress('vibe.firm.test'));
  assert.match(r.calls, /-X DELETE.*cfd_tunnel\/11111111/, r.out);
  assert.doesNotMatch(r.calls, /cf-secret-token/);
  assert.match(r.auth, /Authorization: Bearer cf-secret-token/);
});

test('no script passes a secret to curl or tailscale as an argument', () => {
  for (const f of ['infra/cloudflared-up.sh', 'infra/cloudflared-down.sh', 'infra/tailscale-up.sh']) {
    const src = fs.readFileSync(path.join(REPO, f), 'utf8');
    assert.doesNotMatch(src, /-H "Authorization: Bearer \$/, f);
    assert.doesNotMatch(src, /--authkey="?\$/, f);
  }
});
