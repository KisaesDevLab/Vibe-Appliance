// Keys that enable-app.sh makes for one app and copies to another, and the
// doctor check for installs from before they existed. The real shell code,
// against a throwaway /opt/vibe.
'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { execFileSync } = require('node:child_process');

const REPO = path.resolve(__dirname, '..', '..');
const fwd = (p) => p.replace(/\\/g, '/');
const HEX = /^[0-9a-f]{64}$/;

const READER = { slug: 'reader', subdomain: 'r', env: { required: [
  { name: 'OWN_KEY', from: 'generated:hex32' }, { name: 'PEER_KEY', from: 'app:vibe-backup:VIBE_BACKUP_SUMMARY_KEY' }] } };

function box(apps) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-app-keys-'));
  for (const d of ['env', 'logs', 'app/console/manifests']) fs.mkdirSync(path.join(dir, d), { recursive: true });
  const w = (f, s) => fs.writeFileSync(path.join(dir, f), s);
  const state = (a) => w('state.json', JSON.stringify({ config: { mode: 'lan' }, apps: a }));
  state(apps);
  w('env/shared.env', 'POSTGRES_PASSWORD=pg\nREDIS_PASSWORD=rd\nJWT_SECRET=jwt\nENCRYPTION_KEY=e\n');
  w('env/appliance.env', '');
  w('app/console/manifests/reader.json', JSON.stringify(READER));
  fs.copyFileSync(path.join(REPO, 'console/manifests/vibe-backup.json'), path.join(dir, 'app/console/manifests/vibe-backup.json'));
  w('reader.tmpl', 'OWN_KEY=@OWN_KEY@\nPEER_KEY=@PEER_KEY@\n');
  const bash = (script) => execFileSync('bash', ['-c', `set -euo pipefail
export VIBE_DIR="$1" VIBE_ENV_DIR="$1/env" VIBE_STATE_FILE="$1/state.json" VIBE_LOG_DIR="$1/logs" VIBE_LOG_FILE="$1/logs/t.log"
${script}`, '_', fwd(dir)], { encoding: 'utf8' });
  const env = (slug) => Object.fromEntries((fs.existsSync(path.join(dir, `env/${slug}.env`)) ? fs.readFileSync(path.join(dir, `env/${slug}.env`), 'utf8') : '')
    .split(/\r?\n/).map((l) => /^([A-Z0-9_]+)=(.*)$/.exec(l)).filter(Boolean).map((m) => [m[1], m[2]]));
  return {
    dir, w, state, env,
    render(slug, tmpl, manifest) {
      bash(`export APPLIANCE_DIR="${fwd(REPO)}"; cd "$APPLIANCE_DIR"
. lib/log.sh; . lib/state.sh; . lib/enable-app.sh
set -a; . "$VIBE_ENV_DIR/shared.env"; set +a
_render_app_env ${slug} "${fwd(manifest)}" "${fwd(tmpl)}" "$VIBE_ENV_DIR/${slug}.env" >/dev/null 2>&1`);
      return env(slug);
    },
    doctor: () => bash(`APPLIANCE_DIR="$1/app"
_check_begin() { :; }; _check_pass() { echo "pass $1"; }; _check_warn() { echo "warn $1 | $2"; }
eval "$(sed -n '/^check_app_keys() {/,/^}/p' "${fwd(REPO)}/doctor.sh" | tr -d '\\r')"
check_app_keys`).trim(),
  };
}
const on = { enabled: true };
const backup = (b) => b.render('vibe-backup', path.join(REPO, 'env-templates/per-app/vibe-backup.env.tmpl'), path.join(REPO, 'console/manifests/vibe-backup.json'));
const reader = (b) => b.render('reader', path.join(b.dir, 'reader.tmpl'), path.join(b.dir, 'app/console/manifests/reader.json'));

test('an install from before the keys gains them, loses nothing, and keeps them', () => {
  const b = box({ 'vibe-backup': on });
  b.w('env/vibe-backup.env', 'DOCKER_HOST=tcp://x:1\nVIBE_BACKUP_TZ=America/Chicago\n');
  assert.match(b.doctor(), /^warn vibe-backup has no console key.*\| Fix: sudo vibe enable vibe-backup$/);
  const first = backup(b);
  assert.match(first.VIBE_BACKUP_CONSOLE_KEY, HEX);
  assert.match(first.VIBE_BACKUP_SUMMARY_KEY, HEX);
  assert.notEqual(first.VIBE_BACKUP_CONSOLE_KEY, first.VIBE_BACKUP_SUMMARY_KEY);
  assert.equal(first.VIBE_BACKUP_TZ, 'America/Chicago');
  assert.deepEqual(backup(b), first);
  assert.match(b.doctor(), /^pass /);
});

test('another app\'s key: blank while it is off, then copied, then followed when it changes', () => {
  const b = box({ reader: on, 'vibe-backup': { enabled: false } });
  const first = reader(b);
  assert.equal(first.PEER_KEY, '');
  assert.match(first.OWN_KEY, HEX);
  assert.match(b.doctor(), /^pass /, 'nothing to read from an app that is off');

  b.state({ reader: on, 'vibe-backup': on });
  const key = backup(b).VIBE_BACKUP_SUMMARY_KEY;
  assert.match(b.doctor(), /^warn reader does not have the key.*\| Fix: sudo vibe enable reader$/);
  const second = reader(b);
  assert.deepEqual([second.PEER_KEY, second.OWN_KEY], [key, first.OWN_KEY]);
  assert.match(b.doctor(), /^pass /);

  b.w('env/vibe-backup.env', `VIBE_BACKUP_CONSOLE_KEY=c\nVIBE_BACKUP_SUMMARY_KEY=${'n'.repeat(64)}\n`);
  assert.equal(reader(b).PEER_KEY, 'n'.repeat(64));
});
