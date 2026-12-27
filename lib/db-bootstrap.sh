# lib/db-bootstrap.sh — idempotent per-app database + role creation.
#
# Idempotency: every operation uses an "if not exists" pattern. Re-runs
#   produce no errors and no duplicate state.
# Reverse: lib/disable-app.sh stops the app but PRESERVES data. Manual
#   nuke via:
#     docker exec vibe-postgres psql -U postgres -c 'DROP DATABASE <name>;'
#     docker exec vibe-postgres psql -U postgres -c 'DROP ROLE <user>;'
#   That is deliberate — destroying app data must be explicit.
#
# Entry points:
#   db_bootstrap_for_app      SLUG DBNAME DBUSER DBPASSWORD [clean]
#     `clean` (a manifest with database.appUser): the database starts truly
#     empty. By default Postgres copies template1, which the ParadeDB image
#     fills with extensions, tables and schemas every role may create in.
#   db_bootstrap_app_role     SLUG DBNAME DBUSER APPUSER APPPASSWORD
#     Only for a manifest with database.appUser: a second login role that
#     owns nothing, for an app whose running server must not be able to
#     lift its own restrictions (append-only records). Reverse, by hand,
#     after the database is dropped: DROP ROLE <appUser>.
#
#   db_fix_search_path
#     Fixes the search path of one ParadeDB function in every database (see
#     there). Also run by bootstrap.sh and update.sh.
#
# Connects to the shared Postgres container (vibe-postgres) as the
# superuser with the password from /opt/vibe/env/shared.env. Creates the
# database, role, and grants idempotently. Per-role privileges are
# narrow: connect + usage on the app's own database, nothing else.

# shellcheck shell=bash
# Depends on: log_step, log_info, log_warn, die (lib/log.sh)

VIBE_PG_CONTAINER="${VIBE_PG_CONTAINER:-vibe-postgres}"

# Run a SQL statement against postgres as the superuser.
#   $1 sql
_pg_exec() {
  local sql="$1"
  docker exec -i \
    -e PGPASSWORD="${POSTGRES_PASSWORD:-}" \
    "$VIBE_PG_CONTAINER" \
    psql -v ON_ERROR_STOP=1 \
         -U "${POSTGRES_USER:-postgres}" \
         -d postgres \
         -c "$sql"
}

# Like _pg_exec, but the SQL arrives on stdin instead of argv, and
# statement logging is suppressed for the session. Use for statements
# that embed a secret (role passwords): `-c` puts the SQL — password
# included — into the exec'd argv (visible to `ps` on the host), and a
# failing statement is echoed verbatim into postgres's own log.
_pg_exec_secret() {
  local sql="$1"
  printf 'SET log_min_error_statement = panic;\nSET log_statement = %s;\n%s\n' "'none'" "$sql" |
  docker exec -i \
    -e PGPASSWORD="${POSTGRES_PASSWORD:-}" \
    "$VIBE_PG_CONTAINER" \
    psql -v ON_ERROR_STOP=1 \
         -U "${POSTGRES_USER:-postgres}" \
         -d postgres \
         -f -
}

# Run a SQL statement and return the result via stdout (no headers, no
# row count).
_pg_query() {
  local sql="$1"
  docker exec -i \
    -e PGPASSWORD="${POSTGRES_PASSWORD:-}" \
    "$VIBE_PG_CONTAINER" \
    psql -v ON_ERROR_STOP=1 \
         -U "${POSTGRES_USER:-postgres}" \
         -d postgres \
         -tA \
         -c "$sql"
}

# Wait for postgres to be ready. Bootstrap's phase 7 already does this
# for the core stack, but enable-app.sh may be invoked after Postgres
# was restarted; revalidate here to give a clear error if not.
_pg_wait_ready() {
  local deadline=$(( $(date +%s) + 30 ))
  while (( $(date +%s) < deadline )); do
    if docker exec "$VIBE_PG_CONTAINER" pg_isready -U "${POSTGRES_USER:-postgres}" >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  return 1
}

