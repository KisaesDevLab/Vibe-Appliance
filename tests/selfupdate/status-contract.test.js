// tests/selfupdate/status-contract.test.js
//
// The self-update status file is a CONTRACT between three parties that
// never run in the same process:
//   - lib/self-update.sh writes it, detached on the host
//   - console/server.js serves it verbatim
//   - console/ui/static/settings.js renders it, across a console restart
//
// Nothing type-checks that boundary, and the failure is silent: rename a
// field in the script and the UI quietly renders `undefined` at exactly
// the moment an operator is watching their appliance restart. These
// tests run the script's REAL status writer and assert the shape the UI
// actually consumes.

'use strict';

const test = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { execFileSync } = require('node:child_process');

const REPO = path.resolve(__dirname, '..', '..');
const SCRIPT = path.join(REPO, 'lib', 'self-update.sh');

// Pull the python block out of write_status() and run it with the same
// environment the shell hands it.
function runWriteStatus(env) {
  const src = fs.readFileSync(SCRIPT, 'utf8');
  const m = src.match(/python3 -c '\n([\s\S]*?)\n' > "\$tmp"/);
  assert.ok(m, 'write_status python block not found in self-update.sh');
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-su-'));
  const py = path.join(dir, 'ws.py');
  fs.writeFileSync(py, m[1]);
  const out = execFileSync('python3', [py], {
    encoding: 'utf8',
    env: {
      ...process.env,
      RUN_ID: 'r1', STATE: 'running', PHASE: 'bootstrap', MSG: 'Applying…',
      ERR: '', STARTED: '2026-07-30T00:00:00Z', FINISHED: '',
      FROM: 'a'.repeat(40), TO: 'b'.repeat(40),
      FROMV: '1.0.0', TOV: '1.1.0',
      ROLLBACK: 'sudo bash /opt/vibe/appliance/lib/release-channel.sh rollback', LOGF: '/opt/vibe/logs/self-update.log',
      ...env,
    },
  });
  return JSON.parse(out);
}

// Every field settings.js reads off `status`. Keep in sync deliberately:
// adding a read here without the script emitting it is the bug this
// file exists to catch.
const UI_READS = [
  'state', 'phase', 'message', 'error',
  'started_at', 'from_sha', 'to_sha', 'from_version', 'to_version', 'rollback_cmd',
];

test('status file carries every field the UI renders', () => {
  const s = runWriteStatus({});
  for (const k of UI_READS) {
    assert.ok(Object.prototype.hasOwnProperty.call(s, k),
      `status file is missing "${k}", which settings.js renders`);
  }
});

test('status JSON is valid and terminal states carry finished_at', () => {
  const running = runWriteStatus({ STATE: 'running', FINISHED: '' });
  assert.equal(running.state, 'running');
  assert.equal(running.finished_at, null, 'a running job has not finished');

  const done = runWriteStatus({
    STATE: 'success', PHASE: 'done', FINISHED: '2026-07-30T00:01:00Z',
  });
  assert.equal(done.state, 'success');
  assert.equal(done.finished_at, '2026-07-30T00:01:00Z');
});

test('empty strings normalise to null, not ""', () => {
  // The UI does truthiness checks (`s.error ? ... : ...`). An empty
  // string is falsy in JS so this is not load-bearing today — but it
  // makes `error: ""` vs `error: null` unambiguous for anything reading
  // the file directly, including an operator with `cat`.
  const s = runWriteStatus({ ERR: '', FROM: '', TO: '', FROMV: '', TOV: '', ROLLBACK: '' });
  assert.equal(s.error, null);
  assert.equal(s.from_version, null);
  assert.equal(s.to_version, null);
  assert.equal(s.from_sha, null);
  assert.equal(s.to_sha, null);
  assert.equal(s.rollback_cmd, null);
});

test('a failed run still surfaces a rollback command', () => {
  // The single most important field on the failure path: it is the only
  // thing standing between a novice operator and an appliance they
  // cannot get back.
  const s = runWriteStatus({
    STATE: 'failed', PHASE: 'bootstrap', MSG: 'The update downloaded but failed to install.',
    ERR: 'bootstrap.sh returned an error.', FINISHED: '2026-07-30T00:02:00Z',
  });
  assert.equal(s.state, 'failed');
  assert.ok(s.rollback_cmd && /release-channel\.sh rollback|git reset --hard/.test(s.rollback_cmd),
    'failure status must include a runnable rollback command');
  assert.ok(s.error, 'failure status must explain what went wrong');
});

