// tests/menu/menu-expand.test.js — the menu's second set of screens:
// core services, app restart / health / live log / update-all, network
// diagnosis, disk clean-up, and the Appliance section (last update,
// standby, tunnel, cookies). Plus their data (menu_data.py core /
// services / standby).
//
// Same harness as menu.test.js: a fake whiptail answering from a queue, a
// fake `vibe` recording what it was asked, and here a fake `docker`
// describing the containers. What matters:
//   * a stopped core service is on the main screen, with Docker's reason;
//   * every action goes through an existing command, only after Yes;
//   * the standby screen never prints the status API's confirm phrases.

'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { execFileSync, spawnSync } = require('node:child_process');

const REPO = path.resolve(__dirname, '..', '..');
const canDrive = process.platform !== 'win32';

const SIX_DAYS_AGO = new Date(Date.now() - 6 * 86400e3 - 3600e3).toISOString();
const RUNNING = { Status: 'running', StartedAt: new Date(Date.now() - 300e3).toISOString(), FinishedAt: '0001-01-01T00:00:00Z', ExitCode: 0, Error: '' };
const CADDY_DOWN = {
  Status: 'exited', StartedAt: SIX_DAYS_AGO, FinishedAt: SIX_DAYS_AGO, ExitCode: 255,
  Error: 'failed to set up container networking: failed to bind host port 0.0.0.0:443/tcp: address already in use',
};

function fixture({ states = {}, dockerDown = false, standbyJson = null, config = { mode: 'lan', host_ip: '10.0.0.5' }, authUpdate = false } = {}) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-menu2-'));
  const app = path.join(root, 'appliance');
  for (const d of ['console/manifests', 'apps', 'lib', 'infra']) fs.mkdirSync(path.join(app, d), { recursive: true });
  fs.mkdirSync(path.join(root, 'logs'), { recursive: true });
  fs.mkdirSync(path.join(root, 'env'), { recursive: true });
  for (const f of ['vibe-notes.json', 'vibe-tb.json', 'vibe-auth.json', '_appliance.json']) {
    fs.copyFileSync(path.join(REPO, 'console', 'manifests', f), path.join(app, 'console', 'manifests', f));
  }
  for (const f of ['vibe-notes.yml', 'vibe-tb.yml']) fs.copyFileSync(path.join(REPO, 'apps', f), path.join(app, 'apps', f));
  for (const f of ['menu.sh', 'menu_data.py', 'standby-host.sh']) fs.copyFileSync(path.join(REPO, 'lib', f), path.join(app, 'lib', f));
  fs.copyFileSync(path.join(REPO, 'docker-compose.yml'), path.join(app, 'docker-compose.yml'));
  fs.copyFileSync(path.join(REPO, 'infra', 'cloudflared.yml'), path.join(app, 'infra', 'cloudflared.yml'));
  fs.writeFileSync(path.join(app, 'console', 'package.json'), '{"version":"9.9.9"}');
  fs.writeFileSync(path.join(root, 'state.json'), JSON.stringify({
    config,
    apps: {
      'vibe-tb': { enabled: true, status: 'running', update_available: true },
      'vibe-auth': { enabled: true, status: 'running', update_available: authUpdate },
      'vibe-notes': { enabled: false, status: 'stopped' },
    },
  }));
  // A prune script that only records it ran.
  fs.writeFileSync(path.join(app, 'prune-images.sh'), `#!/bin/bash\necho prune >> "${root}/prune.log"\n`);

  // Fake docker: `inspect --format … <names>` answers from states (all
  // running unless named); `exec vibe-standby …` prints standbyJson.
  const bin = path.join(root, 'bin');
  fs.mkdirSync(bin);
  fs.writeFileSync(path.join(root, 'states.json'), JSON.stringify(states));
  fs.writeFileSync(path.join(root, 'standby.json'), standbyJson ? JSON.stringify(standbyJson) : '');
  fs.writeFileSync(path.join(bin, 'docker'), `#!/usr/bin/env python3
import json, sys
root = ${JSON.stringify(root)}
a = sys.argv[1:]
if ${dockerDown ? 'True' : 'False'}:
    sys.stderr.write("Cannot connect to the Docker daemon\\n"); sys.exit(1)
states = json.load(open(root + "/states.json"))
if a[:1] == ["inspect"]:
    names = [x for x in a[1:] if not x.startswith("-") and "{{" not in x]
    missing = False
    for n in names:
        st = states.get(n, ${JSON.stringify(RUNNING)})
        if st == "missing":
            missing = True; continue
        print(json.dumps(st) + "\\t/" + n)
    if missing:
        sys.stderr.write("Error: No such object\\n"); sys.exit(1)
    sys.exit(0)
if a[:2] == ["exec", "vibe-standby"]:
    t = open(root + "/standby.json").read()
    if not t: sys.exit(1)
    sys.stdout.write(t); sys.exit(0)
if a[:1] == ["logs"]:
    print("log line from " + a[-1]); sys.exit(0)
sys.exit(0)
`, { mode: 0o755 });
  return { root, app, bin };
}