# How many tables, views, sequences and functions in database $1 are not part
# of an extension. 0 = no app has set it up yet. Prints nothing on failure.
_pg_app_object_count() {
  docker exec -i \
    -e PGPASSWORD="${POSTGRES_PASSWORD:-}" \
    "$VIBE_PG_CONTAINER" \
    psql -v ON_ERROR_STOP=1 -U "${POSTGRES_USER:-postgres}" -d "$1" -tA -c "
      SELECT count(*) FROM (
        SELECT 'pg_class'::regclass AS cat, oid, relnamespace AS ns FROM pg_class
          WHERE relkind IN ('r', 'p', 'v', 'm', 'f', 'S')
        UNION ALL SELECT 'pg_proc'::regclass, oid, pronamespace FROM pg_proc) o
      JOIN pg_namespace n ON n.oid = o.ns
      WHERE n.nspname !~ '^pg_' AND n.nspname <> 'information_schema'
        AND NOT EXISTS (SELECT 1 FROM pg_depend d
          WHERE d.classid = o.cat AND d.objid = o.oid AND d.deptype = 'e');"
}

# 0 when database $1 holds extensions copied from template1 (plpgsql is in
# every database).
_pg_has_copied_extensions() {
  docker exec -i \
    -e PGPASSWORD="${POSTGRES_PASSWORD:-}" \
    "$VIBE_PG_CONTAINER" \
    psql -v ON_ERROR_STOP=1 -U "${POSTGRES_USER:-postgres}" -d "$1" -tA \
         -c "SELECT 1 FROM pg_extension WHERE extname <> 'plpgsql' LIMIT 1;" | grep -q 1
}

# db_bootstrap_for_app <slug> <db_name> <db_user> <db_password> [clean]
db_bootstrap_for_app() {
  local slug="$1" db="$2" user="$3" pass="$4" clean="${5:-}"

  if [[ -z "$slug" || -z "$db" || -z "$user" || -z "$pass" ]]; then
    die "db_bootstrap_for_app: missing argument (slug=$slug db=$db user=$user)"
  fi

  # POSTGRES_USER / POSTGRES_PASSWORD must be in the environment. Bootstrap
  # sources them from /opt/vibe/env/shared.env before calling this; the
  # console reads them via env_file the same way.
  if [[ -z "${POSTGRES_USER:-}" || -z "${POSTGRES_PASSWORD:-}" ]]; then
    die "db_bootstrap_for_app: POSTGRES_USER / POSTGRES_PASSWORD not set in environment"
  fi

  # Postgres container must be up.
  if ! docker ps --filter "name=^${VIBE_PG_CONTAINER}$" --filter status=running -q | grep -q .; then
    die "postgres container '$VIBE_PG_CONTAINER' is not running. Re-run bootstrap to bring up the core stack."
  fi
  _pg_wait_ready || die "postgres did not become ready within 30s"

  # 1. Role.
  local role_exists
  role_exists="$(_pg_query "SELECT 1 FROM pg_roles WHERE rolname = '$(_pg_escape "$user")';" || true)"
  if [[ -z "$role_exists" ]]; then
    log_step "creating postgres role for $slug" role="$user"
    _pg_exec_secret "CREATE ROLE \"$(_pg_escape "$user")\" WITH LOGIN PASSWORD '$(_pg_escape "$pass")';" >>"$VIBE_LOG_FILE" 2>&1 \
      || die "Could not create postgres role '$user'. See $VIBE_LOG_FILE."
  else
    log_info "postgres role already exists" role="$user"
    # Update the password each run so the env file is always authoritative.
    _pg_exec_secret "ALTER ROLE \"$(_pg_escape "$user")\" WITH PASSWORD '$(_pg_escape "$pass")';" >>"$VIBE_LOG_FILE" 2>&1 \
      || die "Could not align postgres password for role '$user'."
  fi

  # 2. Database. Postgres has no native CREATE DATABASE IF NOT EXISTS,
  # so check pg_database first.
  local db_exists
  db_exists="$(_pg_query "SELECT 1 FROM pg_database WHERE datname = '$(_pg_escape "$db")';" || true)"
  # A database made before `clean` existed: its app refused to set it up, so
  # it holds nothing. Only then is it replaced. No FORCE: a database someone
  # is connected to stays.
  if [[ -n "$db_exists" && "$clean" == "clean" ]] && _pg_has_copied_extensions "$db" 2>>"$VIBE_LOG_FILE"; then
    if [[ "$(_pg_app_object_count "$db" 2>>"$VIBE_LOG_FILE")" == "0" ]]; then
      log_step "replacing the unused database for $slug with an empty one" db="$db"
      _pg_exec "DROP DATABASE \"$(_pg_escape "$db")\";" >>"$VIBE_LOG_FILE" 2>&1 \
        || die "Could not replace the unused database '$db'. Something may still be connected to it." \
               "Diagnose: sudo tail -20 $VIBE_LOG_FILE. Fix: sudo docker stop $slug, then enable $slug again."
      db_exists=""
    else
      log_warn "database $db holds extensions the Postgres image added, and data, so it was left as it is. If $slug refuses to start, this is the likely reason" db="$db"
    fi
  fi
  if [[ -z "$db_exists" ]]; then
    log_step "creating postgres database for $slug" db="$db" owner="$user"
    local template=""
    [[ "$clean" == "clean" ]] && template=" TEMPLATE template0"
    _pg_exec "CREATE DATABASE \"$(_pg_escape "$db")\" OWNER \"$(_pg_escape "$user")\"${template};" >>"$VIBE_LOG_FILE" 2>&1 \
      || die "Could not create database '$db'. See $VIBE_LOG_FILE."
  else
    log_info "postgres database already exists" db="$db"
    # Make sure ownership is correct even if the DB pre-existed.
    _pg_exec "ALTER DATABASE \"$(_pg_escape "$db")\" OWNER TO \"$(_pg_escape "$user")\";" >>"$VIBE_LOG_FILE" 2>&1 \
      || log_warn "could not realign database ownership; continuing"
  fi

  # 3. Grants — narrow. Owner already has full access; we just make sure
  # connect privileges are explicit, in case the role was created with
  # NOCREATEDB defaults that block connect.
  _pg_exec "GRANT CONNECT, TEMP ON DATABASE \"$(_pg_escape "$db")\" TO \"$(_pg_escape "$user")\";" >>"$VIBE_LOG_FILE" 2>&1 \
    || log_warn "grant CONNECT,TEMP failed; the role already had it or the cluster denies the change"

  # 4. Defense-in-depth: revoke the implicit PUBLIC connect grant on
  # this database. By default Postgres grants CONNECT to PUBLIC on
  # every database, which means any role on the cluster (including
  # other Vibe apps' roles like vibemybooks, vibetb, etc.) can open a
  # connection here. They still can't read the actual data — per-table
  # GRANTs gate that, and a round-8 live test confirmed isolation
  # holds — but the noisy "could connect from a sibling tenant" surface
  # is removed by this revoke. The owner's explicit CONNECT,TEMP grant
  # above keeps the legitimate connection path open.
  _pg_exec "REVOKE CONNECT ON DATABASE \"$(_pg_escape "$db")\" FROM PUBLIC;" >>"$VIBE_LOG_FILE" 2>&1 \
    || log_warn "could not revoke CONNECT from PUBLIC on $db; sibling tenants may still open connections"

  db_fix_search_path || log_warn "$_DB_SEARCH_PATH_HINT"

  log_ok "database ready for $slug" db="$db" user="$user"
}

