// tests/menu/menu.test.js — the text menu (`vibe menu`, lib/menu.sh), its
// data helper (lib/menu_data.py, also `vibe apps`) and `vibe self-update`
// (lib/self-update-launch.sh).
//
// The menu is driven through a fake whiptail that answers from a queue, and
// a fake `vibe` that records what it was asked to run. What matters:
//   * the app list comes from the manifests, foreign runtimes left out;
//   * a confirmed action runs exactly the existing command, a declined
//     one runs nothing;
//   * surgical changes are shown, never run.

'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { execFileSync, spawnSync } = require('node:child_process');

const REPO = path.resolve(__dirname, '..', '..');

function fixture() {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-menu-'));
  const app = path.join(root, 'appliance');
  fs.mkdirSync(path.join(app, 'console', 'manifests'), { recursive: true });
  fs.mkdirSync(path.join(app, 'apps'), { recursive: true });
  fs.mkdirSync(path.join(app, 'lib'), { recursive: true });
  fs.mkdirSync(path.join(root, 'logs'), { recursive: true });
  for (const f of ['vibe-notes.json', 'vibe-tb.json', 'vibe-auth.json', 'sentinel-core.json', '_appliance.json']) {
    fs.copyFileSync(path.join(REPO, 'console', 'manifests', f), path.join(app, 'console', 'manifests', f));
  }
  for (const f of ['vibe-notes.yml', 'vibe-tb.yml']) {
    fs.copyFileSync(path.join(REPO, 'apps', f), path.join(app, 'apps', f));
  }
  for (const f of ['menu.sh', 'menu_data.py', 'self-update-launch.sh']) {
    fs.copyFileSync(path.join(REPO, 'lib', f), path.join(app, 'lib', f));
  }
  fs.writeFileSync(path.join(app, 'console', 'package.json'), '{"version":"9.9.9"}');
  fs.writeFileSync(path.join(root, 'state.json'), JSON.stringify({
    config: { mode: 'lan', host_ip: '10.0.0.5' },
    apps: {
      'vibe-tb': { enabled: true, status: 'running', update_available: true },
      'vibe-auth': { enabled: true, status: 'running' },
      'vibe-notes': { enabled: false, status: 'stopped' },
    },
  }));
  fs.writeFileSync(path.join(root, 'CREDENTIALS.txt'), 'console admin: secret\n');
  return { root, app };
}

const env = (fx, extra = {}) => ({ ...process.env, VIBE_DIR: fx.root, APPLIANCE_DIR: fx.app, ...extra });

function data(fx, cmd) {
  return execFileSync('python3', [path.join(fx.app, 'lib', 'menu_data.py'), cmd], { env: env(fx), encoding: 'utf8' });
}

test('apps: manifest-driven, foreign runtimes and _appliance left out, services from the overlay', () => {
  const fx = fixture();
  const rows = data(fx, 'apps').trim().split('\n').map(l => l.split('\t'));
  const slugs = rows.map(r => r[0]);
  assert.deepEqual(slugs.sort(), ['vibe-auth', 'vibe-notes', 'vibe-tb']);
  const tb = rows.find(r => r[0] === 'vibe-tb');
  assert.equal(tb[2], 'yes'); assert.equal(tb[3], 'running'); assert.equal(tb[4], 'yes');
  assert.ok(tb[6].split(' ').length >= 1 && tb[6] !== '', 'TB overlay services are listed');
  const notes = rows.find(r => r[0] === 'vibe-notes');
  assert.equal(notes[2], 'no'); assert.equal(notes[3], 'off', 'a turned-off app reads "off"');
  assert.equal(notes[5], 'yes', 'Notes supports single sign-on');
});

test('summary and table (vibe apps)', () => {
  const fx = fixture();
  const s = data(fx, 'summary').trim().split('\t');
  assert.equal(s[2], 'lan'); assert.equal(s[3], '2'); assert.equal(s[4], '2'); assert.equal(s[5], 'no');
  assert.match(s[1], /^v9\.9\.9/);
  const t = data(fx, 'table');
  assert.match(t, /Vibe Trial Balance\s+vibe-tb\s+running\s+available/);
  assert.match(t, /2 of 2 turned-on apps running/);
});

// --- driving the menu ------------------------------------------------------