const env = (fx, extra = {}) => ({
  ...process.env, VIBE_DIR: fx.root, APPLIANCE_DIR: fx.app, PATH: `${fx.bin}:${process.env.PATH}`, ...extra,
});
const data = (fx, cmd) => execFileSync('python3', [path.join(fx.app, 'lib', 'menu_data.py'), cmd], { env: env(fx), encoding: 'utf8' });

function menuRun(fx, answers) {
  const queue = path.join(fx.root, 'queue');
  const wtlog = path.join(fx.root, 'wt.log');
  const vlog = path.join(fx.root, 'vibe.log');
  const plog = path.join(fx.root, 'pager.log');
  fs.writeFileSync(queue, answers.join('\n') + '\n');
  fs.writeFileSync(path.join(fx.bin, 'whiptail'), `#!/bin/bash
printf '%s\\n' "$*" >> "${wtlog}"
mode=""
for a in "$@"; do case "$a" in --menu) mode=menu;; --yesno) mode=yesno;; esac; done
if [ -n "$mode" ]; then ans="$(head -n1 "${queue}")"; sed -i 1d "${queue}"; fi
case "$mode" in
  menu)  [ -z "$ans" ] || [ "$ans" = "<back>" ] && exit 1; echo "$ans" >&2; exit 0 ;;
  yesno) [ "$ans" = yes ] && exit 0 || exit 1 ;;
esac
exit 0
`, { mode: 0o755 });
  fs.writeFileSync(path.join(fx.bin, 'vibe'), `#!/bin/bash\necho "$*" >> "${vlog}"\n[ "$1" = update ] && cat >/dev/null\n[ "$1" = cookies ] && echo "opt-in:    not recorded"\nexit 0\n`, { mode: 0o755 });
  fs.writeFileSync(path.join(fx.bin, 'pager'), `#!/bin/bash\nfor a in "$@"; do f="$a"; done\ncat "$f" >> "${plog}"\n`, { mode: 0o755 });
  const r = spawnSync('bash', [path.join(fx.app, 'lib', 'menu.sh')], {
    env: env(fx, {
      VIBE_WHIPTAIL: path.join(fx.bin, 'whiptail'), VIBE_BIN: path.join(fx.bin, 'vibe'), VIBE_PAGER: path.join(fx.bin, 'pager'),
      VIBE_MENU_NO_PAUSE: '1', VIBE_MENU_NO_CLEAR: '1', VIBE_MENU_NO_SUDO: '1', TERM: 'dumb',
    }),
    encoding: 'utf8', timeout: 60000,
  });
  const read = (f) => (fs.existsSync(f) ? fs.readFileSync(f, 'utf8') : '');
  return { status: r.status, out: r.stdout + r.stderr, wt: read(wtlog), vibe: read(vlog), pager: read(plog), prune: read(path.join(fx.root, 'prune.log')) };
}

// --- data ------------------------------------------------------------------