_DB_SEARCH_PATH_HINT="could not set the search path of a ParadeDB function in every database. Apps keep working. Diagnose: sudo docker logs vibe-postgres --tail 40 ; Fix: sudo bash /opt/vibe/appliance/doctor.sh shows which databases are left, and enabling any app tries again"

# One statement in database $1 as the superuser, quietly.
_db_quiet() {
  docker exec -e PGPASSWORD="${POSTGRES_PASSWORD:-}" -e PGOPTIONS="-c client_min_messages=warning" "$VIBE_PG_CONTAINER" \
    psql -X -v ON_ERROR_STOP=1 -U "${POSTGRES_USER:-postgres}" -d "$1" -tA -c "$2" </dev/null
}
_db_names() { _db_quiet postgres "SELECT datname FROM pg_database WHERE datallowconn ORDER BY datname;" | tr -d '\r'; }

# db_fix_search_path
#
# ParadeDB's pg_search has a function that runs with the superuser's rights
# and does not say where its names are looked up. PostgreSQL's advice for such
# a function is a fixed search path, so it gets one, in every database: every
# app's role can connect to some of them. The function names its own schema
# throughout, so search works as before.
#
# Idempotent: a function that has a search path is left alone. A restore or
# an upgrade of the extension makes the function again without one, so this
# runs after each of those. New databases copy it from template1.
# Reverse, in each database: ALTER FUNCTION paradedb._save_typmod(text[]) RESET search_path;
# Returns 1 when any database could not be done; the others still are.
db_fix_search_path() {
  local dbs db rc=0
  dbs="$(_db_names 2>>"$VIBE_LOG_FILE")" && [[ -n "$dbs" ]] || return 1
  while IFS= read -r db; do
    _db_quiet "$db" "DO \$\$ DECLARE f regprocedure; BEGIN
      FOR f IN SELECT p.oid FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname = 'paradedb' AND p.proname = '_save_typmod' AND p.prosecdef
          AND NOT EXISTS (SELECT 1 FROM unnest(p.proconfig) c WHERE c LIKE 'search_path=%')
      LOOP EXECUTE format('ALTER FUNCTION %s SET search_path = pg_catalog, pg_temp', f); END LOOP;
    END \$\$;" >>"$VIBE_LOG_FILE" 2>&1 || rc=1
  done <<<"$dbs"
  return "$rc"
}

