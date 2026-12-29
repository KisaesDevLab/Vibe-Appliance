// tests/enable/recovery.test.js — updating, rolling back and saving settings
// when something went wrong before. Runs the real scripts with a fake docker.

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

const DOCKER = `#!/bin/bash
echo "APP_TAG=\${APP_TAG:-} docker $*" >> "$CALLS"
case "$*" in
  "image inspect -f {{json .RepoDigests}}"*) [[ -n "\${NO_ROLLBACK_IMAGE:-}" && "$*" == *:vibe-rollback-* ]] && exit 1; echo '[]';;
  "image inspect"*) echo "x@sha256:OLD";;
  *"config --images"*) echo "ghcr.io/x/vibe-notes:\$APP_TAG";;
  "inspect --format {{.State.Status}}"*) echo running;;
  *"config --services"*) if [[ "$*" == *apps/* ]]; then printf 'caddy\\nconsole\\npostgres\\nredis\\nvibe-notes\\n'; else [ -n "\${COREFAIL:-}" ] && exit 1; printf 'caddy\\nconsole\\npostgres\\nredis\\n'; fi;;
  *"exec vibe-console"*) echo 200;;
  *pg_roles*) echo 1;;
  *psql*) cat >/dev/null;;
esac
exit 0
`;

function box(app) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-recovery-'));
  const tree = path.join(dir, 'appliance');
  for (const d of ['bin', 'env', 'logs', 'data']) fs.mkdirSync(path.join(dir, d));
  for (const d of ['lib', 'apps', 'console/manifests', 'env-templates']) fs.cpSync(path.join(REPO, d), path.join(tree, d), { recursive: true });
  for (const f of ['update.sh', 'docker-compose.yml']) fs.copyFileSync(path.join(REPO, f), path.join(tree, f));
  fs.writeFileSync(path.join(dir, 'bin', 'docker'), DOCKER, { mode: 0o755 });
  fs.writeFileSync(path.join(dir, 'env', 'shared.env'), 'POSTGRES_USER=postgres\nPOSTGRES_PASSWORD=pg\nREDIS_PASSWORD=rd\n');
  fs.writeFileSync(path.join(dir, 'env', 'appliance.env'), '');
  fs.writeFileSync(path.join(dir, 'env', 'vibe-notes.env'), 'X=1\n');
  fs.writeFileSync(path.join(dir, 'state.json'), JSON.stringify({ config: {}, apps: { 'vibe-notes': app } }));
  const calls = path.join(dir, 'calls');
  const sh = (body, env = {}) => {
    fs.writeFileSync(calls, '');
    const r = spawnSync('bash', ['-c', body], { encoding: 'utf8', cwd: tree, timeout: 60_000, env: { ...process.env, PATH: `${path.join(dir, 'bin')}${path.delimiter}${process.env.PATH}`, CALLS: fwd(calls), VIBE_DIR: fwd(dir), APPLIANCE_DIR: fwd(tree), NO_COLOR: '1', ...env } });
    return { ...r, out: r.stdout + r.stderr, calls: fs.readFileSync(calls, 'utf8') };
  };
  return { dir, tree, sh, app: () => JSON.parse(fs.readFileSync(path.join(dir, 'state.json'), 'utf8')).apps['vibe-notes'] };
}

test('update check: a new digest at the registry is recorded for the app card', () => {
  const b = box({ enabled: true, status: 'running' });
  fs.writeFileSync(path.join(b.tree, 'lib', 'ghcr_access.py'), 'print("sha256:NEW")\n');
  b.sh('bash update.sh --check vibe-notes');
  assert.equal(b.app().update_available, true);
  fs.writeFileSync(path.join(b.tree, 'lib', 'ghcr_access.py'), 'print("sha256:OLD")\n');
  b.sh('bash update.sh --check vibe-notes');
  assert.equal(b.app().update_available, false);
});

test('rollback with a cut-off database backup changes nothing', () => {
  const b = box({ enabled: true, status: 'running', image_tag: 'latest' });
  const dumps = path.join(b.dir, 'data', 'apps', 'vibe-notes', 'pre-update-backups');
  fs.mkdirSync(dumps, { recursive: true });
  const full = zlib.gzipSync(Buffer.from(Array.from({ length: 20000 }, (_, i) => `-- ${i * 7919}`).join('\n')));
  fs.writeFileSync(path.join(dumps, 'x.sql.gz'), full.subarray(0, full.length / 2));
  const r = b.sh(`bash update.sh vibe-notes --rollback --with-db=${fwd(dumps)}/x.sql.gz`);
  assert.notEqual(r.status, 0);
  assert.match(r.out, /damaged or incomplete/);
  assert.doesNotMatch(r.calls, /DROP DATABASE| stop | up /);
});

