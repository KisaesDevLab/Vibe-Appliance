// manifest.health_extra[].advisory: a tier the app degrades without (the
// OpenTax engine behind Vibe 1040) must warn, never fail an enable or roll
// back an update. The real _wait_for_extra_health from update.sh and
// lib/enable-app.sh runs here against a stubbed probe and clock.
'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync } = require('child_process');

const REPO = path.resolve(__dirname, '..', '..');

function fnBody(src, name) {
  const start = src.indexOf(`\n${name}() {`);
  assert.ok(start >= 0, `${name} not found`);
  const end = src.indexOf('\n}\n', start);
  return src.slice(start + 1, end + 3);
}

// extras: health_extra entries; healthy: upstreams whose probe answers 200.
function run(file, extras, healthy) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'vb-hx-'));
  const manifest = path.join(root, 'm.json');
  fs.writeFileSync(manifest, JSON.stringify({ slug: 'vibe-x', health_extra: extras }));
  const src = fs.readFileSync(path.join(REPO, file), 'utf8');
  const script = `
set -uo pipefail
out="${root}/out"; : > "$out"
clock="${root}/clock"; echo 1000 > "$clock"
# Each call advances 30s, so the 60s grace window ends after a few probes.
date() { local t; t=$(cat "$clock"); echo $((t + 30)) > "$clock"; echo "$t"; }
sleep() { :; }
log_step() { :; }; log_ok() { echo "ok $1" >> "$out"; }
log_warn() { echo "warn $1" >> "$out"; }; log_error() { echo "error $1" >> "$out"; }
probe_health_200() { case "$1" in ${healthy.map((h) => `*${h}*`).join('|') || '__none__'}) return 0;; esac; return 1; }
${fnBody(src, '_manifest_field')}
${fnBody(src, '_wait_for_extra_health')}
_wait_for_extra_health vibe-x "${manifest}"
echo "rc=$?" >> "$out"
`;
  const r = spawnSync('bash', ['-c', script], { encoding: 'utf8' });
  assert.equal(r.status, 0, r.stderr);
  return fs.readFileSync(path.join(root, 'out'), 'utf8');
}

for (const file of ['update.sh', 'lib/enable-app.sh']) {
  test(`${file}: an advisory tier that never answers warns and passes`, () => {
    const out = run(file, [{ name: 'engine', upstream: 'eng:8230', path: '/health', advisory: true }], []);
    assert.match(out, /^warn vibe-x\/engine did not answer/m);
    assert.doesNotMatch(out, /^error/m);
    assert.match(out, /rc=0/);
  });

  test(`${file}: a required tier that never answers still fails`, () => {
    const out = run(file, [
      { name: 'engine', upstream: 'eng:8230', path: '/health', advisory: true },
      { name: 'gw', upstream: 'gw:4000', path: '/health' },
    ], []);
    assert.match(out, /^error vibe-x\/gw did not answer/m);
    assert.match(out, /rc=1/);
  });

  test(`${file}: healthy tiers pass either way`, () => {
    const out = run(file, [
      { name: 'engine', upstream: 'eng:8230', path: '/health', advisory: true },
      { name: 'gw', upstream: 'gw:4000', path: '/health' },
    ], ['eng:8230', 'gw:4000']);
    assert.match(out, /^ok vibe-x\/engine is healthy/m);
    assert.match(out, /^ok vibe-x\/gw is healthy/m);
    assert.match(out, /rc=0/);
  });
}

test('the OpenTax engine is an advisory health_extra target of Vibe 1040', () => {
  const m = JSON.parse(fs.readFileSync(path.join(REPO, 'console', 'manifests', 'vibe-1040.json'), 'utf8'));
  const e = (m.health_extra || []).find((x) => x.name === 'opentax');
  assert.ok(e, 'vibe-1040 declares the opentax health_extra target');
  assert.equal(e.advisory, true, 'a broken engine must not roll back a good 1040 update');
});