# Prints "<database>: <function>" for every function an extension brought that
# runs with the superuser's rights and has no fixed search path. Used by
# doctor.sh, so that a new ParadeDB version with another one is noticed.
db_loose_functions() {
  local dbs db out
  dbs="$(_db_names 2>/dev/null)" && [[ -n "$dbs" ]] || return 1
  while IFS= read -r db; do
    out="$(_db_quiet "$db" "SELECT p.oid::regprocedure FROM pg_proc p
      JOIN pg_roles r ON r.oid = p.proowner AND r.rolsuper
      JOIN pg_depend d ON d.classid = 'pg_proc'::regclass AND d.objid = p.oid AND d.deptype = 'e'
      WHERE p.prosecdef AND NOT EXISTS (SELECT 1 FROM unnest(p.proconfig) c WHERE c LIKE 'search_path=%');" 2>/dev/null)" || return 1
    [[ -z "$out" ]] || printf '%s\n' "$out" | tr -d '\r' | sed "s/^/${db}: /"
  done <<<"$dbs"
}

# db_bootstrap_app_role <slug> <db_name> <owner> <app_user> <app_password>
#
# The role db_bootstrap_for_app creates OWNS the database, and an owner can
# undo any REVOKE or trigger placed on its tables. This creates a second
# role that can connect and nothing else; the app's own migrations, run as
# the owner, grant it what it needs table by table.
#
# Converges on every run: the attributes and password are re-applied, and
# membership in the owner role (which would hand back everything the split
# takes away) is revoked.
db_bootstrap_app_role() {
  local slug="$1" db="$2" owner="$3" app="$4" pass="$5"

  if [[ -z "$slug" || -z "$db" || -z "$owner" || -z "$app" || -z "$pass" ]]; then
    die "db_bootstrap_app_role: missing argument (slug=$slug db=$db owner=$owner app=$app)"
  fi
  if [[ "$app" == "$owner" || "$app" == "${POSTGRES_USER:-postgres}" ]]; then
    die "database.appUser for $slug must be a role of its own, not '$app'." \
        "Fix the manifest: database.appUser must differ from database.user and from the Postgres superuser."
  fi

  local a o d attrs verb="ALTER"
  a="$(_pg_escape "$app")"; o="$(_pg_escape "$owner")"; d="$(_pg_escape "$db")"
  attrs="LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS"
  local role_exists
  role_exists="$(_pg_query "SELECT 1 FROM pg_roles WHERE rolname = '$a';")" \
    || die "Could not look up postgres role '$app'. See $VIBE_LOG_FILE."
  [[ -n "$role_exists" ]] || verb="CREATE"
  log_step "$verb restricted postgres role for $slug" role="$app"
  _pg_exec_secret "$verb ROLE \"$a\" WITH $attrs PASSWORD '$(_pg_escape "$pass")';" >>"$VIBE_LOG_FILE" 2>&1 \
    || die "Could not $verb postgres role '$app'. See $VIBE_LOG_FILE."

  # Failures here are fatal: an app that asked for a restricted role must
  # not start with one that is less restricted than it was told.
  _pg_exec "REVOKE \"$o\" FROM \"$a\";" >>"$VIBE_LOG_FILE" 2>&1 \
    || die "Could not separate postgres role '$app' from '$owner'. See $VIBE_LOG_FILE."
  _pg_exec "GRANT CONNECT ON DATABASE \"$d\" TO \"$a\";" >>"$VIBE_LOG_FILE" 2>&1 \
    || die "Could not let postgres role '$app' connect to '$db'. See $VIBE_LOG_FILE."

  log_ok "restricted database role ready for $slug" db="$db" user="$app"
}

# Quote-escape for SQL literals. We're inside double-quoted identifiers
# and single-quoted literals; the same routine handles both because the
# escape character in PG quoted-identifiers is "" and in literals is ''.
# Inputs come from the manifest (validated by JSON schema as
# [a-z][a-z0-9_]*) and from generated hex passwords, so they should
# never contain quotes anyway — this is belt-and-braces.
_pg_escape() {
  local s="$1"
  s="${s//\"/\"\"}"
  s="${s//\'/\'\'}"
  printf '%s' "$s"
}
