// An app the appliance no longer ships (lib/retired-apps.txt, manifest
// deleted) but that state.json still marks enabled is marked disabled by
// bootstrap.sh phase_apps before the re-enable, so bootstrap, doctor and a
// Vibe Standby promote stop trying to run it. The real phase_apps and
// _retire_removed_apps run here against stub enable_app / prune_orphans.
'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { execFileSync } = require('child_process');

const REPO = path.resolve(__dirname, '..', '..');

function fnBody(src, name) {
  const start = src.indexOf(`\n${name}() {`);
  assert.ok(start >= 0, `${name} not found in bootstrap.sh`);
  const end = src.indexOf('\n}\n', start);
  return src.slice(start + 1, end + 3);
}

// apps: { slug: { enabled, manifest } }; retired: lines for retired-apps.txt
function setup(apps, retired, applianceEnv) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'vb-retire-'));
  const man = path.join(root, 'appliance', 'console', 'manifests');
  fs.mkdirSync(man, { recursive: true });
  fs.mkdirSync(path.join(root, 'appliance', 'lib'), { recursive: true });
  const state = { apps: {} };
  for (const [slug, a] of Object.entries(apps)) {
    if (a.manifest) fs.writeFileSync(path.join(man, `${slug}.json`), JSON.stringify({ slug }));
    state.apps[slug] = { enabled: a.enabled, status: 'running', ...(a.retired ? { retired: a.retired } : {}) };
  }
  fs.writeFileSync(path.join(root, 'state.json'), JSON.stringify(state));
  if (applianceEnv != null) fs.writeFileSync(path.join(root, 'appliance.env'), applianceEnv);
  fs.writeFileSync(path.join(root, 'appliance', 'lib', 'retired-apps.txt'),
    '# comment\n\n' + retired.join('\n') + '\n');
  return root;
}

function run(root) {
  const src = fs.readFileSync(path.join(REPO, 'bootstrap.sh'), 'utf8');
  const script = `
set -euo pipefail
calls="${root}/calls"; : > "$calls"
log_set_phase() { :; }; log_info() { :; }; log_step() { :; }; log_ok() { :; }
log_warn() { echo "warn $1" >> "$calls"; }
state_standby_mode() { return 1; }
prune_orphans() { echo "prune" >> "$calls"; }
_state_app_set() { echo "state $*" >> "$calls"; }
enable_app() { echo "enable $1" >> "$calls"; }
secrets_set_kv_appliance() { echo "setenv $1=$2" >> "$calls"; }
VIBE_STATE_FILE="${root}/state.json"; APPLIANCE_DIR="${root}/appliance"; VIBE_LOG_DIR="${root}"; VIBE_DIR="${root}"; VIBE_ENV_APPLIANCE="${root}/appliance.env"
${fnBody(src, '_retire_removed_apps')}
${fnBody(src, '_retire_unregister_identity')}
${fnBody(src, '_enable_apps_by_level')}
${fnBody(src, 'phase_apps')}
phase_apps
`;
  execFileSync('bash', ['-c', script], { env: { ...process.env, VIBE_PARALLEL_APPS: '0' } });
  return {
    calls: fs.readFileSync(path.join(root, 'calls'), 'utf8').trim().split('\n').filter(Boolean),
    state: JSON.parse(fs.readFileSync(path.join(root, 'state.json'), 'utf8')),
  };
}

test('a retired app with no manifest is marked disabled, kept out of the re-enable, and swept', () => {
  const root = setup({
    'vibe-gone': { enabled: true, manifest: false },
    'vibe-tb':   { enabled: true, manifest: true },
  }, ['vibe-gone\tremoved from the appliance 2026-12-06']);
  const { calls, state } = run(root);
  assert.equal(state.apps['vibe-gone'].enabled, false);
  assert.equal(state.apps['vibe-gone'].status, 'stopped');
  assert.equal(state.apps['vibe-gone'].retired, 'removed from the appliance 2026-12-06');
  assert.equal(state.apps['vibe-tb'].enabled, true, 'a shipped app is untouched');
  assert.ok(!calls.includes('enable vibe-gone'), calls.join(' | '));
  assert.ok(calls.includes('enable vibe-tb'), calls.join(' | '));
  assert.ok(calls.some((l) => l.startsWith('warn app vibe-gone is no longer part of the appliance')), calls.join(' | '));
  assert.ok(calls.includes('prune'), 'the orphan sweep removes its containers');

  // Idempotent: the second run has nothing to retire and says nothing.
  const again = run(root);
  assert.ok(!again.calls.some((l) => l.includes('vibe-gone')), again.calls.join(' | '));
});