function menuRun(fx, answers) {
  const bin = path.join(fx.root, 'bin');
  fs.mkdirSync(bin, { recursive: true });
  const queue = path.join(fx.root, 'queue');
  const wtlog = path.join(fx.root, 'wt.log');
  const vlog = path.join(fx.root, 'vibe.log');
  fs.writeFileSync(queue, answers.join('\n') + '\n');
  fs.writeFileSync(path.join(bin, 'whiptail'), `#!/bin/bash
echo "$*" >> "${wtlog}"
mode=""
for a in "$@"; do case "$a" in --menu) mode=menu;; --yesno) mode=yesno;; esac; done
if [ -n "$mode" ]; then ans="$(head -n1 "${queue}")"; sed -i 1d "${queue}"; fi
case "$mode" in
  menu)  [ -z "$ans" ] || [ "$ans" = "<back>" ] && exit 1; echo "$ans" >&2; exit 0 ;;
  yesno) [ "$ans" = yes ] && exit 0 || exit 1 ;;
esac
exit 0
`, { mode: 0o755 });
  fs.writeFileSync(path.join(bin, 'vibe'), `#!/bin/bash\necho "$*" >> "${vlog}"\n`, { mode: 0o755 });
  // The long-text viewer (less on a real box): record what it was shown.
  const plog = path.join(fx.root, 'pager.log');
  fs.writeFileSync(path.join(bin, 'pager'), `#!/bin/bash\nfor a in "$@"; do f="$a"; done\ncat "$f" >> "${plog}"\n`, { mode: 0o755 });
  const r = spawnSync('bash', [path.join(fx.app, 'lib', 'menu.sh')], {
    env: env(fx, {
      VIBE_WHIPTAIL: path.join(bin, 'whiptail'), VIBE_BIN: path.join(bin, 'vibe'), VIBE_PAGER: path.join(bin, 'pager'),
      VIBE_MENU_NO_PAUSE: '1', VIBE_MENU_NO_CLEAR: '1', VIBE_MENU_NO_SUDO: '1', TERM: 'dumb',
    }),
    encoding: 'utf8', timeout: 60000,
  });
  const read = (f) => (fs.existsSync(f) ? fs.readFileSync(f, 'utf8') : '');
  return { status: r.status, out: r.stdout + r.stderr, wt: read(wtlog), vibe: read(vlog), pager: read(plog) };
}

const canDrive = process.platform !== 'win32';

test('Apps → an off app → Turn on → Yes runs `vibe enable <slug>`', { skip: !canDrive && 'needs Linux' }, () => {
  const fx = fixture();
  const r = menuRun(fx, ['apps', 'vibe-notes', 'on', 'yes', '<back>', '<back>', 'exit']);
  assert.equal(r.vibe.trim(), 'enable vibe-notes');
  assert.match(r.wt, /--menu/);
  assert.match(r.wt, /Vibe Notes\s+off/, 'the app list shows Notes as off');
  assert.equal(r.status, 0);
});

test('declining the confirm runs nothing', { skip: !canDrive && 'needs Linux' }, () => {
  const fx = fixture();
  const r = menuRun(fx, ['apps', 'vibe-tb', 'off', 'no', '<back>', '<back>', 'exit']);
  assert.equal(r.vibe, '');
});

test('a running app offers update, undo, turn off; update runs `vibe update <slug>`', { skip: !canDrive && 'needs Linux' }, () => {
  const fx = fixture();
  const r = menuRun(fx, ['apps', 'vibe-tb', 'update', 'yes', '<back>', '<back>', 'exit']);
  assert.equal(r.vibe.trim(), 'update vibe-tb');
  assert.match(r.wt, /Update to the newest version  \(available\)/);
  assert.match(r.wt, /Undo the last update/);
});

test('passwords show only after Yes', { skip: !canDrive && 'needs Linux' }, () => {
  const fx = fixture();
  const no = menuRun(fx, ['passwords', 'no', 'exit']);
  assert.equal(no.pager, '');
  const yes = menuRun(fx, ['passwords', 'yes', 'exit']);
  assert.match(yes.pager, /console admin: secret/);
});