test('core: services come from docker-compose.yml; a stopped one carries Docker\'s reason', () => {
  const fx = fixture({ states: { 'vibe-caddy': CADDY_DOWN, 'vibe-standby': 'missing' } });
  const rows = data(fx, 'core').trim().split('\n').map(l => l.split('\t'));
  const svcs = rows.map(r => r[0]);
  for (const s of ['caddy', 'postgres', 'redis', 'console', 'standby']) assert.ok(svcs.includes(s), s);
  assert.ok(!svcs.includes('cloudflared'), 'the tunnel connector is listed only when the tunnel is set up');
  const caddy = rows.find(r => r[0] === 'caddy');
  assert.equal(caddy[1], 'vibe-caddy');
  assert.equal(caddy[2], 'exited');
  assert.match(caddy[4], /^6 days ago$/);
  assert.match(caddy[5], /address already in use/);
  assert.equal(rows.find(r => r[0] === 'standby')[2], 'missing');
  for (const r of rows) assert.equal(r.length, 6, 'empty fields are "-", never dropped: ' + r.join('|'));
  assert.match(data(fx, 'services'), /need attention/);
});

test('core: the tunnel connector is listed once the tunnel is set up', () => {
  const fx = fixture();
  fs.writeFileSync(path.join(fx.root, 'env', 'appliance.env'), 'CLOUDFLARE_TUNNEL_ENABLED=true\n');
  assert.match(data(fx, 'core'), /^cloudflared\tvibe-cloudflared\t/m);
});

test('core: Docker not answering reads "unknown", not a crash', () => {
  const fx = fixture({ dockerDown: true });
  const rows = data(fx, 'core').trim().split('\n').map(l => l.split('\t'));
  assert.ok(rows.length > 0);
  for (const r of rows) assert.equal(r[2], 'unknown');
});

test('standby: plain lines from named fields only; never the confirm phrases', () => {
  const fx = fixture({ standbyJson: {
    version: '1.2.3', role: 'standby', health: 'healthy', summary: 'Copy is current.',
    lastSync: { at: '2026-12-07T01:00:00Z', ok: true }, dataAt: '2026-12-07T01:00:00Z', dataAgeHours: 2,
    pairing: { mode: 'direct', secret: 'pairing-secret-xyz' },
    phrases: { promote: 'PROMOTE THIS BOX NOW', unpair: 'UNPAIR FOREVER' },
  } });
  const out = data(fx, 'standby');
  assert.match(out, /This box:\s+the standby/);
  assert.match(out, /Last sync:\s+2026-12-07T01:00:00Z, OK/);
  assert.match(out, /Paired by:\s+direct link/);
  assert.doesNotMatch(out, /PROMOTE THIS BOX|UNPAIR FOREVER|pairing-secret/);
  const down = fixture();
  assert.match(data(down, 'standby'), /Could not ask Vibe Standby/);
});

// --- driving the menu --------------------------------------------------------

test('main screen warns when a core service is down; Core services → caddy → Start it again → Yes', { skip: !canDrive && 'needs Linux' }, () => {
  const fx = fixture({ states: { 'vibe-caddy': CADDY_DOWN } });
  const r = menuRun(fx, ['services', 'caddy', 'restart', 'yes', '<back>', '<back>', 'exit']);
  assert.match(r.wt, /WARNING: core service not running: caddy/);
  assert.match(r.wt, /Problem: failed to set up container networking/);
  assert.match(r.wt, /Start it again/);
  assert.equal(r.vibe.trim(), 'restart caddy');
});

test('declining a core restart runs nothing; all-running reads "all running"', { skip: !canDrive && 'needs Linux' }, () => {
  const fx = fixture();
  const r = menuRun(fx, ['services', 'console', 'restart', 'no', '<back>', '<back>', 'exit']);
  assert.equal(r.vibe, '');
  assert.match(r.wt, /Core services: all running/);
});

test('app: restart and health run `vibe restart|health <slug>`', { skip: !canDrive && 'needs Linux' }, () => {
  const fx = fixture();
  const r = menuRun(fx, ['apps', 'vibe-tb', 'restart', 'yes', 'health', '<back>', '<back>', 'exit']);
  assert.deepEqual(r.vibe.trim().split('\n'), ['restart vibe-tb', 'health vibe-tb']);
});

