// tests/console/identity-sentinel.test.js — single sign-on for Vibe Sentinel.
//
// Sentinel is installed by vibe-sentinel-installer into its own compose
// project; its sign-on settings live in /etc/vibe-sentinel/.env and only the
// installer's modules/core/apply-identity.sh can re-merge its compose and
// recreate its API. lib/identity.sh reaches all of that through a few
// accessors keyed on the manifest's runtime. These tests source the real
// script against the real manifests, with a fixture /etc/vibe-sentinel and a
// stand-in apply-identity.sh that records how it was called.

'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { execFileSync } = require('node:child_process');

const REPO = path.resolve(__dirname, '..', '..');
const SCRIPT = path.join(REPO, 'lib', 'identity.sh');
const posix = (p) => p.replace(/\\/g, '/');

const SENTINEL_ENV = [
  'DOMAIN=firm.example',
  'VIBE_AUTH_URL=https://apps.firm.example',
  'VIBE_AUTH_MODE=',
  'VIBE_OIDC_ISSUER=',
  'VIBE_OIDC_CLIENT_ID=',
  'VIBE_OIDC_CLIENT_SECRET=',
  'VIBE_OIDC_PUBLIC_URL=https://sentinel.firm.example',
  'VIBE_OIDC_INTERNAL_BASE=',
  'SMTP_HOST=smtp.example',
  '',
].join('\n');

function fixture({ installed = true } = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-id-sentinel-'));
  const etc = path.join(dir, 'etc');
  const env = path.join(dir, 'env');
  fs.mkdirSync(etc); fs.mkdirSync(env);
  fs.writeFileSync(path.join(etc, '.env'), SENTINEL_ENV);
  if (installed) fs.writeFileSync(path.join(etc, 'compose.yml'), 'services: {}\n');
  fs.writeFileSync(path.join(env, 'vibe-auth.env'),
    'VIBE_AUTH_APPLIANCE_ORIGIN=https://apps.firm.example\nVIBE_AUTH_APPLIANCE_MODE=domain:single-host\nVIBE_AUTH_BASE_PATH=/vibe-auth/\n');
  const apply = path.join(dir, 'apply-identity.sh');
  fs.writeFileSync(apply, [
    '#!/usr/bin/env bash',
    `if [ "\${1:-}" = "--container" ]; then echo cid-sentinel-api; exit 0; fi`,
    `echo "applied $(grep -c '^VIBE_OIDC_CLIENT_ID=.\\+' "${posix(etc)}/.env")" >> "${posix(dir)}/apply.calls"`,
    'echo "[  OK  ] applied"',
  ].join('\n') + '\n');
  fs.writeFileSync(path.join(dir, 'state.json'), JSON.stringify({ apps: { 'vibe-auth': { enabled: true } } }));
  return { dir, etc, env, apply };
}

function run(fx, snippet, { inContainer = false } = {}) {
  const script = `
set -euo pipefail
export VIBE_ENV_DIR="${posix(fx.env)}"
export APPLIANCE_DIR="${posix(REPO)}"
export VIBE_STATE_FILE="${posix(fx.dir)}/state.json"
export SENTINEL_ETC="${posix(fx.etc)}"
export SENTINEL_APPLY_IDENTITY="${posix(fx.apply)}"
export VIBE_LOG_FILE="${posix(fx.dir)}/vibe.log"
die() { echo "die: $*" >&2; exit 9; }
log_error() { echo "$*" >&2; }
log_warn() { echo "warn: $1" >&2; }
log_step() { :; }
log_info() { :; }
log_ok() { echo "ok: $1"; }
state_in_container() { ${inContainer ? 'return 0' : 'return 1'}; }
secrets_set_kv_per_app() { echo "appliance-env $*" >> "${posix(fx.dir)}/appliance.calls"; }
_extract_env_value() {
  local file="$1" key="$2"
  [[ -f "$file" ]] || return 0
  awk -F= -v k="$key" '$0 ~ /^[[:space:]]*#/ { next } $1 == k { sub(/^[^=]+=/, "", $0); print $0; exit }' "$file"
}
. "${posix(SCRIPT)}"
${snippet}
`;
  return execFileSync('bash', ['-c', script], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] }).trim();
}

