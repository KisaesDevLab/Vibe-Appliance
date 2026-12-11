// lib/sentinel-module.sh _sm_ensure_installer: an existing checkout must
// move to the installer's current main before each Sentinel run. A branch
// checkout alone stays where the first clone left it (fetch moves only
// origin/main), which is how fixes pushed to the installer never reached
// a host that had cloned it once. The real function runs here against a
// local upstream repo, with the log helpers stubbed.
'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { execFileSync } = require('child_process');

const REPO = path.resolve(__dirname, '..', '..');
const posix = (p) => p.replace(/\\/g, '/');

function fnBody(src, name) {
  const start = src.indexOf(`\n${name}() {`);
  assert.ok(start >= 0, `${name} not found`);
  const end = src.indexOf('\n}\n', start);
  return src.slice(start + 1, end + 3);
}

const git = (cwd, ...args) => execFileSync('git', args, { cwd, encoding: 'utf8',
  env: { ...process.env, GIT_AUTHOR_NAME: 't', GIT_AUTHOR_EMAIL: 't@example.invalid',
         GIT_COMMITTER_NAME: 't', GIT_COMMITTER_EMAIL: 't@example.invalid' } }).trim();

function commit(dir, file, text) {
  fs.mkdirSync(path.dirname(path.join(dir, file)), { recursive: true });
  fs.writeFileSync(path.join(dir, file), text);
  git(dir, 'add', '-A');
  git(dir, 'commit', '-q', '-m', text);
  return git(dir, 'rev-parse', 'HEAD');
}

function setup() {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'sm-co-'));
  const up = path.join(root, 'upstream');
  fs.mkdirSync(up);
  git(up, 'init', '-q', '-b', 'main');
  commit(up, 'modules/module.sh', 'v1');
  const co = path.join(root, 'checkout');
  // The appliance's own clone command: shallow, one branch.
  git(root, 'clone', '-q', '--branch', 'main', '--depth', '1', 'file://' + posix(up), co);
  return { root, up, co };
}

function ensure(co, up, extra = '', arg = 'update') {
  const fn = fnBody(fs.readFileSync(path.join(REPO, 'lib', 'sentinel-module.sh'), 'utf8'), '_sm_ensure_installer');
  const script = `
log_step() { :; }
log_warn() { echo "WARN $1"; }
die() { echo "DIE $1"; exit 1; }
SENTINEL_INSTALLER_DIR="${posix(co)}"
SENTINEL_INSTALLER_REPO="file://${posix(up)}"
SENTINEL_INSTALLER_REF=main
${extra}
${fn}
_sm_ensure_installer ${arg}
`;
  return execFileSync('bash', ['-c', script], { encoding: 'utf8' });
}

test('an existing checkout moves to upstream main (install, Set up panel)', () => {
  const { up, co } = setup();
  const v2 = commit(up, 'modules/module.sh', 'v2');
  ensure(co, up);
  assert.equal(git(co, 'rev-parse', 'HEAD'), v2);
  assert.equal(fs.readFileSync(path.join(co, 'modules', 'module.sh'), 'utf8'), 'v2');
});

test('a checkout with local edits is left alone, with a warning', () => {
  const { up, co } = setup();
  const local = commit(co, 'local.txt', 'hand edit');
  commit(up, 'modules/module.sh', 'v2');
  const out = ensure(co, up);
  assert.match(out, /cannot fast-forward/);
  assert.equal(git(co, 'rev-parse', 'HEAD'), local, 'the local commit stays HEAD');
  assert.equal(fs.readFileSync(path.join(co, 'modules', 'module.sh'), 'utf8'), 'v1');
});

test('a tag ref is checked out as it is', () => {
  const { up, co } = setup();
  const v2 = commit(up, 'modules/module.sh', 'v2');
  git(up, 'tag', 'v2.0.0');
  commit(up, 'modules/module.sh', 'v3');
  ensure(co, up, 'SENTINEL_INSTALLER_REF=v2.0.0');
  assert.equal(git(co, 'rev-parse', 'HEAD'), v2);
});

test('module enable / disable leave an installed checkout where it is', () => {
  const { up, co } = setup();
  const before = git(co, 'rev-parse', 'HEAD');
  commit(up, 'modules/module.sh', 'v2');
  ensure(co, up, '', '');
  assert.equal(git(co, 'rev-parse', 'HEAD'), before);
  assert.equal(fs.readFileSync(path.join(co, 'modules', 'module.sh'), 'utf8'), 'v1');
});