test('Advanced: the login toggle writes and removes the flag; careful commands are shown, not run', { skip: !canDrive && 'needs Linux' }, () => {
  const fx = fixture();
  const flag = path.join(fx.root, 'menu-at-login');
  menuRun(fx, ['advanced', 'login', '<back>', 'exit']);
  assert.ok(fs.existsSync(flag));
  menuRun(fx, ['advanced', 'login', '<back>', 'exit']);
  assert.ok(!fs.existsSync(flag));
  const r = menuRun(fx, ['advanced', 'commands', '<back>', 'exit']);
  assert.equal(r.vibe, '', 'showing commands runs nothing');
  assert.match(r.pager, /bootstrap\.sh --reset-env/);
  assert.match(r.pager, /vibe-notes\s+Vibe Notes/, 'lists the app names to use');
});

test('Health check runs `vibe doctor`', { skip: !canDrive && 'needs Linux' }, () => {
  const fx = fixture();
  const r = menuRun(fx, ['health', 'exit']);
  assert.equal(r.vibe.trim(), 'doctor');
});

// --- vibe self-update ------------------------------------------------------

test('self-update: starts the updater detached and follows it to the end', { skip: !canDrive && 'needs Linux' }, () => {
  const fx = fixture();
  const logs = path.join(fx.root, 'logs');
  fs.writeFileSync(path.join(fx.app, 'lib', 'self-update.sh'), `#!/bin/bash
f="${logs}/self-update.status.json"
printf '{"run_id":"r2","state":"running","phase":"pull","message":"Downloading the update…"}' > "$f"
sleep 2
printf '{"run_id":"r2","state":"success","phase":"done","message":"Updated successfully.","rollback_cmd":"cd x && git reset --hard abc"}' > "$f"
`);
  fs.writeFileSync(path.join(logs, 'self-update.status.json'), '{"run_id":"r1","state":"success","phase":"done"}');
  const r = spawnSync('bash', [path.join(fx.app, 'lib', 'self-update-launch.sh')], {
    env: env(fx, { VIBE_LOG_DIR: logs, VIBE_SELF_UPDATE_POLL_S: '1', VIBE_SELF_UPDATE_ALLOW_USER: '1', PATH: '/usr/sbin:/usr/bin:/sbin:/bin' }),
    encoding: 'utf8', timeout: 60000,
  });
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.match(r.stdout, /Appliance update started/);
  assert.match(r.stdout, /Downloading the update/);
  assert.match(r.stdout, /Done: Updated successfully\./);
});

test('self-update --status shows the rollback command', () => {
  const fx = fixture();
  const logs = path.join(fx.root, 'logs');
  fs.writeFileSync(path.join(logs, 'self-update.status.json'),
    '{"run_id":"r1","state":"failed","phase":"pull","message":"Could not apply.","error":"conflict","rollback_cmd":"cd x && git reset --hard abc"}');
  const out = execFileSync('bash', [path.join(fx.app, 'lib', 'self-update-launch.sh'), '--status'],
    { env: env(fx, { VIBE_LOG_DIR: logs }), encoding: 'utf8' });
  assert.match(out, /Last appliance update: failed \(pull\)/);
  assert.match(out, /Problem: conflict/);
  assert.match(out, /To go back: cd x && git reset --hard abc/);
});

// --- wiring ---------------------------------------------------------------

test('scripts parse; vibe help lists the new commands; bootstrap installs the menu', () => {
  for (const f of ['lib/menu.sh', 'lib/self-update-launch.sh', 'bin/vibe', 'bootstrap.sh']) {
    execFileSync('bash', ['-n', path.join(REPO, f)]);
  }
  const help = execFileSync('bash', [path.join(REPO, 'bin', 'vibe'), 'help'], { encoding: 'utf8' });
  assert.match(help, /^\s+menu\s/m);
  assert.match(help, /^\s+apps\s/m);
  assert.match(help, /^\s+self-update /m);
  const boot = fs.readFileSync(path.join(REPO, 'bootstrap.sh'), 'utf8');
  assert.match(boot, /^\s+_install_text_menu$/m);
  assert.match(boot, /profile\.d\/vibe-menu\.sh/);
  assert.match(boot, /SSH_TTY/, 'the login hook only fires in interactive SSH sessions');
});

test('the menu never runs surgical commands (rule 4)', () => {
  const src = fs.readFileSync(path.join(REPO, 'lib', 'menu.sh'), 'utf8');
  const runLines = src.split('\n').filter(l => /_run "/.test(l));
  for (const l of runLines) {
    assert.doesNotMatch(l, /reset-env|nano|uninstall|identity mode|rotate/, 'surgical command run from the menu: ' + l.trim());
  }
});
