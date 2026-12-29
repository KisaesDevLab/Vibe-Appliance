# lib/secrets.sh — generate and persist shared secrets.
#
# Idempotency: if /opt/vibe/env/shared.env already exists, every value
#   already set in it is preserved. Only missing keys (newly added to the
#   template, or wiped by --reset-env) are generated.
# Reverse: rm -f /opt/vibe/env/shared.env /opt/vibe/CREDENTIALS.txt and
#   re-run bootstrap. WARNING: this rotates every secret. Apps that
#   already encrypted data with the old keys will be unable to decrypt.
#   Don't do this on a live install.
#
# Single entry point: secrets_render. Reads env-templates/shared.env.tmpl
# and writes /opt/vibe/env/shared.env (mode 600) atomically.
#
# CREDENTIALS.txt is written separately by secrets_write_credentials and
# contains only the values a human needs to log in. Crypto secrets stay
# in shared.env where they belong.

# shellcheck shell=bash
# Depends on: log_info, log_step, die (lib/log.sh)

VIBE_DIR="${VIBE_DIR:-/opt/vibe}"
VIBE_ENV_DIR="${VIBE_ENV_DIR:-${VIBE_DIR}/env}"
VIBE_ENV_SHARED="${VIBE_ENV_SHARED:-${VIBE_ENV_DIR}/shared.env}"
# appliance.env holds Tier 1 inline-editable settings (admin config surface,
# Phase 8.5 Workstream C). Independent of shared.env — see
# env-templates/appliance.env.tmpl header for the boundary rationale.
VIBE_ENV_APPLIANCE="${VIBE_ENV_APPLIANCE:-${VIBE_ENV_DIR}/appliance.env}"
VIBE_CREDS_FILE="${VIBE_CREDS_FILE:-${VIBE_DIR}/CREDENTIALS.txt}"

# Generate a 64-character hex string (32 random bytes). openssl is in
# every base Ubuntu image; if it's missing pre-flight already failed.
_gen_hex32() {
  openssl rand -hex 32
}

# Read an existing key=value pair from /opt/vibe/env/shared.env, returning
# the value (empty if not present). Doesn't touch comment lines or
# malformed lines.
_existing_value() {
  local key="$1" file="$2"
  [[ -f "$file" ]] || return 0
  awk -F= -v k="$key" '
    $0 ~ /^[[:space:]]*#/ { next }
    NF < 2 { next }
    $1 == k { sub(/^[^=]+=/, "", $0); print $0; exit }
  ' "$file"
}

# Private: render any secrets template to any output path. Behaviour
# differs by file role:
#   preserve_static=false → static (non-{{PLACEHOLDER}}) lines emit
#     verbatim from template. Used for shared.env, where values like
#     CONSOLE_ADMIN_USER=admin are template-controlled and operator
#     edits should not silently override.
#   preserve_static=true → static lines preserve any non-empty existing
#     value; template default applies only when the key is missing or
#     empty. Used for appliance.env, where operator-set values via the
#     Settings page must survive bootstrap re-runs.
#
# {{PLACEHOLDER}} lines always preserve existing values (with --reset-env
# regenerating). That logic is unchanged from before.
# Values bound to data that already exists: the database, encrypted app data,
# Duplicati's settings and every backup archive. --reset-env carries them over.
_SECRETS_DATA_BOUND=" POSTGRES_PASSWORD ENCRYPTION_KEY SETTINGS_ENCRYPTION_KEY DUPLICATI_PASSPHRASE "
# Keys other scripts put into shared.env. They are not in its template, and a
# re-render must not drop them: without TUNNEL_TOKEN a re-run or a promote has
# no public access. (STANDBY_CONTROL_TOKEN is moved out on purpose.)
_SECRETS_SHARED_KEEP=" TUNNEL_TOKEN CLOUDFLARE_API_TOKEN "