test('settings.js reads no status field the script does not write', () => {
  const ui = fs.readFileSync(
    path.join(REPO, 'console', 'ui', 'static', 'settings.js'), 'utf8');
  // Scope to the self-update panel so unrelated `s.` uses elsewhere in
  // the file don't produce phantom matches.
  const start = ui.indexOf('function renderSelfUpdateRow');
  assert.ok(start !== -1, 'renderSelfUpdateRow not found');
  const panel = ui.slice(start, ui.indexOf('\n  async function pruneImages', start));
  const written = new Set(Object.keys(runWriteStatus({})));
  // Match any identifier shape, not just snake_case. Scoping this to
  // /[a-z_]+/ let a camelCase rename (s.rollback_cmd -> s.rollbackCmd)
  // slip through silently — the exact drift this test exists to catch.
  const read = new Set([...panel.matchAll(/\bs\.([A-Za-z_][A-Za-z0-9_]*)\b/g)].map(m => m[1]));
  for (const k of read) {
    assert.ok(written.has(k),
      `settings.js reads status."${k}" but self-update.sh never writes it`);
  }
});

// An app the update retired (bootstrap's _retire_removed_apps) is not
// brought back by the OLDER release's bootstrap after a rollback, so the
// rollback command must re-enable it by name.
test('the rollback command re-enables apps the update retired', () => {
  const src = fs.readFileSync(SCRIPT, 'utf8');
  const start = src.indexOf('\n_retired_slugs() {');
  assert.ok(start >= 0, '_retired_slugs not found in self-update.sh');
  const fn = src.slice(start + 1, src.indexOf('\n}\n', start) + 3);
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-su-ret-'));
  fs.writeFileSync(path.join(dir, 'state.json'), JSON.stringify({ apps: {
    'vibe-connect': { enabled: false, retired: 'removed' },
    'vibe-tb': { enabled: true },
    'vibe-old': { enabled: true, retired: 'restored since' },
  } }));
  const out = execFileSync('bash', ['-c', `VIBE_DIR="${dir}"\n${fn}\n_retired_slugs`], { encoding: 'utf8' });
  assert.deepEqual(out.trim().split('\n'), ['vibe-connect']);
  assert.match(src, /rollback\+=" && sudo bash \$\{APPLIANCE_DIR\}\/lib\/enable-app\.sh \$\{slug\}"/);
  assert.match(src, /done < <\(_retired_slugs\)/);
});

