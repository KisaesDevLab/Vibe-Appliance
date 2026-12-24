// tests/enable/app-db-role.test.js
//
// manifest database.appUser: a second Postgres role that owns nothing, for an
// app whose server must not be able to lift its own restrictions. Pins that
// the two passwords are never mixed up when an env file is read back, and the
// SQL that creates the role. `docker` is replaced by a shell function, so this
// needs no Postgres.

'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const REPO = path.resolve(__dirname, '..', '..');
const fwd = (p) => p.replace(/\\/g, '/');
const LIB = fwd(path.join(REPO, 'lib', 'enable-app.sh'));

function run(script, files = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-approle-'));
  try {
    for (const [name, text] of Object.entries(files)) fs.writeFileSync(path.join(dir, name), text);
    const r = spawnSync('bash', ['-c', `set -uo pipefail\nD="${fwd(dir)}"\n. "${LIB}"\nVIBE_LOG_FILE="$D/log"\n${script}`], { encoding: 'utf8' });
    const sql = path.join(dir, 'sql');
    return { code: r.status, out: r.stdout.trim(), err: r.stderr, sql: fs.existsSync(sql) ? fs.readFileSync(sql, 'utf8') : '' };
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

const BOTH = [
  'APP_DATABASE_URL=postgresql://vibeqms_app:apppass@postgres:5432/vibe_qms',
  'DATABASE_URL=postgresql://vibeqms:ownerpass@postgres:5432/vibe_qms',
  '',
].join('\n');

test('each password is read back from its own URL, whatever the order', () => {
  assert.equal(run('_extract_db_password "$D/e"', { e: BOTH }).out, 'ownerpass');
  assert.equal(run('_extract_app_db_password "$D/e"', { e: BOTH }).out, 'apppass');
});

test('the restricted URL alone never counts as the owner password', () => {
  assert.equal(run('_extract_db_password "$D/e"', { e: BOTH.split('\n')[0] + '\n' }).out, '');
});

test('no restricted URL, or a blank one, prints nothing', () => {
  assert.equal(run('_extract_app_db_password "$D/e"', { e: 'DATABASE_URL=postgresql://a:b@postgres:5432/c\nAPP_DATABASE_URL=\n' }).out, '');
});

// Records argv and stdin. The role lookup answers with $EXISTS.
const DB_LIB = fwd(path.join(REPO, 'lib', 'db-bootstrap.sh'));
const LOG_LIB = fwd(path.join(REPO, 'lib', 'log.sh'));
// enable-app.sh loads these two itself only when it is run, not when sourced.
const FAKE = `
. "${LOG_LIB}"
. "${DB_LIB}"
VIBE_LOG_FILE="$D/log"
POSTGRES_USER=postgres; POSTGRES_PASSWORD=super
docker() {
  printf '%s\\n' "ARGV $*" >>"$D/sql"
  case "$*" in *"-f -"*) cat >>"$D/sql" ;; esac
  case "$*" in *"FROM pg_roles"*) printf '%s' "$EXISTS" ;; esac
}`;

for (const [exists, verb] of [['', 'CREATE'], ['1', 'ALTER']]) {
  test(`role ${exists ? 'present' : 'absent'}: ${verb} with no powers, apart from the owner, able to connect`, () => {
    const r = run(`${FAKE}\nEXISTS="${exists}"\ndb_bootstrap_app_role vibe-qms vibe_qms vibeqms vibeqms_app s3cret >/dev/null`);
    assert.equal(r.code, 0, r.err);
    assert.match(r.sql, new RegExp(`${verb} ROLE "vibeqms_app" WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD 's3cret'`));
    assert.match(r.sql, /REVOKE "vibeqms" FROM "vibeqms_app"/);
    assert.match(r.sql, /GRANT CONNECT ON DATABASE "vibe_qms" TO "vibeqms_app"/);
    for (const line of r.sql.split('\n').filter((l) => l.startsWith('ARGV'))) {
      assert.ok(!line.includes('s3cret'), 'the password must travel on stdin, never argv');
    }
  });
}

test('the owner or the superuser is refused as appUser, before any SQL', () => {
  for (const bad of ['vibeqms', 'postgres']) {
    const r = run(`${FAKE}\nEXISTS=1\n( db_bootstrap_app_role vibe-qms vibe_qms vibeqms ${bad} s3cret ) 2>&1`);
    assert.notEqual(r.code, 0);
    assert.match(r.out + r.err, /must be a role of its own/);
    assert.equal(r.sql, '');
  }
});

test('a failed grant stops the enable', () => {
  const r = run(`${FAKE}\nEXISTS=1
eval "$(declare -f docker | sed '1s/docker/_fake/')"
docker() { case "$*" in *"GRANT CONNECT"*) return 1 ;; esac; _fake "$@"; }
( db_bootstrap_app_role vibe-qms vibe_qms vibeqms vibeqms_app s3cret ) 2>&1`);
  assert.notEqual(r.code, 0);
  assert.match(r.out + r.err, /Could not let postgres role 'vibeqms_app' connect/);
});

// The real renderer, on a made-up app, so nothing here depends on a shipped manifest.
function render(database, existing) {
  const r = run(`
mkdir -p "$D/env" "$D/logs" "$D/manifests"
mv "$D/shared.env" "$D/env/"; mv "$D/vibe-x.json" "$D/manifests/"; : >"$D/env/appliance.env"
export APPLIANCE_DIR="${fwd(REPO)}" VIBE_DIR="$D" VIBE_ENV_DIR="$D/env" VIBE_STATE_FILE="$D/state.json"
export VIBE_LOG_DIR="$D/logs" VIBE_LOG_FILE="$D/logs/t.log"
cd "$APPLIANCE_DIR"; . lib/log.sh; . lib/state.sh
set -a; . "$D/env/shared.env"; set +a
RENDER_CHECK_ONLY=1 _render_app_env vibe-x "$D/manifests/vibe-x.json" "$D/x.tmpl" "$D/out.env" "$D/old.env" >/dev/null 2>"$D/err" || { cat "$D/err" >&2; exit 1; }
cat "$D/out.env"`, {
    'shared.env': 'POSTGRES_PASSWORD=pg\nREDIS_PASSWORD=rd\nJWT_SECRET=jwt\nENCRYPTION_KEY=k\n',
    'state.json': JSON.stringify({ config: { mode: 'domain', domain: 'firm.example' }, apps: {} }),
    'vibe-x.json': JSON.stringify({ slug: 'vibe-x', subdomain: 'x', database, env: {} }),
    'x.tmpl': `DATABASE_URL=@DATABASE_URL@\nAPP_DATABASE_URL=@APP_DATABASE_URL@\n`,
    ...(existing ? { 'old.env': existing } : {}),
  });
  assert.equal(r.code, 0, r.err);
  return Object.fromEntries(r.out.split(/\r?\n/).filter((l) => /^[A-Z_]+=/.test(l)).map((l) => [l.slice(0, l.indexOf('=')), l.slice(l.indexOf('=') + 1)]));
}
const DB = { name: 'vibe_x', user: 'vibex', appUser: 'vibex_app' };

test('a first render gives each role its own password; a second keeps both', () => {
  const one = render(DB);
  const re = (role) => new RegExp(`^postgresql://${role}:([0-9a-f]{64})@postgres:5432/vibe_x$`);
  const owner = re('vibex').exec(one.DATABASE_URL);
  const app = re('vibex_app').exec(one.APP_DATABASE_URL);
  assert.ok(owner && app, JSON.stringify(Object.keys(one)));
  assert.notEqual(owner[1], app[1]);
  const two = render(DB, `DATABASE_URL=${one.DATABASE_URL}\nAPP_DATABASE_URL=${one.APP_DATABASE_URL}\n`);
  assert.deepEqual(two, one);
});

test('an app that gains appUser later keeps its owner password', () => {
  const env = render(DB, `DATABASE_URL=postgresql://vibex:keepme@postgres:5432/vibe_x\n`);
  assert.match(env.DATABASE_URL, /:keepme@/);
  assert.match(env.APP_DATABASE_URL, /^postgresql:\/\/vibex_app:[0-9a-f]{64}@/);
});

test('without appUser the marker renders blank', () => {
  assert.equal(render({ name: 'vibe_x', user: 'vibex' }).APP_DATABASE_URL, '');
});