test('a listed app that still has a manifest is never retired', () => {
  const root = setup({ 'vibe-kept': { enabled: true, manifest: true } }, ['vibe-kept\tnote']);
  const { calls, state } = run(root);
  assert.equal(state.apps['vibe-kept'].enabled, true);
  assert.equal(state.apps['vibe-kept'].retired, undefined);
  assert.ok(calls.includes('enable vibe-kept'));
});

test('when the retired app was the last one enabled, its containers are still swept', () => {
  const root = setup({ 'vibe-gone': { enabled: true, manifest: false } }, ['vibe-gone']);
  const { calls, state } = run(root);
  assert.equal(state.apps['vibe-gone'].enabled, false);
  assert.equal(state.apps['vibe-gone'].retired, 'removed from the appliance', 'default note');
  assert.ok(calls.includes('prune'), calls.join(' | '));
});

test('the shipped retired-apps list names only apps whose manifest is gone', () => {
  const lines = fs.readFileSync(path.join(REPO, 'lib', 'retired-apps.txt'), 'utf8')
    .split('\n').filter((l) => l.trim() && !l.trimStart().startsWith('#'));
  assert.ok(lines.length > 0);
  for (const l of lines) {
    const slug = l.trim().split(/\s+/)[0];
    assert.match(slug, /^[a-z0-9-]+$/, `not a slug: ${JSON.stringify(l)}`);
    assert.ok(!fs.existsSync(path.join(REPO, 'console', 'manifests', `${slug}.json`)),
      `${slug} is listed as retired but still has a manifest`);
    assert.ok(!fs.existsSync(path.join(REPO, 'apps', `${slug}.yml`)),
      `${slug} is listed as retired but still has a compose overlay`);
  }
});

test('rolling back to a release that ships the app again re-enables it', () => {
  const root = setup({ 'vibe-back': { enabled: false, manifest: true, retired: 'removed' } }, []);
  const { calls, state } = run(root);
  assert.equal(state.apps['vibe-back'].enabled, true);
  assert.equal(state.apps['vibe-back'].retired, undefined);
  assert.ok(calls.includes('enable vibe-back'), calls.join(' | '));
});

test('a retired slug is taken out of the tunnel publish list; a space-separated list line works', () => {
  const root = setup({ 'vibe-gone': { enabled: true, manifest: false }, 'vibe-tb': { enabled: true, manifest: true } },
    ['vibe-gone   note with spaces'], 'X=1\nCLOUDFLARE_TUNNEL_PUBLISH=vibe-gone,vibe-tb\n');
  const { calls, state } = run(root);
  assert.equal(state.apps['vibe-gone'].retired, 'note with spaces');
  assert.ok(calls.includes('setenv CLOUDFLARE_TUNNEL_PUBLISH=vibe-tb'), calls.join(' | '));
});

// Bash merges consecutive TABs, so with an empty "keep" list a TAB-separated
// line shifted the removed slugs into the new list. The publish list must
// end up empty and the warning must name the removed app.
test('a tunnel that published only retired apps ends with an empty publish list', () => {
  const root = setup({ 'vibe-gone': { enabled: true, manifest: false }, 'vibe-tb': { enabled: true, manifest: true } },
    ['vibe-gone   gone'], 'CLOUDFLARE_TUNNEL_PUBLISH=vibe-gone\n');
  const { calls } = run(root);
  assert.ok(calls.includes('setenv CLOUDFLARE_TUNNEL_PUBLISH='), calls.join(' | '));
  assert.ok(calls.some((c) => /no longer publishes vibe-gone/.test(c)), calls.join(' | '));
});