const envOf = (fx) => fs.readFileSync(path.join(fx.etc, '.env'), 'utf8');

test('the runtime decides: sentinel-core is a Sentinel unit, vibe-tb is not', () => {
  const fx = fixture();
  assert.equal(run(fx, '_id_is_sentinel sentinel-core && echo yes || echo no'), 'yes');
  assert.equal(run(fx, '_id_is_sentinel vibe-tb && echo yes || echo no'), 'no');
  assert.equal(run(fx, '_id_env_file sentinel-core'), `${posix(fx.etc)}/.env`);
  assert.equal(run(fx, '_id_env_file vibe-tb'), `${posix(fx.env)}/vibe-tb.env`);
});

test("the re-synced manifest declares sign-on and needs an identity provider", () => {
  const m = JSON.parse(fs.readFileSync(path.join(REPO, 'console', 'manifests', 'sentinel-core.json'), 'utf8'));
  assert.equal(m.runtime, 'sentinel');
  assert.deepEqual(m.requires, ['identity']);
  assert.equal(m.sso.capable, true);
  assert.ok(!m.ownsInfra.includes('identity'), 'Sentinel no longer deploys its own Authentik');
});

test("Sentinel's base URL is the public address its installer rendered", () => {
  const fx = fixture();
  assert.equal(run(fx, '_id_product_base_url sentinel-core'), 'https://sentinel.firm.example');
});

test("the broker's block lands in Sentinel's .env; nothing else there changes", () => {
  const fx = fixture();
  run(fx, `_id_write_env_block sentinel-core '{"env":{"VIBE_OIDC_ISSUER":"https://apps.firm.example/auth/application/o/sentinel-core/","VIBE_OIDC_CLIENT_ID":"cid","VIBE_OIDC_CLIENT_SECRET":"sec=ret","VIBE_OIDC_NEW_KEY":"x"}}'`);
  const env = envOf(fx);
  assert.match(env, /^VIBE_OIDC_CLIENT_ID=cid$/m);
  assert.match(env, /^VIBE_OIDC_CLIENT_SECRET=sec=ret$/m, 'a value with "=" survives');
  assert.match(env, /^VIBE_OIDC_NEW_KEY=x$/m, 'a key the installer did not render is added');
  assert.match(env, /^DOMAIN=firm\.example$/m);
  assert.match(env, /^SMTP_HOST=smtp\.example$/m);
  assert.equal((env.match(/^VIBE_OIDC_CLIENT_ID=/mg) || []).length, 1, 'no duplicate keys');
  assert.ok(!fs.existsSync(path.join(fx.dir, 'appliance.calls')), "the appliance's own env files are not touched");
  if (process.platform !== 'win32') {
    assert.equal(fs.statSync(path.join(fx.etc, '.env')).mode & 0o777, 0o600);
  }
});

test("the broker's container-only address is left out: Sentinel is not on that network", () => {
  const fx = fixture();
  const block = `'{"env":{"VIBE_OIDC_CLIENT_ID":"cid","VIBE_OIDC_INTERNAL_BASE":"http://vibe-auth-authentik-server:9000"}}'`;
  run(fx, `_id_env_set sentinel-core VIBE_OIDC_INTERNAL_BASE http://old:9000; _id_write_env_block sentinel-core ${block}`);
  assert.match(envOf(fx), /^VIBE_OIDC_INTERNAL_BASE=$/m);
  run(fx, `_id_write_env_block vibe-tb ${block}`);
  assert.match(fs.readFileSync(path.join(fx.dir, 'appliance.calls'), 'utf8'), /VIBE_OIDC_INTERNAL_BASE http:\/\/vibe-auth-authentik-server:9000/);
});

