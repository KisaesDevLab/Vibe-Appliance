// tests/bootstrap/pull-stall.test.js
//
// pull_watched (lib/compose-files.sh): an image pull whose registry
// connection hangs keeps printing the same "Downloading 13.63MB" line and
// never exits. Bootstrap, enable and update must stop it, retry, and in
// the end fail with a hint instead of hanging forever. Runs against
// stand-in pull commands with short timings.

'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const REPO = path.resolve(__dirname, '..', '..');

// `body` is a bash function body for `fake_pull`; $ROOT is a scratch dir.
function run(body, env = {}) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-pull-'));
  fs.mkdirSync(path.join(root, 'logs'));
  const out = path.join(root, 'pull.out');
  const r = spawnSync('bash', ['-c', `
    set -euo pipefail
    source "${REPO}/lib/log.sh"
    source "${REPO}/lib/compose-files.sh"
    ROOT="${root}"
    fake_pull() { ${body}
    }
    rc=0
    pull_watched "${out}" fake_pull || rc=$?
    echo "RC=$rc"
    echo "HINT=$(pull_failure_hint "${out}")"
  `], {
    encoding: 'utf8',
    timeout: 60000,
    env: {
      ...process.env, NO_COLOR: '1',
      VIBE_LOG_DIR: path.join(root, 'logs'), VIBE_LOG_FILE: path.join(root, 'logs', 't.log'),
      VIBE_PULL_STALL_SECS: '3', VIBE_PULL_POLL_SECS: '1', VIBE_PULL_HEARTBEAT_SECS: '0',
      ...env,
    },
  });
  const rc = Number((r.stdout.match(/RC=(\d+)/) || [])[1]);
  return { ...r, rc, root, out: fs.existsSync(out) ? fs.readFileSync(out, 'utf8') : '' };
}

const STALLED = `
      echo $$ >> "$ROOT/pids"
      while :; do echo "185884f03b06 Downloading 13.63MB"; sleep 0.2; done`;

test('a pull that repeats the same line is stopped, retried once, then fails with 124', () => {
  const t0 = Date.now();
  const r = run(STALLED);
  assert.equal(r.rc, 124, r.stdout + r.stderr);
  assert.ok(Date.now() - t0 < 30000, 'must not hang');
  assert.equal((r.out.match(/^vibe: pull stalled/gm) || []).length, 2, r.out);
  assert.match(r.stderr + r.stdout, /retrying \(attempt 2 of 2\)/);
  assert.match(r.stdout, /HINT=the download stopped making progress/);
});

test('a stalled pull leaves no process behind (the whole tree is stopped)', () => {
  // The stand-in starts a child that keeps printing, like docker → compose.
  const r = run(`
      ( echo $BASHPID >> "$ROOT/pids"; while :; do echo "abc Downloading 1MB"; sleep 0.2; done ) &
      wait`, { VIBE_PULL_ATTEMPTS: '1' });
  assert.equal(r.rc, 124);
  const pids = fs.readFileSync(path.join(r.root, 'pids'), 'utf8').trim().split('\n');
  for (const pid of pids) {
    const alive = spawnSync('kill', ['-0', pid]).status === 0;
    assert.equal(alive, false, `pid ${pid} still running`);
  }
});

test('without pgrep (console image) the tree is still stopped, via /proc', () => {
  const nopg = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-nopg-'));
  // A PATH with everything the helper needs except pgrep.
  for (const tool of ['bash', 'sort', 'wc', 'sleep', 'grep', 'sed', 'tail', 'cut', 'cat', 'date', 'mkdir', 'printf', 'kill', 'tr', 'head', 'awk', 'uniq', 'rm', 'dirname', 'id', 'touch', 'stat', 'env']) {
    const src = spawnSync('bash', ['-c', `command -v ${tool}`], { encoding: 'utf8' }).stdout.trim();
    if (src.startsWith('/')) fs.symlinkSync(src, path.join(nopg, tool));
  }
  const r = run(`
      ( echo $BASHPID >> "$ROOT/pids"; while :; do echo "abc Downloading 1MB"; sleep 0.2; done ) &
      wait`, { VIBE_PULL_ATTEMPTS: '1', PATH: nopg });
  assert.equal(r.rc, 124, r.stdout + r.stderr);
  const pids = fs.readFileSync(path.join(r.root, 'pids'), 'utf8').trim().split('\n');
  for (const pid of pids) {
    assert.equal(spawnSync('kill', ['-0', pid]).status === 0, false, `pid ${pid} still running`);
  }
});

test('a slow pull whose progress keeps changing is left alone', () => {
  const r = run(`
      for i in 1 2 3 4 5 6 7 8; do echo "abc Downloading \${i}MB"; sleep 1; done
      echo "abc Pull complete"`);
  assert.equal(r.rc, 0, r.stdout + r.stderr + r.out);
  assert.doesNotMatch(r.out, /vibe: pull stalled/);
});

test('stalls once, then succeeds on the retry → success', () => {
  const r = run(`
      if [[ ! -f "$ROOT/tried" ]]; then
        touch "$ROOT/tried"
        while :; do echo "abc Downloading 13.63MB"; sleep 0.2; done
      fi
      echo "abc Pull complete"`);
  assert.equal(r.rc, 0, r.stdout + r.stderr);
  assert.match(r.out, /vibe: pull stalled.*attempt 1 of 2/);
  assert.match(r.out, /Pull complete/);
});

test("the command's own failure passes through unchanged, without a retry", () => {
  const r = run(`
      echo "x" >> "$ROOT/count"
      echo "Error response from daemon: denied"; return 18`);
  assert.equal(r.rc, 18);
  assert.equal(fs.readFileSync(path.join(r.root, 'count'), 'utf8').trim().split('\n').length, 1);
  assert.match(r.stdout, /HINT=the registry refused the image/);
});

test('the three pull sites use pull_watched', () => {
  const sites = {
    'bootstrap.sh': /pull_watched "\$out" _pull_core/,
    'lib/enable-app.sh': /pull_watched "\$_pull_out" _enable_pull "\$slug" \$services/,
    'update.sh': /pull_watched "\$_PULL_OUT" _update_pull "\$slug" \$services/,
  };
  for (const [f, re] of Object.entries(sites)) {
    assert.match(fs.readFileSync(path.join(REPO, f), 'utf8'), re, f);
  }
});

// ghcr.io, briefly busy: "error from registry: retry-after: 706.672µs,
// allowed: 44000/minute". One click on Enable must not fail for that.
test('a busy registry is asked again; a real refusal is not', () => {
  const busy = run(`
      if [ ! -e "$ROOT/asked" ]; then touch "$ROOT/asked"; echo "error from registry: retry-after: 706.672µs, allowed: 44000/minute"; return 1; fi
      echo pulled`, { VIBE_PULL_BUSY_SECS: '0' });
  assert.equal(busy.rc, 0, busy.stdout + busy.stderr);
  assert.match(busy.stderr + busy.stdout, /the registry is busy/);
  const always = run('echo "retry-after: 1ms"; return 1', { VIBE_PULL_BUSY_SECS: '0' });
  assert.equal(always.rc, 1);
  assert.match(always.stdout, /HINT=the registry is rate-limiting/);
  const denied = run('echo x >> "$ROOT/n"; echo "denied"; return 1');
  assert.equal(denied.rc, 1);
  assert.equal(fs.readFileSync(path.join(denied.root, 'n'), 'utf8').trim(), 'x', 'asked once');
});