_secrets_render_to() {
  local tmpl="$1"
  local out="$2"
  local reset="${3:-false}"
  local preserve_static="${4:-false}"

  [[ -f "$tmpl" ]] || die "secrets template missing: $tmpl"

  mkdir -p "$VIBE_ENV_DIR"

  # If reset requested and an existing file is there, archive it so the
  # operator can compare/recover. Never silently overwrite a file with
  # secrets in it. The live file stays until the new one replaces it: a run
  # interrupted in between must not leave the box without one, because the
  # next run would then invent new database and encryption keys.
  if [[ "$reset" == "true" && -f "$out" ]]; then
    local backup="${out}.bak.$(date -u +%Y%m%d%H%M%S)"
    if ! cp -p "$out" "$backup" || ! chmod 600 "$backup"; then
      log_error "could not archive $out; nothing was changed. Diagnose: df -h $VIBE_ENV_DIR"
      return 1
    fi
    log_warn "archived previous $(basename "$out") to $backup"
  fi

  local tmp
  tmp="$(mktemp "${out}.XXXXXX")" || { log_error "could not create a file in $VIBE_ENV_DIR. Diagnose: df -h $VIBE_ENV_DIR"; return 1; }
  chmod 600 "$tmp"

  # Collected here and written once below, so that a write that fails (a full
  # disk) is noticed. The caller tests this function with `if`, which turns
  # errexit off inside it.
  local rendered=""
  local generated=0 reused=0
  local line key val placeholder existing
  while IFS= read -r line || [[ -n "$line" ]]; do
    # Comments, blanks and lines without '=' pass through.
    if [[ -z "$line" || "$line" =~ ^[[:space:]]*# || "$line" != *=* ]]; then
      rendered+="${line}"$'\n'
      continue
    fi

    key="${line%%=*}"
    val="${line#*=}"
    existing=""
    if [[ "$reset" != "true" || "$_SECRETS_DATA_BOUND" == *" $key "* ]]; then
      existing="$(_existing_value "$key" "$out")"
    fi

    # Detect a {{PLACEHOLDER}} on the value side.
    if [[ "$val" =~ ^\{\{([A-Z0-9_]+)\}\}$ ]]; then
      if [[ -n "$existing" ]]; then
        rendered+="${key}=${existing}"$'\n'
        ((reused++)) || true
      else
        placeholder="$(_gen_hex32)" || placeholder=""
        if [[ -z "$placeholder" ]]; then
          rm -f "$tmp"
          log_error "could not generate a value for $key; $out is unchanged. Diagnose: openssl rand -hex 32"
          return 1
        fi
        rendered+="${key}=${placeholder}"$'\n'
        ((generated++)) || true
      fi
    elif [[ "$preserve_static" == "true" && -n "$existing" ]]; then
      # Static line — preserve operator-set value when the file role
      # asks for it (appliance.env), otherwise emit template verbatim.
      rendered+="${key}=${existing}"$'\n'
      ((reused++)) || true
    else
      rendered+="${line}"$'\n'
    fi
  done <"$tmpl"

  if [[ "$preserve_static" != "true" ]]; then
    for key in $_SECRETS_SHARED_KEEP; do
      existing="$(_existing_value "$key" "$out")"
      [[ -n "$existing" ]] || continue
      rendered+="${key}=${existing}"$'\n'
      ((reused++)) || true
    done
  fi

  # Phase 8.5 W-C — preserve_static mode also rescues operator-set keys
  # that exist in the live file but are NOT declared in the template.
  # Without this, the Settings UI writing EMAIL_PROVIDER (which isn't
  # in appliance.env.tmpl yet) would have its value wiped on the next
  # bootstrap re-render. Same merge pattern as lib/enable-app.sh's
  # _render_app_env "preserved from previous render" block.
  local appended=0
  if [[ "$preserve_static" == "true" && "$reset" != "true" && -f "$out" ]]; then
    local rescued rescue_err
    rescue_err="$(mktemp)"
    rescued="$(python3 - "$tmpl" "$out" 2>"$rescue_err" <<'PYEOF'
import re, sys
tmpl_path, live_path = sys.argv[1:3]

def keys(path):
    out = set()
    try:
        with open(path) as f:
            for raw in f:
                line = raw.rstrip("\n")
                if not line or line.lstrip().startswith("#"): continue
                if "=" not in line: continue
                out.add(line.split("=", 1)[0])
    except FileNotFoundError:
        pass
    return out

tmpl_keys = keys(tmpl_path)
emitted = []
seen = set()
with open(live_path) as f:
    for raw in f:
        line = raw.rstrip("\n")
        if not line or line.lstrip().startswith("#"): continue
        if "=" not in line: continue
        k = line.split("=", 1)[0]
        if k in tmpl_keys: continue        # already handled by template loop
        if k in seen:       continue        # de-dup
        seen.add(k)
        emitted.append(line)
print("\n".join(emitted))
PYEOF
)"
    if [[ -s "$rescue_err" ]]; then
      log_warn "python rescue step printed to stderr; operator-set keys may have been silently dropped" \
        "diagnose:cat $rescue_err"
      # Keep the stderr file around for the operator. Don't rm.
    else
      rm -f "$rescue_err"
    fi
    if [[ -n "$rescued" ]]; then
      rendered+=$'\n# --- preserved from previous render (operator-set, not in template) ---\n'"${rescued}"$'\n'
      appended="$(printf '%s\n' "$rescued" | wc -l | tr -d ' ')"
    fi
  fi

  if ! printf '%s' "$rendered" >"$tmp" 2>/dev/null \
     || [[ "$(cat "$tmp" 2>/dev/null)" != "${rendered%"${rendered##*[!$'\n']}"}" ]] \
     || ! mv "$tmp" "$out"; then
    rm -f "$tmp"
    log_error "could not write $out; the existing file is unchanged. Diagnose: df -h $VIBE_ENV_DIR ; Fix: free up space, then re-run"
    return 1
  fi
  chmod 600 "$out"

  log_info "$(basename "$out") rendered" generated="$generated" reused="$reused" preserved="$appended" path="$out"
}

# Render env-templates/shared.env.tmpl → /opt/vibe/env/shared.env.
#
# For each {{PLACEHOLDER}}:
#   - if reset_env=true → generate fresh, except _SECRETS_DATA_BOUND.
#   - else if shared.env already has a value for the matching KEY → keep it.
#   - else → generate a new hex32.
# Static lines are emitted verbatim from the template (operator edits to
# shared.env are deliberately not preserved across re-runs).
#
# Args:
#   $1 path to template (defaults to ${APPLIANCE_DIR}/env-templates/shared.env.tmpl)
#   $2 reset flag (true|false; defaults to false)
secrets_render() {
  local tmpl="${1:-${APPLIANCE_DIR}/env-templates/shared.env.tmpl}"
  local reset="${2:-false}"
  _secrets_render_to "$tmpl" "$VIBE_ENV_SHARED" "$reset" "false"
}

# Render env-templates/appliance.env.tmpl → /opt/vibe/env/appliance.env.
#
# Same {{PLACEHOLDER}} semantics as secrets_render. Differs in that static
# lines (e.g. ANTHROPIC_API_KEY=) preserve operator-set values across
# re-runs — the Settings page is the source of truth, the template is
# just a default-and-discovery surface.
#
# Args:
#   $1 path to template (defaults to ${APPLIANCE_DIR}/env-templates/appliance.env.tmpl)
#   $2 reset flag (true|false; defaults to false)
secrets_render_appliance() {
  local tmpl="${1:-${APPLIANCE_DIR}/env-templates/appliance.env.tmpl}"
  local reset="${2:-false}"
  _secrets_render_to "$tmpl" "$VIBE_ENV_APPLIANCE" "$reset" "true"
}

# Read a value from /opt/vibe/env/shared.env. Used by bootstrap.sh to
# pull the console admin password into CREDENTIALS.txt without echoing
# it elsewhere.
secrets_get() {
  local key="$1"
  _existing_value "$key" "$VIBE_ENV_SHARED"
}

# Read a value from /opt/vibe/env/appliance.env. Used by Claude Code's
# install script to detect API-key auth, and by the Settings page render
# to populate "current value" for Tier 1 fields.
secrets_get_appliance() {
  local key="$1"
  _existing_value "$key" "$VIBE_ENV_APPLIANCE"
}

# Internal: atomic key=value upsert in any env file. Body shared by
# secrets_set_kv (shared.env) and secrets_set_kv_appliance (appliance.env).
_secrets_set_kv_in() {
  local file="$1" key="$2" val="$3"
  python3 - "$file" "$key" "$val" <<'PYEOF'
import os, sys
path, key, val = sys.argv[1:4]
prefix = key + "="
out = []
found = False
with open(path) as f:
    for line in f:
        s = line.rstrip("\n")
        if s.startswith(prefix):
            out.append(f"{key}={val}")
            found = True
        else:
            out.append(s)
if not found:
    out.append(f"{key}={val}")
# Unique temp name, not a fixed "<path>.tmp". Two writers racing on the
# same env file (the console's settings-save and a script it spawned, say)
# would otherwise share one temp path — the second write clobbers the
# first's staged content before either rename lands, so one update is
# silently lost. Every other writer in this repo already pid- or
# random-suffixes its temp file; this one didn't.
#
# os.replace, not os.rename: replace is defined to overwrite an existing
# destination atomically on every platform. os.rename only guarantees
# that on POSIX. Matches lib/exit-domain-mode.sh, which already uses
# os.replace for the same job.
tmp = f"{path}.tmp.{os.getpid()}"
try:
    with open(tmp, "w") as f:
        f.write("\n".join(out) + "\n")
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)
except Exception:
    # Never leave a partial temp behind for the next run to trip over.
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
PYEOF
}

# Set or replace a single key=value pair in shared.env. Used by
# bootstrap.sh to persist operator-supplied values like
# CLOUDFLARE_API_TOKEN that aren't auto-generated. Pass val="" to clear.
# Atomic via tmp + rename.
secrets_set_kv() {
  local key="$1" val="$2"
  [[ -f "$VIBE_ENV_SHARED" ]] || die "shared.env missing; run secrets_render first"
  _secrets_set_kv_in "$VIBE_ENV_SHARED" "$key" "$val"
}

# Set or replace a key=value pair in appliance.env. Auto-creates the file
# (mode 600) if it doesn't exist yet — appliance.env is operator-managed
# and may legitimately not exist on a first call (e.g. when bootstrap
# receives --anthropic-api-key=... before phase_secrets has run, or when
# the Settings page writes the very first value).
secrets_set_kv_appliance() {
  local key="$1" val="$2"
  if [[ ! -f "$VIBE_ENV_APPLIANCE" ]]; then
    mkdir -p "$VIBE_ENV_DIR"
    install -m 600 /dev/null "$VIBE_ENV_APPLIANCE"
  fi
  _secrets_set_kv_in "$VIBE_ENV_APPLIANCE" "$key" "$val"
}

# Set or replace a key=value pair in /opt/vibe/env/<slug>.env. Used by
# the Settings UI's per-app override path (Phase 8.5 W-C). Refuses to
# create the file if missing — per-app env files are rendered by
# lib/enable-app.sh's _render_app_env when the app is first enabled.
# Calling this for an app that's never been enabled is a programming
# error (the Settings UI should grey-out per-app fields for disabled
# apps).
secrets_set_kv_per_app() {
  local slug="$1" key="$2" val="$3"
  [[ -n "$slug" ]] || die "secrets_set_kv_per_app: slug required"
  local file="${VIBE_ENV_DIR}/${slug}.env"
  if [[ ! -f "$file" ]]; then
    die "per-app env file missing: $file (enable the app first via the admin Apps panel)"
  fi
  _secrets_set_kv_in "$file" "$key" "$val"
}

# Pre-seed Portainer's admin password by writing the PLAIN password to
# /opt/vibe/data/portainer/.admin-pw, which Portainer reads via its
# --admin-password-file startup flag.
#
# WARNING: Counter-intuitively, Portainer's --admin-password-file expects
# a plain-text password, not a bcrypt hash. Source (api/cmd/portainer/
# main.go in 2.39.x):
#
#     content, _ := fileService.GetFileContent(*flags.AdminPasswordFile, "")
#     adminPasswordHash, _ = cryptoService.Hash(strings.TrimSuffix(string(content), "\n"))
#
# Portainer hashes the file content itself before storing. The companion
# flag --admin-password (without -file) is the one that takes a
# pre-hashed value. Earlier versions of this function bcrypt-hashed the
# plain via httpd:2.4-alpine and wrote the hash to the file — Portainer
# then hashed that hash, storing bcrypt(bcrypt(plain)) in boltdb. The
# password we surface in CREDENTIALS.txt could never be typed to log in.
#
# Idempotency: preserves existing file unless force=true (--reset-env).
# Security: same posture as shared.env (which already holds the same
# plain in PORTAINER_ADMIN_PASSWORD) — root-owned, mode 600.
secrets_seed_portainer_password() {
  local force="${1:-false}"
  local pw_dir="${VIBE_DIR}/data/portainer"
  local pw_file="${pw_dir}/.admin-pw"
  local plain
  plain="$(secrets_get PORTAINER_ADMIN_PASSWORD)"

  if [[ -z "$plain" ]]; then
    log_warn "PORTAINER_ADMIN_PASSWORD not set in shared.env — skipping Portainer password seed (Portainer will prompt on first visit)"
    return 0
  fi

  if [[ -f "$pw_file" && "$force" != "true" ]]; then
    # File may exist but contain a stale bcrypt hash from the buggy
    # earlier seed code. Detect that and overwrite with the correct
    # plain — otherwise existing installs upgrading past this fix would
    # never recover until the operator manually deleted the file.
    local existing
    existing="$(cat "$pw_file" 2>/dev/null || true)"
    if [[ "$existing" == \$2[aby]\$* ]]; then
      log_warn "portainer admin password file contains a stale bcrypt hash (legacy bug); rewriting with plain password"
    else
      log_info "portainer admin password file already present (preserving)" path="$pw_file"
      return 0
    fi
  fi

  mkdir -p "$pw_dir"

  log_step "writing portainer admin password to $pw_file"
  local tmp
  tmp="$(mktemp "${pw_file}.XXXXXX")"
  printf '%s' "$plain" > "$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$pw_file"
  log_info "portainer admin password seeded" path="$pw_file"
}

# Resolve a server URL from /opt/vibe/state.json. Domain mode →
# https://<main host>, as resolved by lib/vibe_hosts.py (the main host
# label is state.config.tunnel_subdomain, default 'vibe', with the
# appliance HOST_TAG on the default); otherwise → http://<host_ip>
# (which bootstrap's phase_state_finalize sets to the LAN IP). Falls
# back to the placeholder when state is unreadable or empty.
#
# Used as the fallback when secrets_write_credentials is invoked without
# an explicit URL — e.g. by lib/enable-app.sh after a fresh enable, which
# doesn't have bootstrap's CONFIG_MODE globals or cloud-metadata probes.
_server_url_from_state() {
  local state_file="${VIBE_STATE_FILE:-${VIBE_DIR}/state.json}"
  [[ -f "$state_file" ]] || { printf 'http://<your-server-ip>'; return 0; }
  # main-url is empty outside domain mode (and if the resolver can't run).
  local main_url=""
  if [[ -n "${APPLIANCE_DIR:-}" && -f "${APPLIANCE_DIR}/lib/vibe_hosts.py" ]]; then
    main_url="$(python3 "${APPLIANCE_DIR}/lib/vibe_hosts.py" \
        --state "$state_file" --env-dir "${VIBE_ENV_DIR:-${VIBE_DIR}/env}" \
        get main-url 2>/dev/null || true)"
  fi
  if [[ -n "$main_url" ]]; then
    printf '%s\n' "$main_url"
    return 0
  fi
  python3 - "$state_file" <<'PYEOF'
import json, sys
try:
    s = json.load(open(sys.argv[1]))
except Exception:
    print("http://<your-server-ip>")
    sys.exit(0)
cfg = s.get("config") or {}
ip = cfg.get("host_ip", "")
if ip:
    print(f"http://{ip}")
    sys.exit(0)
print("http://<your-server-ip>")
PYEOF
}

# Earlier releases let self-update and a promote write the credentials banner
# into log files the console shows. Blank those passwords out. Rewritten in
# place (not replaced): the running self-update has its log open for append.
secrets_scrub_logs() {
  local log_dir="${VIBE_LOG_DIR:-${VIBE_DIR}/logs}"
  [[ -d "$log_dir" ]] || return 0
  python3 - "$log_dir" "$VIBE_ENV_SHARED" <<'PYEOF' || true
import glob, os, sys
log_dir, env = sys.argv[1:3]
want = ("CONSOLE_ADMIN_PASSWORD", "SETTINGS_ENCRYPTION_KEY", "DUPLICATI_PASSPHRASE",
        "DUPLICATI__WEBSERVICE_PASSWORD", "PORTAINER_ADMIN_PASSWORD")
secrets = []
try:
    with open(env) as f:
        for line in f:
            k, eq, v = line.rstrip("\n").partition("=")
            if eq and k in want and len(v) >= 8:
                secrets.append(v.encode())
except OSError:
    sys.exit(0)
for p in glob.glob(os.path.join(log_dir, "self-update.log*")) + glob.glob(os.path.join(log_dir, "host-actions", "*.log")):
    try:
        with open(p, "r+b") as f:
            old = new = f.read()
            for s in secrets:
                new = new.replace(s, b"[removed]")
            if new != old:
                f.seek(0); f.write(new); f.truncate()
    except OSError:
        pass
PYEOF
}

# Write /opt/vibe/CREDENTIALS.txt with the human-readable subset of
# secrets. This is the file the customer reads on first login. Crypto
# secrets (JWT_SECRET, ENCRYPTION_KEY, DB_PASSWORD) are deliberately NOT
# included — those are container-internal and the operator never needs
# them.
#
# Args:
#   $1 server URL hint (e.g. "http://<your-server-ip>" or "https://firm.com").
#      When omitted, derived from /opt/vibe/state.json — lets callers like
#      lib/enable-app.sh refresh the file without re-implementing bootstrap's
#      URL-resolution logic.
secrets_write_credentials() {
  local server_url="${1:-}"
  [[ -z "$server_url" ]] && server_url="$(_server_url_from_state)"
  local user pass tmp ts

  user="$(secrets_get CONSOLE_ADMIN_USER)"
  pass="$(secrets_get CONSOLE_ADMIN_PASSWORD)"
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

  # Duplicati settings-DB encryption key. CRITICAL for disaster recovery:
  # if the operator restores /opt/vibe/data/duplicati from a backup but
  # has lost this key, Duplicati can't decrypt its own settings DB and
  # all configured backup jobs are unrecoverable. Surface it in
  # CREDENTIALS.txt so it gets archived alongside other login secrets.
  local dup_key dup_pass dup_web_pw portainer_pw
  dup_key="$(secrets_get SETTINGS_ENCRYPTION_KEY)"
  [[ -z "$dup_key" ]] && dup_key="(not yet generated — re-run bootstrap)"
  dup_pass="$(secrets_get DUPLICATI_PASSPHRASE)"
  [[ -z "$dup_pass" ]] && dup_pass="(not yet generated — re-run bootstrap)"
  dup_web_pw="$(secrets_get DUPLICATI__WEBSERVICE_PASSWORD)"
  [[ -z "$dup_web_pw" ]] && dup_web_pw="(not yet generated — re-run bootstrap)"
  portainer_pw="$(secrets_get PORTAINER_ADMIN_PASSWORD)"
  [[ -z "$portainer_pw" ]] && portainer_pw="(not yet generated — re-run bootstrap)"

  if [[ -z "$user" || -z "$pass" ]]; then
    die "console admin credentials missing from $VIBE_ENV_SHARED — re-run bootstrap"
  fi

  tmp="$(mktemp "${VIBE_CREDS_FILE}.XXXXXX")"
  chmod 600 "$tmp"

  # Best-effort detection of LAN + Tailscale IPs for the emergency-access
  # section. Both fall back to a placeholder when unavailable.
  # _host_ip_effective prefers state.config.host_ip so CREDENTIALS.txt
  # doesn't print a 172.x address the operator's browser can't reach —
  # lib/enable-app.sh calls this from inside the console container, where
  # probing the interfaces returns the container's own vibe_net IP.
  local lan_ip ts_ip
  lan_ip="$(_host_ip_effective)"
  [[ -z "$lan_ip" ]] && lan_ip="<your-server-ip>"
  if command -v tailscale >/dev/null 2>&1; then
    ts_ip="$(tailscale ip -4 2>/dev/null | head -1)"
  fi
  [[ -z "${ts_ip:-}" ]] && ts_ip="N/A (Tailscale not configured)"

  # Emergency-port table, generated from the manifests rather than
  # hardcoded. The previous hardcoded list drifted as apps came and went
  # — it was missing Calculators (5174) and TX-Converter (5175), so the
  # operator's canonical credentials file didn't mention those fallback
  # URLs at all. Mirrors the frontends lib/render-haproxy.sh emits:
  # top-level emergencyPort, or one line per subdomains[] entry that
  # declares its own. Apps with no emergencyPort (e.g. vibe-1099 today)
  # correctly produce no line.
  local app_emergency_lines
  app_emergency_lines="$(python3 - "${APPLIANCE_DIR:-/opt/vibe/appliance}/console/manifests" "$lan_ip" <<'PYEOF' 2>/dev/null || true
import json, os, sys
manifests_dir, lan_ip = sys.argv[1:3]
rows = []
try:
    names = sorted(os.listdir(manifests_dir))
except OSError:
    names = []
for fname in names:
    if not fname.endswith(".json") or fname.startswith("_"):
        continue
    try:
        m = json.load(open(os.path.join(manifests_dir, fname)))
    except Exception:
        continue
    label = m.get("displayName") or m.get("slug", fname[:-5])
    subs = m.get("subdomains") or []
    if subs:
        for s in subs:
            port = s.get("emergencyPort")
            if not isinstance(port, int) or isinstance(port, bool):
                continue
            suffix = s.get("audience") or s.get("name") or ""
            rows.append((port, f"{label} ({suffix})" if suffix else label))
    else:
        port = m.get("emergencyPort")
        if isinstance(port, int) and not isinstance(port, bool):
            rows.append((port, label))
for port, label in sorted(rows):
    print(f"  http://{lan_ip}:{port}   {label}")
PYEOF
)"
  if [[ -z "$app_emergency_lines" ]]; then
    app_emergency_lines="  (could not read console/manifests — see the admin console's Emergency Access panel)"
  fi

  # Per-app first-login credentials. lib/enable-app.sh re-runs this
  # function after every successful enable precisely so that app
  # passwords the APPLIANCE generates (rather than bakes into a
  # manifest) reach the operator's one archived file — but until now
  # nothing here read them, so the promise in those manifests was
  # false and the values lived only in /opt/vibe/env/<slug>.env.
  #
  # Manifest-driven, no per-app branching: any manifest whose
  # firstLogin block names a `passwordEnvKey` gets its live value read
  # out of the rendered env file at write time; a static `password`
  # is printed as-is. Apps that are not enabled are skipped — their
  # env file may not exist yet, and an unenabled app has no login.
  local app_login_lines
  app_login_lines="$(python3 - \
      "${APPLIANCE_DIR:-/opt/vibe/appliance}/console/manifests" \
      "$VIBE_ENV_DIR" "$VIBE_STATE_FILE" <<'PYEOF' 2>/dev/null || true
import json, os, sys
manifests_dir, env_dir, state_path = sys.argv[1:4]

try:
    apps_state = (json.load(open(state_path)).get("apps") or {})
except Exception:
    apps_state = {}


def env_value(slug, key):
    """First assignment of `key` in the app's rendered env file."""
    path = os.path.join(env_dir, f"{slug}.env")
    try:
        with open(path) as f:
            for raw in f:
                line = raw.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                k, v = line.split("=", 1)
                if k.strip() == key:
                    return v
    except OSError:
        pass
    return ""


rows = []
try:
    names = sorted(os.listdir(manifests_dir))
except OSError:
    names = []
for fname in names:
    if not fname.endswith(".json") or fname.startswith("_"):
        continue
    try:
        m = json.load(open(os.path.join(manifests_dir, fname)))
    except Exception:
        continue
    slug = m.get("slug") or fname[:-5]
    if not (apps_state.get(slug) or {}).get("enabled"):
        continue
    fl = m.get("firstLogin") or {}
    if fl.get("type") in (None, "no-auth", "none", "setup-wizard"):
        continue
    key = fl.get("passwordEnvKey")
    password = env_value(slug, key) if key else (fl.get("password") or "")
    if not password:
        # Declared but unreadable — say so rather than printing a blank
        # line the operator would read as "no password needed".
        password = f"(not found in {slug}.env — re-run the app's Enable)"
    rows.append((m.get("displayName") or slug, fl.get("username") or "(see the app)", password))

for label, user, pw in rows:
    print(f"  {label}")
    print(f"    Username:  {user}")
    print(f"    Password:  {pw}")
    print()
PYEOF
)"
  if [[ -z "$app_login_lines" ]]; then
    app_login_lines="  (no enabled app declares default credentials — check the admin console's First-login panel)"
  fi

  # Vibe Auth break-glass admins (D12): lib/identity.sh stores each
  # product's vibe-breakglass password in vibe-auth.env as
  # VIBE_BREAKGLASS_PASSWORD_<SLUG>. Archive them here so the operator's
  # printed copy covers emergency access when SSO is down.
  local breakglass_lines=""
  if [[ -f "${VIBE_ENV_DIR}/vibe-auth.env" ]]; then
    breakglass_lines="$(python3 - "${VIBE_ENV_DIR}/vibe-auth.env" "${APPLIANCE_DIR:-/opt/vibe/appliance}/console/manifests" <<'PYEOF' 2>/dev/null || true
import json, os, sys
mdir = sys.argv[2] if len(sys.argv) > 2 else ""
def identifier(slug):
    # Products that sign people in by email and validate the field as an
    # email reject the bare username; their manifest names the address.
    try:
        sso = (json.load(open(os.path.join(mdir, slug + ".json"))).get("sso") or {})
        return sso.get("breakglassIdentifier") or "vibe-breakglass"
    except Exception:
        return "vibe-breakglass"
rows = []
for raw in open(sys.argv[1]):
    line = raw.strip()
    if line.startswith("VIBE_BREAKGLASS_PASSWORD_") and "=" in line:
        k, v = line.split("=", 1)
        if v:
            slug = k[len("VIBE_BREAKGLASS_PASSWORD_"):].lower().replace("_", "-")
            rows.append((slug, v))
def display(slug):
    try:
        return json.load(open(os.path.join(mdir, slug + ".json"))).get("displayName") or slug
    except Exception:
        return slug
for slug, pw in rows:
    print(f"  {display(slug)} ({slug})")
    print(f"    Sign in as: {identifier(slug)}   (at the app's /login/local page)")
    print(f"    Password:   {pw}")
    print(f"    Check it:   sudo vibe identity breakglass-status {slug}")
    print()
PYEOF
)"
  fi
  if [[ -n "$breakglass_lines" ]]; then
    app_login_lines="${app_login_lines}

  --- Vibe Auth break-glass local admins (use only when single sign-on is down) ---
${breakglass_lines}"
  fi

  cat >"$tmp" <<EOF
================================================================
 Vibe Appliance — credentials
================================================================
Generated: ${ts}

Console admin
  URL:       ${server_url}/admin
  Username:  ${user}
  Password:  ${pass}

This file is mode 600 and stored at: ${VIBE_CREDS_FILE}

ROTATING SECRETS
  sudo /opt/vibe/appliance/bootstrap.sh --reset-env
  Safe on a live install: the data-bound secrets (POSTGRES_PASSWORD,
  ENCRYPTION_KEY, SETTINGS_ENCRYPTION_KEY, DUPLICATI_PASSPHRASE) are
  preserved so the database, encrypted app data, and existing backups
  stay readable. Everything else (JWT secrets, admin passwords, API
  keys) is rotated; re-open this file afterwards for the new values.
  It also clears the settings saved under Configuration (email, network,
  AI keys, Cloudflare). The old files stay next to the new ones as
  ${VIBE_ENV_DIR}/*.env.bak.<date>; copy back what you still need.
  Rotating the preserved keys themselves is deliberate manual surgery —
  ask before attempting it.

NEXT STEPS
  Open ${server_url}/        — public landing page
  Open ${server_url}/admin   — admin console (use credentials above)

================================================================
 EMERGENCY ACCESS (Phase 8.5 — staff fallback when primary routing fails)
================================================================
Plain-HTTP ports on this server, gated by UFW to LAN + Tailscale only.
Use these when DNS, certs, or Caddy is broken and the apps themselves
are still running. Browsers will warn that the connection is insecure —
that's expected.

  Server LAN IP:        ${lan_ip}
  Server Tailscale IP:  ${ts_ip}

Canonical port assignments (active only when the matching app is enabled):
${app_emergency_lines}
Infra fallback ports (admin tools — always-up with the core stack):
  http://${lan_ip}:5197   Portainer (container management)
  http://${lan_ip}:5198   Duplicati (backup configuration)
  https://${lan_ip}:9090  Cockpit (host management; self-signed cert)

  http://127.0.0.1:5199   HAProxy stats UI (loopback only; SSH-tunnel
                          to access for diagnostics)

For live per-app status, open the admin console "Emergency Access"
panel at ${server_url}/admin.

================================================================
 PER-APP FIRST LOGIN (enabled apps only)
================================================================
Sign in with these the first time you open each app, then change the
password inside the app. Values are read live from /opt/vibe/env/ at
the moment this file was written — re-run bootstrap.sh (or enable
another app) to refresh it.

${app_login_lines}
================================================================
 DUPLICATI (backup configuration UI)
================================================================
URL:           http://${lan_ip}:5198/
Web username:  admin

Duplicati is admin tooling and is deliberately NOT routed on the public
domain — reach it from the LAN or over Tailscale on the port above.
(Its bundle ships absolute asset paths that don't survive Caddy's
path-prefix rewrite, which is why there is no ${server_url}/backup/ —
the admin console links to this same host:port form.)
Web password:  ${dup_web_pw}

Backup-job AES-256 passphrase — type this into the destination form
when creating a backup job. Same passphrase for every backup; rotating
it invalidates existing archives.

  DUPLICATI_PASSPHRASE: ${dup_pass}

Settings-DB encryption key — required since Duplicati 2.1, encrypts
the container's internal settings database. The container reads it
from \$SETTINGS_ENCRYPTION_KEY at startup.

  SETTINGS_ENCRYPTION_KEY: ${dup_key}

⚠ KEEP THESE VALUES OFF-MACHINE.
  If the host is destroyed and you restore /opt/vibe/data/duplicati
  from an off-host backup but have lost the encryption key, the
  settings DB cannot be decrypted and every configured backup job
  is gone. The passphrase is needed to read the actual archive
  contents. Both live in /opt/vibe/env/shared.env (mode 600) —
  losing the host loses them with it.

  This file is the canonical record. Print it, save it to a password
  manager, or store it in a sealed envelope alongside any other
  recovery credentials.

================================================================
 PORTAINER (container management UI)
================================================================
URL:       http://${lan_ip}:5197/
Username:  admin
Password:  ${portainer_pw}

Like Duplicati, Portainer is admin tooling and is not published on the
public domain — reach it from the LAN or over Tailscale on the port
above. The admin console links to this same host:port form.

Pre-seeded by lib/secrets.sh into /opt/vibe/data/portainer/.admin-pw
(plain text — Portainer hashes it itself). If you've already created
an admin manually, or if a previous bootstrap seeded a wrong value,
Portainer's --admin-password-file is ignored once an admin user
exists. To force-reapply this password, run:

  sudo docker compose -f /opt/vibe/appliance/docker-compose.yml stop portainer
  sudo rm -f /opt/vibe/data/portainer/portainer.db
  sudo /opt/vibe/appliance/bootstrap.sh

This loses Portainer's stack registrations and environment list (your
containers and volumes are untouched — Portainer just rediscovers
them on first login).
================================================================
EOF

  mv "$tmp" "$VIBE_CREDS_FILE"
  chmod 600 "$VIBE_CREDS_FILE"

  log_info "credentials file written" path="$VIBE_CREDS_FILE"
}

# secrets_standby_token_ensure
#   Vibe Standby's control token: what the `standby` container presents to
#   the console's /api/v1/standby-control routes. Whoever holds it can stop
#   every app, start the tunnel and queue root host actions, so it must
#   not sit in shared.env, which every container loads as its environment.
#   It is kept in ${VIBE_DIR}/standby/local/control.token (0600, root):
#   the console and the standby service run as root and read the file; no
#   app container mounts that directory. `local/` is never captured or
#   restored, so each box keeps its own token through a promote.
#
#   Idempotent. An install made before this moved carries the token in
#   shared.env: that value is moved into the file (so the running pair of
#   services keeps agreeing) and the line is removed.
#   Reverse: delete the file; the next bootstrap generates a new one.
secrets_standby_token_ensure() {
  local dir="${VIBE_DIR}/standby/local" file old=""
  file="${dir}/control.token"
  mkdir -p "${VIBE_DIR}/standby"
  install -d -m 700 "$dir"
  if [[ -f "$VIBE_ENV_SHARED" ]]; then
    old="$(grep -m1 '^STANDBY_CONTROL_TOKEN=' "$VIBE_ENV_SHARED" 2>/dev/null | cut -d= -f2- || true)"
    old="${old#\"}"; old="${old%\"}"; old="${old#\'}"; old="${old%\'}"
  fi
  if [[ ! -s "$file" ]]; then
    local value="$old"
    if [[ ! "$value" =~ ^[A-Za-z0-9]{32,}$ ]]; then
      value="$(openssl rand -hex 32)" || die "could not generate the Vibe Standby control token (openssl failed)." \
        "Check openssl is installed: openssl version — then re-run: sudo bash ${APPLIANCE_DIR}/bootstrap.sh"
    fi
    ( umask 077; printf '%s\n' "$value" > "${file}.tmp" ) && mv -f "${file}.tmp" "$file" \
      || die "could not write $file." "Check free disk and permissions: df -h ${VIBE_DIR}; ls -ld $dir — then re-run bootstrap."
  fi
  chmod 600 "$file"
  if [[ -n "$old" || "$(grep -c '^STANDBY_CONTROL_TOKEN=' "$VIBE_ENV_SHARED" 2>/dev/null || true)" != "0" ]] && [[ -f "$VIBE_ENV_SHARED" ]]; then
    # Temp file + rename: this file holds every core secret.
    local tmp="${VIBE_ENV_SHARED}.standby-token.$$"
    ( umask 077; grep -v '^STANDBY_CONTROL_TOKEN=' "$VIBE_ENV_SHARED" > "$tmp" || true ) \
      && chmod --reference="$VIBE_ENV_SHARED" "$tmp" 2>/dev/null; mv -f "$tmp" "$VIBE_ENV_SHARED" \
      || log_warn "could not remove STANDBY_CONTROL_TOKEN from shared.env; it is no longer used, but every container can still read it" \
           "fix:sudo sed -i '/^STANDBY_CONTROL_TOKEN=/d' $VIBE_ENV_SHARED && sudo bash ${APPLIANCE_DIR}/bootstrap.sh"
  fi
}