test("only VIBE_AUTH_MODE and VIBE_OIDC_* may be written into Sentinel's .env", () => {
  const fx = fixture();
  assert.throws(() => run(fx, '_id_env_set sentinel-core SMTP_HOST evil.example'), /refusing to write SMTP_HOST/);
  assert.match(envOf(fx), /^SMTP_HOST=smtp\.example$/m);
  run(fx, '_id_env_set sentinel-core VIBE_AUTH_MODE both');
  assert.match(envOf(fx), /^VIBE_AUTH_MODE=both$/m);
});

test('applying goes through the installer, never the appliance compose', () => {
  const fx = fixture();
  run(fx, `_id_env_set sentinel-core VIBE_OIDC_CLIENT_ID cid; compose_files() { echo "COMPOSE $*" >&2; exit 7; }; _id_recreate sentinel-core`);
  assert.equal(fs.readFileSync(path.join(fx.dir, 'apply.calls'), 'utf8').trim(), 'applied 1');
});

test("the break-glass container is the installer's sentinel-api container", () => {
  const fx = fixture();
  assert.equal(run(fx, '_id_breakglass_container sentinel-core'), 'cid-sentinel-api');
});

test("disable clears the broker's block and keeps the rest", () => {
  const fx = fixture();
  run(fx, `_id_write_env_block sentinel-core '{"env":{"VIBE_OIDC_CLIENT_ID":"cid","VIBE_OIDC_CLIENT_SECRET":"s"}}'; _id_clear_env_block sentinel-core`);
  const env = envOf(fx);
  assert.doesNotMatch(env, /^VIBE_OIDC_CLIENT_ID=/m);
  assert.match(env, /^DOMAIN=firm\.example$/m);
  assert.match(env, /^SMTP_HOST=smtp\.example$/m);
});

test('in the console container a Sentinel action refuses before changing anything', () => {
  const fx = fixture();
  assert.throws(() => run(fx, '_id_sentinel_host_only sentinel-core', { inContainer: true }), /cannot run in the console container/);
  assert.equal(run(fx, '_id_sentinel_host_only sentinel-core && echo fine'), 'fine');
  assert.equal(run(fx, '_id_sentinel_host_only vibe-tb && echo fine', { inContainer: true }), 'fine');
});

test('register-all and friends include Sentinel on the host when installed, never in the container', () => {
  const fx = fixture();
  const list = (o) => run(fx, '_id_enabled_sso_slugs', o).split('\n').filter(Boolean);
  assert.ok(list().includes('sentinel-core'));
  assert.ok(!list({ inContainer: true }).includes('sentinel-core'));
  const absent = fixture({ installed: false });
  assert.ok(!run(absent, '_id_enabled_sso_slugs').split('\n').includes('sentinel-core'));
});