test('apps: update every app runs `vibe update` only for turned-on apps with an update', { skip: !canDrive && 'needs Linux' }, () => {
  const fx = fixture();
  const r = menuRun(fx, ['apps', 'updateall', 'yes', '<back>', 'exit']);
  assert.match(r.wt, /Update every app that has an update \(1\)/);
  assert.equal(r.vibe.trim(), 'update vibe-tb');
});

test('network: diagnose runs `vibe netcheck`', { skip: !canDrive && 'needs Linux' }, () => {
  const fx = fixture();
  const r = menuRun(fx, ['network', 'diagnose', '<back>', 'exit']);
  assert.equal(r.vibe.trim(), 'netcheck');
});

test('disk: clean-up runs prune-images.sh only after Yes', { skip: !canDrive && 'needs Linux' }, () => {
  const fx = fixture();
  assert.equal(menuRun(fx, ['disk', 'clean', 'no', '<back>', 'exit']).prune, '');
  const r = menuRun(fx, ['disk', 'clean', 'yes', '<back>', 'exit']);
  assert.equal(r.prune.trim(), 'prune');
  assert.match(r.wt, /Undo the last update/, 'the confirm says rollback images are kept');
});

test('appliance: last update, standby and tunnel are read-only; cookies switch after Yes', { skip: !canDrive && 'needs Linux' }, () => {
  const fx = fixture();
  const r = menuRun(fx, ['appliance', 'lastupdate', 'standby', 'tunnel', 'cookies', 'lan', 'yes', '<back>', '<back>', 'exit']);
  const calls = r.vibe.trim().split('\n');
  assert.ok(calls.includes('self-update --status'));
  assert.ok(calls.includes('cookies --lan-only'));
  assert.match(r.pager, /Could not ask Vibe Standby/);
  assert.match(r.pager, /Cloudflare Tunnel is not set up/);
});

test('update every app: both pending apps are updated even when `vibe update` reads stdin', { skip: !canDrive && 'needs Linux' }, () => {
  const fx = fixture({ authUpdate: true });
  const r = menuRun(fx, ['apps', 'updateall', 'yes', '<back>', 'exit']);
  assert.deepEqual(r.vibe.trim().split('\n').sort(), ['update vibe-auth', 'update vibe-tb']);
});

test('standby: Redis stopped by Standby is not a warning and offers no restart', { skip: !canDrive && 'needs Linux' }, () => {
  const EXITED = { Status: 'exited', StartedAt: SIX_DAYS_AGO, FinishedAt: SIX_DAYS_AGO, ExitCode: 0, Error: '' };
  const fx = fixture({ config: { mode: 'lan', standby_mode: true }, states: { 'vibe-redis': EXITED } });
  const rows = data(fx, 'core').trim().split('\n').map(l => l.split('\t'));
  const redis = rows.find(r => r[0] === 'redis');
  assert.equal(redis[2], 'standby-stopped');
  assert.match(redis[5], /this box is a standby/);
  const r = menuRun(fx, ['services', 'redis', '<back>', '<back>', 'exit']);
  assert.match(r.wt, /Core services: all running/);
  const redisScreen = r.wt.split('\n').filter(l => l.includes('--title redis')).join('\n');
  assert.ok(redisScreen, 'the redis screen was shown');
  assert.doesNotMatch(redisScreen, /Start it again|Restart it/);
  // Off a standby, the same stopped Redis IS a warning.
  const live = fixture({ states: { 'vibe-redis': EXITED } });
  assert.match(menuRun(live, ['exit']).wt, /WARNING: core service not running: redis/);
});

test('the menu adds no surgical command and every new action is a vibe command', () => {
  const src = fs.readFileSync(path.join(REPO, 'lib', 'menu.sh'), 'utf8');
  for (const l of src.split('\n').filter(x => /_run "/.test(x))) {
    assert.doesNotMatch(l, /docker (rm|rmi|compose down|volume)|reset-env|nano|uninstall/, l.trim());
  }
});
