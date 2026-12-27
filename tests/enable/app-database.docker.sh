#!/usr/bin/env bash
# tests/enable/app-database.docker.sh [repo]
#
# How an app's database is made (lib/db-bootstrap.sh) and restored
# (update.sh), on the Postgres image the appliance really uses. That image
# fills template1 with extensions, tables and schemas open to every role, and
# postgres:*-alpine does not, so a test there misses what this one finds.
#
# Needs Docker. About a minute once the images are here.
# Idempotent: every container and network has this run's own name.
# Reverse: they are removed on exit.
# With QMS_IMAGE= (blank) the parts that start Vibe QMS are left out.
set -uo pipefail
export MSYS_NO_PATHCONV=1
REPO="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
QMS_IMAGE="${QMS_IMAGE-ghcr.io/kisaesdevlab/vibe-qms:latest}"
PG_IMAGE="$(sed -n 's/^ *image: \(paradedb\/.*\)$/\1/p' "$REPO/docker-compose.yml" | tr -d '\r')"
N="vibe-appdb-$$"; T="$(mktemp -d)"
trap 'docker rm -f "$N-pg" "$N-app" >/dev/null 2>&1; docker network rm "$N" >/dev/null 2>&1; rm -rf "$T"' EXIT
fails=0
ok()  { echo "ok   $*"; }
bad() { echo "FAIL $*"; fails=$((fails + 1)); }
check() { local what="$1"; shift; if "$@"; then ok "$what"; else bad "$what"; fi; }

docker network create "$N" >/dev/null || exit 2
docker run -d --name "$N-pg" --network "$N" --network-alias postgres -e POSTGRES_PASSWORD=super "$PG_IMAGE" >/dev/null || exit 2
# -h: the image's first-start server listens on the socket only.
for _ in $(seq 60); do docker exec "$N-pg" psql -h 127.0.0.1 -U postgres -c 'SELECT 1' >/dev/null 2>&1 && break; sleep 1; done

# The appliance's own functions. update.sh names its container outright.
. "$REPO/lib/log.sh"; . "$REPO/lib/db-bootstrap.sh"
eval "$(sed -n '/^_manifest_field() {/,/^}/p; /^_pg_dump_for_app() {/,/^}/p; /^_pg_restore_for_app() {/,/^}/p' "$REPO/update.sh")"
VIBE_DIR="$T"; APPLIANCE_DIR="$REPO"; VIBE_LOG_FILE="$T/log"; VIBE_PG_CONTAINER="$N-pg"
POSTGRES_USER=postgres; POSTGRES_PASSWORD=super
docker() { local a=() x; for x in "$@"; do [[ "$x" == vibe-postgres ]] && x="$N-pg"; a+=("$x"); done; command docker "${a[@]}"; }
quiet() { ( "$@" ) >>"$T/out" 2>&1; }
q() { docker exec -i "$N-pg" psql -v ON_ERROR_STOP=1 -U postgres -d "$1" -tAc "$2" 2>>"$T/out" | tr -d '\r'; }
as() { docker exec -i -e PGPASSWORD="$2" "$N-pg" psql -h 127.0.0.1 -v ON_ERROR_STOP=1 -U "$1" -d "$3" -tAc "$4" >>"$T/out" 2>&1; }
oid() { q postgres "SELECT oid FROM pg_database WHERE datname = '$1'"; }
manifest() { printf '{"slug":"%s","database":%s}' "$1" "$2" >"$T/$1.json"; }

echo "== an ordinary app: update backup and restore"
manifest plain '{"name":"plain","user":"plain"}'
quiet db_bootstrap_for_app plain plain plain pw; check "database created" [ -n "$(oid plain)" ]
as plain pw plain "CREATE TABLE t (id serial PRIMARY KEY, v vector(3)); INSERT INTO t (v) VALUES ('[1,2,3]'); CREATE INDEX ON t USING bm25 (id) WITH (key_field='id')"
check "its image extensions still work (vector, pg_search)" [ "$(q plain 'SELECT count(*) FROM t')" = 1 ]
dump="$(_pg_dump_for_app plain plain 2>>"$T/out")"
q plain "DELETE FROM t" >/dev/null
check "the restore succeeds" quiet _pg_restore_for_app plain plain "$dump" "$T/plain.json"
check "the data is back" [ "$(q plain 'SELECT count(*) FROM t' )" = 1 ]
check "its role can still change it" as plain pw plain "INSERT INTO t (v) VALUES ('[1,1,1]'); CREATE TABLE later (id int)"

check "after it, no function is left without a search path" [ -z "$(db_loose_functions || echo unknown)" ]
q plain "ALTER FUNCTION paradedb._save_typmod(text[]) RESET search_path" >/dev/null
check "one without it is noticed" [ "$(db_loose_functions)" = "plain: paradedb._save_typmod(text[])" ]
q plain "ALTER FUNCTION paradedb._save_typmod(text[]) SET search_path = pg_catalog" >/dev/null
db_fix_search_path; check "one that has a path is left alone" [ "$(q plain "SELECT proconfig FROM pg_proc WHERE proname = '_save_typmod'")" = '{search_path=pg_catalog}' ]
q plain "ALTER FUNCTION paradedb._save_typmod(text[]) RESET search_path" >/dev/null
check "and is fixed again" quiet db_fix_search_path; check "in every database" [ -z "$(db_loose_functions || echo unknown)" ]
as plain pw plain "CREATE TABLE words (id int PRIMARY KEY, body text); INSERT INTO words VALUES (1, 'quick brown fox'), (2, 'slow dog');
  CREATE INDEX ON words USING bm25 (id, (body::pdb.simple('alias=b'))) WITH (key_field='id')"