test('register: the broker gets Sentinel\'s own address, and the settings are applied', () => {
  const fx = fixture();
  const out = run(fx, `
_id_require_va() { :; }
_id_require_broker() { :; }
_id_require_named_host_broker() { :; }
_id_sentinel_auth_status() { printf '%s' '{"mode":"both","oidc":{"enabled":false}}'; }
_id_api() { echo "$2 $3" > "${posix(fx.dir)}/api.body"; printf '%s' '{"env":{"VIBE_OIDC_ISSUER":"https://apps.firm.example/auth/application/o/sentinel-core/","VIBE_OIDC_CLIENT_ID":"cid","VIBE_OIDC_CLIENT_SECRET":"s"}}'; }
_id_breakglass() { return 0; }
id_breakglass_status() { printf '%s' '{"ok":true,"state":"verified"}'; }
id_register sentinel-core 2>&1`);
  const body = fs.readFileSync(path.join(fx.dir, 'api.body'), 'utf8');
  assert.match(body, /^\/registrations /);
  const sent = JSON.parse(body.slice(body.indexOf('{')));
  assert.equal(sent.slug, 'sentinel-core');
  assert.equal(sent.baseUrl, 'https://sentinel.firm.example');
  assert.deepEqual(sent.redirectPaths, ['/auth/oidc/callback']);
  assert.match(envOf(fx), /^VIBE_OIDC_CLIENT_ID=cid$/m);
  assert.equal(fs.readFileSync(path.join(fx.dir, 'apply.calls'), 'utf8').trim(), 'applied 1');
  assert.match(out, /cannot reach Sentinel's API on its Docker network/);
  assert.match(out, /break-glass verified/);
});

test('register refuses when Sentinel is not installed here', () => {
  const fx = fixture();
  fs.rmSync(path.join(fx.etc, '.env'));
  assert.throws(() => run(fx, `_id_require_va() { :; }; id_register sentinel-core`), /is not enabled \(no env file/);
});

test("an appliance app's settings still go to its own env file", () => {
  // Regression: _id_env_set once called itself for every non-Sentinel app
  // and recursed until bash gave up.
  const fx = fixture();
  run(fx, '_id_env_set vibe-tb VIBE_OIDC_CLIENT_ID cid');
  assert.equal(fs.readFileSync(path.join(fx.dir, 'appliance.calls'), 'utf8').trim(), 'appliance-env vibe-tb VIBE_OIDC_CLIENT_ID cid');
  assert.doesNotMatch(envOf(fx), /^VIBE_OIDC_CLIENT_ID=cid$/m);
});

test('report-host stores the status where the console reads it, with no secret in it',
  { skip: process.platform === 'win32' ? 'state.sh needs fcntl' : false }, () => {
  const fx = fixture();
  run(fx, `_id_write_env_block sentinel-core '{"env":{"VIBE_OIDC_ISSUER":"https://apps.firm.example/auth/application/o/sentinel-core/","VIBE_OIDC_CLIENT_ID":"cid","VIBE_OIDC_CLIENT_SECRET":"top-secret-value"}}'`);
  run(fx, `
export VIBE_DIR="${posix(fx.dir)}"
. "${posix(path.join(REPO, 'lib', 'state.sh'))}"
state_in_container() { return 1; }
_id_va_healthy() { return 0; }
_id_sentinel_auth_status() { printf '%s' '{"mode":"both","oidc":{"enabled":true}}'; }
id_report_host sentinel-core >/dev/null`);
  const state = JSON.parse(fs.readFileSync(path.join(fx.dir, 'state.json'), 'utf8'));
  const fact = state.host_services['sso:sentinel-core'];
  assert.equal(fact.status, 'reported');
  const detail = JSON.parse(fact.detail);
  assert.equal(detail.slug, 'sentinel-core');
  assert.equal(detail.registered, true);
  assert.equal(detail.enabled, true);
  assert.doesNotMatch(fact.detail, /top-secret-value/);
  assert.equal(state.apps['vibe-auth'].enabled, true, 'the rest of state.json is kept');
});

// ----- Q-A9: register-all and rebase in the console container -------------

function queued(fx) {
  const q = path.join(fx.dir, 'host-actions', 'queue');
  return fs.existsSync(q) ? fs.readdirSync(q).map((f) => JSON.parse(fs.readFileSync(path.join(q, f), 'utf8'))) : [];
}
function hostState(fx, services) {
  fs.writeFileSync(path.join(fx.dir, 'state.json'), JSON.stringify({ apps: { 'vibe-auth': { enabled: true } }, host_services: services }));
}
const REGISTERED = { status: 'reported', detail: JSON.stringify({ slug: 'sentinel-core', registered: true }) };

test('in the container, Sentinel is registered on the host through a queued host action', () => {
  const fx = fixture();
  hostState(fx, { sentinel: { status: 'installed' } });
  run(fx, `VIBE_DIR="${posix(fx.dir)}"; _id_queue_sentinel_register 2>&1`, { inContainer: true });
  const q = queued(fx);
  assert.equal(q.length, 1);
  assert.equal(q[0].action, 'sentinel-identity');
  assert.equal(q[0].slug, 'sentinel-core');
  assert.deepEqual(q[0].args, { verb: 'register' });
  assert.match(q[0].id, /^[0-9]{10,16}-[a-f0-9]{8}$/, 'the id the runner and console accept');
  if (process.platform !== 'win32') {
    const f = fs.readdirSync(path.join(fx.dir, 'host-actions', 'queue'))[0];
    assert.equal(fs.statSync(path.join(fx.dir, 'host-actions', 'queue', f)).mode & 0o777, 0o600);
  }
});

test('nothing is queued when Sentinel is not installed, or on the host itself', () => {
  const fx = fixture();
  hostState(fx, { sentinel: { status: 'absent' } });
  run(fx, `VIBE_DIR="${posix(fx.dir)}"; _id_queue_sentinel_register`, { inContainer: true });
  assert.equal(queued(fx).length, 0);
  hostState(fx, { sentinel: { status: 'installed' } });
  run(fx, `VIBE_DIR="${posix(fx.dir)}"; _id_queue_sentinel_register`);
  assert.equal(queued(fx).length, 0, 'on the host, register-all includes Sentinel directly');
});

test('a rebase re-registers Sentinel only when the host reports it registered', () => {
  const fx = fixture();
  hostState(fx, { sentinel: { status: 'installed' } });
  run(fx, `VIBE_DIR="${posix(fx.dir)}"; _id_queue_sentinel_register registered`, { inContainer: true });
  assert.equal(queued(fx).length, 0);
  hostState(fx, { sentinel: { status: 'installed' }, 'sso:sentinel-core': REGISTERED });
  run(fx, `VIBE_DIR="${posix(fx.dir)}"; _id_queue_sentinel_register registered`, { inContainer: true });
  assert.equal(queued(fx).length, 1);
});

test('register-all and rebase call it; sync-idp-name leaves Sentinel alone', () => {
  const src = fs.readFileSync(SCRIPT, 'utf8');
  const body = (fn) => src.slice(src.indexOf(`${fn}() {`), src.indexOf('\n}\n', src.indexOf(`${fn}() {`)));
  assert.match(body('id_register_all'), /_id_queue_sentinel_register\s*$/m);
  assert.match(body('id_rebase'), /_id_queue_sentinel_register registered/);
  assert.match(body('id_sync_idp_name'), /_id_is_sentinel "\$slug" && continue/);
});

test("a password of an account Sentinel no longer has is dropped; any other answer keeps it", () => {
  const src = fs.readFileSync(path.join(__dirname, '..', '..', 'lib', 'identity.sh'), 'utf8').replace(/\r\n/g, '\n');
  const fn = src.match(/^_id_forget_lost_breakglass\(\) \{[\s\S]*?^\}$/m)[0];
  const dropped = (answer) => require('node:child_process').spawnSync('bash', ['-c', `
    VA_ENV="$BASH"; VA_SLUG=vibe-auth
    _id_breakglass_key() { echo K; }; _extract_env_value() { echo pw; }; log_warn() { :; }
    id_breakglass_status() { printf '%s' "$1x" >/dev/null; printf '%s\\n' "$ANSWER"; }
    secrets_set_kv_per_app() { echo "set $1 $2=[$3]"; }
    ${fn}
    _id_forget_lost_breakglass sentinel-core`], { encoding: 'utf8', env: { ...process.env, ANSWER: answer } }).stdout.trim();
  assert.equal(dropped('{"probed":true,"exists":false}'), 'set vibe-auth K=[]');
  assert.equal(dropped('{"probed":true,"exists":true}'), '');
  assert.equal(dropped('{"probed":false,"exists":null}'), '');
  assert.equal(dropped(''), '');
});