const KEY = JSON.parse(fs.readFileSync(path.join(REPO, 'console', 'manifests', 'vibe-notes.json'), 'utf8')).env.optional[0].name;
const save = (b, env) => {
  fs.writeFileSync(path.join(b.dir, 'p.json'), JSON.stringify({ user: 'a', changes: [{ scope: 'per-app:vibe-notes', key: KEY, value: 'v' }] }));
  return b.sh(`bash lib/settings-save.sh apply "${fwd(b.dir)}/p.json"`, env);
};

test('saving a setting keeps a rolled-back app on its rolled-back version', () => {
  const b = box({ enabled: true, status: 'running', image_tag: 'vibe-rollback-vibe-notes' });
  const up = save(b).calls.split('\n').filter((l) => / up /.test(l));
  assert.ok(up.length > 0);
  for (const l of up) assert.match(l, /^APP_TAG=vibe-rollback-vibe-notes .* vibe-notes$/);
});

test('saving a setting never restarts the whole stack when the service list cannot be read', () => {
  const b = box({ enabled: true, status: 'running' });
  const r = save(b, { COREFAIL: '1' });
  for (const l of r.calls.split('\n').filter((x) => / up /.test(x))) assert.match(l, / vibe-notes$/);
});

test('app_image_tag: the rollback tag from state.json, otherwise the default', () => {
  const tag = (image_tag) => box({ enabled: true, image_tag }).sh('. lib/log.sh; . lib/state.sh; . lib/compose-files.sh; app_image_tag vibe-notes latest').stdout.trim();
  assert.equal(tag('vibe-rollback-vibe-notes'), 'vibe-rollback-vibe-notes');
  assert.equal(tag('latest'), 'latest');
  assert.equal(tag('vibe-rollback-other'), 'latest');
});

test('an app\'s settings file survives a render that cannot be written', () => {
  const b = box({ enabled: true, status: 'running' });
  fs.appendFileSync(path.join(b.dir, 'env', 'shared.env'), 'JWT_SECRET=j\nENCRYPTION_KEY=e\n');
  const file = path.join(b.dir, 'env', 'vibe-1099.env');
  const render = (extra) => b.sh(`. lib/log.sh; . lib/state.sh; . lib/enable-app.sh; set -a; . "$VIBE_DIR/env/shared.env"; set +a; _state_app_set() { :; }
${extra}
set -euo pipefail
if _render_app_env vibe-1099 console/manifests/vibe-1099.json env-templates/per-app/vibe-1099.env.tmpl "$VIBE_DIR/env/vibe-1099.env"; then echo OK; else echo FAILED; fi`);
  assert.match(render('').stdout, /OK/);
  const before = fs.readFileSync(file, 'utf8');
  assert.match(before, /^MASTER_KEY=./m);
  assert.match(render('python3() { return 1; }').stdout, /FAILED/);
  assert.equal(fs.readFileSync(file, 'utf8'), before, 'with its generated keys');
});

test('re-running setup keeps a rolled-back app on its rolled-back images, without a download', () => {
  // The part of enable_app that picks the images, as bootstrap runs it.
  const src = fs.readFileSync(path.join(REPO, 'lib', 'enable-app.sh'), 'utf8').replace(/\r\n/g, '\n');
  const a = src.indexOf('  local default_tag\n  default_tag='); const z = src.indexOf('  local _pull_out\n', a);
  assert.ok(a > 0 && z > a);
  const run = (env) => box({ enabled: true, image_tag: 'vibe-rollback-vibe-notes' }).sh(`. lib/log.sh; . lib/state.sh; . lib/compose-files.sh; . lib/enable-app.sh
pick() { local slug=vibe-notes manifest=console/manifests/vibe-notes.json
${src.slice(a, z)}
echo "tag=$APP_TAG have=$_have_all"; }
VIBE_ENABLE_SKIP_PULL_IF_PRESENT=1 pick`, env).out;
  assert.match(run({}), /tag=vibe-rollback-vibe-notes have=1/);
  const gone = run({ NO_ROLLBACK_IMAGE: '1' });
  assert.match(gone, /rollback image is no longer on this box/);
  assert.match(gone, /tag=latest/);
});