// The real write_status, against a git repo standing in for the appliance:
// a retired app is re-enabled by the rollback only when the commit being
// rolled back to still ships its manifest, and a tunnel box gets its
// connector brought back (pre-v0.5.0 bootstrap sweeps it).
test('rollback command: re-enable only apps the target ships; restore the tunnel connector', () => {
  const src = fs.readFileSync(SCRIPT, 'utf8');
  const grab = (name) => {
    const s = src.indexOf(`\n${name}() {`);
    assert.ok(s >= 0, `${name} not found`);
    // Up to the next top-level function, then back to its closing brace:
    // write_status embeds Python whose dict closes with a column-0 "}".
    const rest = src.slice(s + 1);
    const next = rest.slice(1).search(/\n[A-Za-z_][A-Za-z0-9_]*\(\) \{/);
    const chunk = next < 0 ? rest : rest.slice(0, next + 1);
    return chunk.slice(0, chunk.lastIndexOf('\n}\n') + 3);
  };
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-su-rb-'));
  const app = path.join(dir, 'appliance');
  fs.mkdirSync(path.join(app, 'console', 'manifests'), { recursive: true });
  fs.mkdirSync(path.join(dir, 'env'));
  const git = (...a) => execFileSync('git', ['-C', app, '-c', 'user.email=t@t', '-c', 'user.name=t', ...a], { encoding: 'utf8' }).trim();
  git('init', '-q');
  fs.writeFileSync(path.join(app, 'console', 'manifests', 'vibe-connect.json'), '{}');
  git('add', '.'); git('commit', '-qm', 'old');
  const withConnect = git('rev-parse', 'HEAD');
  fs.rmSync(path.join(app, 'console', 'manifests', 'vibe-connect.json'));
  fs.writeFileSync(path.join(app, 'console', 'manifests', 'vibe-tb.json'), '{}');
  git('add', '-A'); git('commit', '-qm', 'new');
  const withoutConnect = git('rev-parse', 'HEAD');
  fs.writeFileSync(path.join(dir, 'state.json'), JSON.stringify({ apps: { 'vibe-connect': { enabled: false, retired: 'removed' } } }));
  const status = path.join(dir, 'status.json');
  const rollbackFor = (from, tunnel) => {
    fs.writeFileSync(path.join(dir, 'env', 'appliance.env'), `CLOUDFLARE_TUNNEL_ENABLED=${tunnel ? '"true"' : 'false'}\n`);
    execFileSync('bash', ['-c', [
      `VIBE_DIR="${dir}"; APPLIANCE_DIR="${app}"; STATUS_FILE="${status}"; LOG_FILE=/dev/null`,
      `RUN_ID=r; STARTED_AT=s; FROM_SHA="${from}"; TO_SHA=x`,
      // The git channel's ROLLBACK_CMD, as _selfupdate_git sets it.
      `ROLLBACK_CMD="cd ${app} && sudo git reset --hard ${from} && sudo bash ${app}/bootstrap.sh"`,
      grab('_tunnel_enabled'), grab('_retired_slugs'), grab('write_status'),
      'write_status failed bootstrap msg err',
    ].join('\n')], { encoding: 'utf8' });
    return JSON.parse(fs.readFileSync(status, 'utf8')).rollback_cmd;
  };
  const back = rollbackFor(withConnect, false);
  assert.match(back, /git reset --hard [0-9a-f]+/);
  assert.match(back, /lib\/enable-app\.sh vibe-connect/);
  assert.doesNotMatch(back, /cloudflared-up/);
  const later = rollbackFor(withoutConnect, true);
  assert.doesNotMatch(later, /enable-app\.sh vibe-connect/, 'target does not ship it');
  assert.match(later, /infra\/cloudflared-up\.sh$/);

  // Release channel: the live tree has no .git, so the check reads the
  // tree the rollback puts back (ROLLBACK_TREE: .prev, or the parked git
  // checkout when converting).
  const rel = path.join(dir, 'release');
  const prev = path.join(dir, 'release.prev');
  fs.mkdirSync(path.join(rel, 'console', 'manifests'), { recursive: true });
  fs.mkdirSync(path.join(prev, 'console', 'manifests'), { recursive: true });
  const releaseRollback = (tree) => {
    fs.writeFileSync(path.join(dir, 'env', 'appliance.env'), 'CLOUDFLARE_TUNNEL_ENABLED=false\n');
    execFileSync('bash', ['-c', [
      `VIBE_DIR="${dir}"; APPLIANCE_DIR="${rel}"; STATUS_FILE="${status}"; LOG_FILE=/dev/null`,
      `RUN_ID=r; STARTED_AT=s; FROM_SHA="${withConnect}"; TO_SHA=x`,
      `ROLLBACK_CMD="sudo bash ${rel}/lib/release-channel.sh rollback"; ROLLBACK_TREE="${tree}"`,
      grab('_tunnel_enabled'), grab('_retired_slugs'), grab('write_status'),
      'write_status failed bootstrap msg err',
    ].join('\n')], { encoding: 'utf8' });
    return JSON.parse(fs.readFileSync(status, 'utf8')).rollback_cmd;
  };
  assert.doesNotMatch(releaseRollback(prev), /enable-app\.sh vibe-connect/, '.prev does not ship it');
  fs.writeFileSync(path.join(prev, 'console', 'manifests', 'vibe-connect.json'), '{}');
  assert.match(releaseRollback(prev), /release-channel\.sh rollback && sudo bash .*\/lib\/enable-app\.sh vibe-connect$/);
});

test('the release channel names the tree its rollback restores', () => {
  const src = fs.readFileSync(SCRIPT, 'utf8');
  assert.match(src, /ROLLBACK_TREE="\$RC_BACKUP"/);
  assert.match(src, /ROLLBACK_TREE="\$RC_PREV"/);
});