check "search with its own word rules still works" [ "$(q plain "SELECT id FROM words WHERE body::pdb.simple('alias=b') ||| 'fox'")" = 1 ]

echo "== an app with a restricted second role (database.appUser)"
manifest strict '{"name":"strict","user":"strict","appUser":"strict_app"}'
strict() { quiet db_bootstrap_for_app strict strict strict pw clean && quiet db_bootstrap_app_role strict strict strict strict_app apw; }
open_schemas() { q strict "SELECT count(*) FROM pg_namespace WHERE nspname !~ '^pg_' AND has_schema_privilege('strict_app', oid, 'CREATE')"; }
q postgres "CREATE ROLE strict LOGIN" >/dev/null; q postgres "CREATE DATABASE strict OWNER strict" >/dev/null
was="$(oid strict)"
strict; check "an unused database from before is replaced" [ "$(oid strict)" != "$was" ]
check "the restricted role can create nothing" [ "$(open_schemas)" = 0 ]
check "no tables of the image's" [ "$(q strict "SELECT count(*) FROM pg_tables WHERE schemaname = 'public'")" = 0 ]
was="$(oid strict)"; strict; check "a second run changes nothing" [ "$(oid strict)" = "$was" ]
as strict pw strict "CREATE TABLE kept (id int); INSERT INTO kept VALUES (1)"
dump="$(_pg_dump_for_app strict strict 2>>"$T/out")"
check "the restore succeeds" quiet _pg_restore_for_app strict strict "$dump" "$T/strict.json"
check "still restricted after it" [ "$(open_schemas)/$(q strict 'SELECT count(*) FROM kept')" = 0/1 ]
for what in "a table" "a function"; do
  q postgres "DROP DATABASE strict WITH (FORCE)" >/dev/null; q postgres "CREATE DATABASE strict OWNER strict" >/dev/null
  case "$what" in
    "a table") as strict pw strict "SELECT 1"; q strict "CREATE TABLE theirs (id int)" >/dev/null ;;
    *) q strict "CREATE FUNCTION theirs() RETURNS int LANGUAGE sql AS 'SELECT 1'" >/dev/null ;;
  esac
  was="$(oid strict)"; strict; check "a database with $what in it is never replaced" [ "$(oid strict)" = "$was" ]
done
q postgres "DROP DATABASE strict WITH (FORCE)" >/dev/null; q postgres "CREATE DATABASE strict OWNER strict" >/dev/null
was="$(oid strict)"; docker exec -d "$N-pg" psql -U postgres -d strict -c "SELECT pg_sleep(20)"; sleep 1
strict; check "nor one that is in use" [ "$(oid strict)" = "$was" ]

if [[ -n "$QMS_IMAGE" ]]; then
  echo "== Vibe QMS itself"
  manifest qms '{"name":"vibe_qms","user":"vibeqms","appUser":"vibeqms_app"}'
  E=(-e NODE_ENV=production -e PORT=8250 -e PUBLIC_URL=https://qms.example.test -e ALLOWED_ORIGIN=https://qms.example.test
     -e TRUST_CF_CONNECTING_IP=true -e APP_DATABASE_URL=postgresql://vibeqms_app:apw@postgres:5432/vibe_qms
     -e FILES_DIR=/data/files -e "CONCERN_KEY=$(openssl rand -base64 32)")
  qms_migrate() { docker run --rm --init --network "$N" "${E[@]}" -e DATABASE_URL=postgresql://vibeqms:pw@postgres:5432/vibe_qms "$QMS_IMAGE" node server/dist/migrate.mjs >>"$T/out" 2>&1; }
  qms_answers() {
    docker rm -f "$N-app" >/dev/null 2>&1
    docker run -d --init --name "$N-app" --network "$N" "${E[@]}" -e DATABASE_URL= "$QMS_IMAGE" >/dev/null
    for _ in $(seq 15); do
      docker exec "$N-app" node -e "fetch('http://127.0.0.1:8250/auth/status').then(r=>process.exit(r.ok?0:1),()=>process.exit(1))" 2>/dev/null && return 0
      sleep 1
    done
    docker logs "$N-app" 2>&1 | tail -3; return 1
  }
  q postgres "CREATE ROLE vibeqms LOGIN PASSWORD 'pw'" >/dev/null; q postgres "CREATE DATABASE vibe_qms OWNER vibeqms" >/dev/null
  quiet db_bootstrap_for_app vibe-qms vibe_qms vibeqms pw clean; quiet db_bootstrap_app_role vibe-qms vibe_qms vibeqms vibeqms_app apw
  check "sets up its database" qms_migrate
  check "starts and answers /auth/status" qms_answers
  dump="$(_pg_dump_for_app vibe-qms vibe_qms 2>>"$T/out")"; docker rm -f "$N-app" >/dev/null 2>&1
  check "the restore succeeds" quiet _pg_restore_for_app vibe-qms vibe_qms "$dump" "$T/qms.json"
  check "starts again after a restore" qms_answers
fi

(( fails == 0 )) || { echo; echo "$fails failed. The last output:"; tail -n 25 "$T/out" "$T/log"; exit 1; }
echo "ALL PASSED"
