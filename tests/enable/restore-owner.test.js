// tests/enable/restore-owner.test.js
//
// update.sh::_pg_restore_for_app drops and recreates an app's database. The
// bug this pins: it recreated it with no owner and the default right of every
// role to connect, so until the next enable the app's own role could not
// create a table (the next update's migrations failed) and other apps' roles
// could connect. `docker` is a shell function here, so this needs no Postgres.

'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const zlib = require('node:zlib');
const { spawnSync } = require('node:child_process');

const REPO = path.resolve(__dirname, '..', '..');
const fwd = (p) => p.replace(/\\/g, '/');

// `roles` exist in Postgres; a statement matching `failOn` fails.
function restore(database, roles, failOn = 'NEVER') {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-restore-'));
  try {
    fs.writeFileSync(path.join(dir, 'm.json'), JSON.stringify({ slug: 'vibe-x', database }));
    fs.writeFileSync(path.join(dir, 'd.sql.gz'), zlib.gzipSync('SELECT 1;\n'));
    const r = spawnSync('bash', ['-c', `
set -uo pipefail
D="${fwd(dir)}"; APPLIANCE_DIR=/x; POSTGRES_PASSWORD=pw; VIBE_LOG_FILE="$D/log"
log_warn() { printf 'WARN %s\\n' "$*"; }
db_fix_search_path() { :; }
eval "$(sed -n '/^_manifest_field() {/,/^}/p; /^_pg_restore_for_app() {/,/^}/p' "${fwd(path.join(REPO, 'update.sh'))}")"
docker() {
  local all="$*"
  case "$all" in
    *"FROM pg_roles"*) for r in ${roles.join(' ')}; do [[ "$all" == *"'$r'"* ]] && echo 1; done; return 0 ;;
    *" -c "*) printf '%s\\n' "\${all#* -d postgres }" >>"$D/sql" ;;
    *) printf 'LOAD ' >>"$D/sql"; cat >>"$D/sql" ;;
  esac
  [[ "$all" != *"${failOn}"* ]]
}
_pg_restore_for_app vibe-x vibe_x "$D/d.sql.gz" "$D/m.json"`], { encoding: 'utf8' });
    const sql = path.join(dir, 'sql');
    return { code: r.status, out: r.stdout, err: r.stderr, sql: fs.existsSync(sql) ? fs.readFileSync(sql, 'utf8').trim().split('\n') : [] };
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

test('the app\'s role owns the restored database, and PUBLIC may not connect', () => {
  const r = restore({ name: 'vibe_x', user: 'vibex' }, ['vibex']);
  assert.equal(r.code, 0, r.err);
  assert.deepEqual(r.sql, [
    '-c DROP DATABASE IF EXISTS "vibe_x" WITH (FORCE);',
    '-c CREATE DATABASE "vibe_x" OWNER "vibex" TEMPLATE template0;',
    '-c GRANT CONNECT ON DATABASE "vibe_x" TO "vibex"; -c REVOKE CONNECT ON DATABASE "vibe_x" FROM PUBLIC;',
    'LOAD SELECT 1;',
  ]);
});

test('a restricted second role (database.appUser) can still connect', () => {
  const r = restore({ name: 'vibe_x', user: 'vibex', appUser: 'vibex_app' }, ['vibex', 'vibex_app']);
  assert.equal(r.code, 0, r.err);
  assert.match(r.sql[1], /OWNER "vibex" TEMPLATE template0;$/);
  assert.match(r.sql[2], /TO "vibex", "vibex_app";/);
});

test('a missing role never stops a restore after the drop: it warns and says what to run', () => {
  const r = restore({ name: 'vibe_x', user: 'vibex' }, []);
  assert.equal(r.code, 0, r.err);
  assert.equal(r.sql[1], '-c CREATE DATABASE "vibe_x" TEMPLATE template0;');
  assert.match(r.out, /WARN .*enable-app\.sh vibe-x/);
  assert.equal(r.sql.at(-1), 'LOAD SELECT 1;');
});

test('a failure at any statement is reported, and nothing is loaded after it', () => {
  for (const failOn of ['DROP DATABASE', 'CREATE DATABASE', 'REVOKE CONNECT']) {
    const r = restore({ name: 'vibe_x', user: 'vibex' }, ['vibex'], failOn);
    assert.notEqual(r.code, 0, failOn);
    assert.ok(!r.sql.some((l) => l.startsWith('LOAD')), failOn);
  }
});
