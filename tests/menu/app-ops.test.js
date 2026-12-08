// tests/menu/app-ops.test.js — the commands behind the menu's new actions:
//   vibe restart / vibe health   (lib/app-ops.sh)
//   vibe netcheck                (lib/net-diagnose.sh)
//   prune-images.sh              (keeps rollback images)
// Each runs against stand-in docker / curl / ip / tailscale that record
// what they were asked. The refusals matter most: a restart must never
// start an app on a standby, during a boot hold, or mid-update.

'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const REPO = path.resolve(__dirname, '..', '..');
const skip = process.platform === 'win32' && 'needs Linux';

// ---- vibe restart / health ----------------------------------------------------

function opsBox({ config = { mode: 'lan' }, apps = {}, held = false, states = {}, healthCode = '200', running = {} } = {}) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-ops-'));
  const app = path.join(root, 'appliance');
  for (const d of ['console/manifests', 'apps', 'lib', 'infra']) fs.mkdirSync(path.join(app, d), { recursive: true });
  for (const d of ['logs', 'standby']) fs.mkdirSync(path.join(root, d));
  for (const f of ['vibe-tb.json', 'vibe-notes.json']) fs.copyFileSync(path.join(REPO, 'console', 'manifests', f), path.join(app, 'console', 'manifests', f));
  for (const f of ['vibe-tb.yml', 'vibe-notes.yml']) fs.copyFileSync(path.join(REPO, 'apps', f), path.join(app, 'apps', f));
  for (const f of ['app-ops.sh', 'menu_data.py', 'log.sh', 'compose-files.sh', 'health-probe.sh', 'standby-host.sh']) fs.copyFileSync(path.join(REPO, 'lib', f), path.join(app, 'lib', f));
  fs.copyFileSync(path.join(REPO, 'docker-compose.yml'), path.join(app, 'docker-compose.yml'));
  fs.writeFileSync(path.join(root, 'state.json'), JSON.stringify({ config, apps }));
  if (held) fs.writeFileSync(path.join(root, 'standby', 'boot-held.json'), '{"containers":[],"decision":"held"}');
  const bin = path.join(root, 'bin');
  fs.mkdirSync(bin);
  fs.writeFileSync(path.join(root, 'states.json'), JSON.stringify(states));
  fs.writeFileSync(path.join(root, 'running.json'), JSON.stringify(running));
  // docker: inspect (State JSON or format strings), ps (running containers
  // per compose service), restart / compose up (recorded; they make the
  // container run), exec vibe-console curl (prints healthCode).
  fs.writeFileSync(path.join(bin, 'docker'), `#!/usr/bin/env python3
import json, sys
root = ${JSON.stringify(root)}
a = sys.argv[1:]
open(root + "/docker.log", "a").write(" ".join(a) + "\\n")
states = json.load(open(root + "/states.json"))
running = json.load(open(root + "/running.json"))
def st(n): return states.get(n, {"Status": "running", "StartedAt": "2026-12-07T00:00:00Z", "FinishedAt": "0001-01-01T00:00:00Z", "ExitCode": 0, "Error": ""})
if a[:1] == ["inspect"]:
    fmt = a[a.index("--format") + 1] if "--format" in a else ""
    names = [x for x in a[1:] if not x.startswith("-") and x != fmt]
    for n in names:
        s = st(n)
        if "json .State" in fmt: print(json.dumps(s) + "\\t/" + n)
        elif ".State.Running" in fmt: print("true" if s["Status"] == "running" else "false")
        elif ".State.Status" in fmt: print(s["Status"] + " ")
        elif ".State.Error" in fmt: print(s.get("Error", ""))
    sys.exit(0)
if a[:1] == ["ps"]:
    svc = next((x.split("=", 2)[2] for x in a if x.startswith("label=com.docker.compose.service=")), "")
    for n in running.get(svc, []): print(n)
    sys.exit(0)
if a[:1] == ["restart"]:
    for n in a[1:]:
        states[n] = dict(st(n), Status="running")
    json.dump(states, open(root + "/states.json", "w")); sys.exit(0)
if a[:1] == ["compose"]:
    svc = a[-1]; states["vibe-" + svc] = dict(st("vibe-" + svc), Status="running", Error="")
    json.dump(states, open(root + "/states.json", "w")); sys.exit(0)
if a[:2] == ["exec", "vibe-console"]:
    sys.stdout.write(${JSON.stringify(healthCode)}); sys.exit(0)
if a[:1] == ["logs"]:
    print("a log line"); sys.exit(0)
sys.exit(0)
`, { mode: 0o755 });
  const run = (...args) => {
    const r = spawnSync('bash', [path.join(app, 'lib', 'app-ops.sh'), ...args], {
      encoding: 'utf8', timeout: 60000,
      env: { ...process.env, PATH: `${bin}:${process.env.PATH}`, VIBE_DIR: root, APPLIANCE_DIR: app,
        VIBE_APP_OPS_ALLOW_USER: '1', VIBE_RESTART_WAIT_S: '4', NO_COLOR: '1' },
    });
    const log = fs.existsSync(path.join(root, 'docker.log')) ? fs.readFileSync(path.join(root, 'docker.log'), 'utf8') : '';
    return { ...r, out: r.stdout + r.stderr, docker: log };
  };
  return { run };
}

const TB_ON = { 'vibe-tb': { enabled: true, status: 'running' } };
const tbServices = () => {
  const t = fs.readFileSync(path.join(REPO, 'apps', 'vibe-tb.yml'), 'utf8');
  return [...t.matchAll(/^  ([A-Za-z0-9][A-Za-z0-9_.-]*):\s*$/gm)].map(m => m[1]);
};

test('restart <app>: restarts only its running containers, then checks health', { skip }, () => {
  const svcs = tbServices();
  const b = opsBox({ apps: TB_ON, running: { [svcs[0]]: ['vibe-tb-server'] } });
  const r = b.run('restart', 'vibe-tb');
  assert.equal(r.status, 0, r.out);
  assert.match(r.docker, /^restart vibe-tb-server$/m);
  assert.match(r.out, /OK: vibe-tb is healthy/);
  assert.doesNotMatch(r.docker, /^compose /m, 'an app restart never runs compose (no one-shot jobs re-run)');
});

for (const [why, opts, msg] of [
  ['on a standby', { config: { mode: 'lan', standby_mode: true }, apps: TB_ON }, /standby/],
  ['during a boot hold', { apps: TB_ON, held: true }, /holding the apps at boot/],
  ['when the app is off', { apps: { 'vibe-tb': { enabled: false } } }, /not turned on/],
  ['while it updates', { apps: { 'vibe-tb': { enabled: true, status: 'updating' } } }, /busy \(updating\)/],
]) {
  test(`restart <app> is refused ${why}, and nothing is restarted`, { skip }, () => {
    const r = opsBox(opts).run('restart', 'vibe-tb');
    assert.notEqual(r.status, 0);
    assert.match(r.out, msg);
    assert.doesNotMatch(r.docker, /^(restart|compose)/m);
  });
}

test('restart <unknown>: refused with the valid names; nothing reaches docker restart', { skip }, () => {
  const r = opsBox().run('restart', 'caddy;rm -rf /');
  assert.notEqual(r.status, 0);
  assert.match(r.out, /no core service or app is called/);
  assert.match(r.out, /core services: caddy postgres/);
  assert.doesNotMatch(r.docker, /^(restart|compose)/m);
});

test('restart <stopped core service>: compose up recreates it', { skip }, () => {
  const b = opsBox({ states: { 'vibe-caddy': { Status: 'exited', StartedAt: '', FinishedAt: '2026-12-01T00:00:00Z', ExitCode: 255, Error: 'address already in use' } } });
  const r = b.run('restart', 'caddy');
  assert.equal(r.status, 0, r.out);
  assert.match(r.docker, /^compose -f .*docker-compose\.yml up -d --no-deps caddy$/m);
  assert.match(r.out, /OK: caddy is running/);
});

test('restart redis on a standby: refused (Standby stopped it on purpose)', { skip }, () => {
  const b = opsBox({ config: { mode: 'lan', standby_mode: true }, states: { 'vibe-redis': { Status: 'exited', StartedAt: '', FinishedAt: '2026-12-01T00:00:00Z', ExitCode: 0, Error: '' } } });
  const r = b.run('restart', 'redis');
  assert.notEqual(r.status, 0);
  assert.match(r.out, /stopped on purpose: this box is a standby/);
  assert.doesNotMatch(r.docker, /^(restart|compose)/m);
});

test('restart <running core service>: docker restart', { skip }, () => {
  const r = opsBox().run('restart', 'console');
  assert.equal(r.status, 0, r.out);
  assert.match(r.docker, /^restart vibe-console$/m);
});

test('health: 200 healthy; 503 not; console down = cannot check (not "unhealthy")', { skip }, () => {
  assert.match(opsBox({ apps: TB_ON }).run('health', 'vibe-tb').out, /healthy \(HTTP 200/);
  const bad = opsBox({ apps: TB_ON, healthCode: '503' }).run('health', 'vibe-tb');
  assert.equal(bad.status, 1); assert.match(bad.out, /not healthy \(HTTP 503/);
  const nocon = opsBox({ apps: TB_ON, states: { 'vibe-console': { Status: 'exited' } } }).run('health', 'vibe-tb');
  assert.equal(nocon.status, 2); assert.match(nocon.out, /cannot check: the console container is not running/);
});

// ---- vibe netcheck --------------------------------------------------------------

function netBox({ hostBps = 16000000, debBps = 9000000, containerBytes = 10000000, exitNode = null, mtu = 1500, dns = true, image = true } = {}) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-net-'));
  const bin = path.join(root, 'bin');
  fs.mkdirSync(bin);
  const w = (n, body) => fs.writeFileSync(path.join(bin, n), '#!/bin/bash\n' + body + '\n', { mode: 0o755 });
  w('ip', `echo "1.1.1.1 via 192.168.68.1 dev enpX src 192.168.68.106 uid 0"; [ "$1" = link ] && echo "2: enpX: <UP> mtu ${mtu}"`);
  w('curl', `for a in "$@"; do case "$a" in *deb.debian*) echo ${debBps}; exit 0;; *cloudflare*) echo ${hostBps}; exit 0;; */v2/) echo 401; exit 0;; esac; done; echo 0`);
  w('getent', dns ? 'echo "1.2.3.4 STREAM $2"' : 'exit 2');
  w('tailscale', `case "$1 $2" in "status --json") echo '${JSON.stringify(exitNode ? { ExitNodeStatus: { TailscaleIPs: [exitNode] } } : { ExitNodeStatus: null })}';; "serve status") echo "https://box.ts.net:8443 (tailnet only)";; esac`);
  w('ufw', 'echo "Status: active"');
  w('docker', `case "$1" in info) exit 0;; image) ${image ? 'exit 0' : 'exit 1'};; run) echo "${containerBytes} 100.00 101.00";; esac`);
  // Interface MTU comes from /sys when it exists; point it at our stand-in.
  const r = spawnSync('bash', [path.join(REPO, 'lib', 'net-diagnose.sh')], {
    encoding: 'utf8', timeout: 60000,
    env: { ...process.env, PATH: `${bin}:${process.env.PATH}`, VIBE_NETCHECK_SECS: '1' },
  });
  return { ...r, out: r.stdout + r.stderr, log: () => '' };
}

test('netcheck: healthy network → "nothing wrong", exit 0', { skip }, () => {
  const r = netBox();
  assert.equal(r.status, 0, r.out);
  assert.match(r.out, /This server → Cloudflare\s+16\.0 MB\/s/);
  assert.match(r.out, /nothing wrong found/);
});

test('netcheck: an exit node is named with its fix', { skip }, () => {
  const r = netBox({ exitNode: '100.64.0.9', hostBps: 15000 });
  assert.equal(r.status, 1);
  assert.match(r.out, /EXIT NODE/);
  assert.match(r.out, /tailscale set --exit-node=/);
});

test('netcheck: fast host, slow containers → Docker network', { skip }, () => {
  const r = netBox({ containerBytes: 20000 });
  assert.match(r.out, /DOCKER NETWORK/);
  assert.doesNotMatch(r.out, /SLOW SERVER/);
});

test('netcheck: slow host → the server\'s own network; Debian mirror case', { skip }, () => {
  assert.match(netBox({ hostBps: 15000 }).out, /SLOW SERVER/);
  assert.match(netBox({ debBps: 15000 }).out, /DEBIAN MIRROR/);
});

test('netcheck: no local probe image → container test skipped, never pulled', { skip }, () => {
  const r = netBox({ image: false });
  assert.match(r.out, /Inside a container\s+skipped: no local image/);
});

test('netcheck: DNS failure is reported', { skip }, () => {
  assert.match(netBox({ dns: false }).out, /DNS: some names do not resolve/);
});

// ---- prune-images.sh keeps rollback images --------------------------------------

function pruneBox({ standby = false } = {}) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-prune-'));
  const app = path.join(root, 'appliance');
  fs.mkdirSync(path.join(app, 'lib'), { recursive: true });
  fs.mkdirSync(path.join(root, 'logs'));
  fs.copyFileSync(path.join(REPO, 'prune-images.sh'), path.join(app, 'prune-images.sh'));
  fs.copyFileSync(path.join(REPO, 'lib', 'log.sh'), path.join(app, 'lib', 'log.sh'));
  fs.writeFileSync(path.join(root, 'state.json'), JSON.stringify({ config: standby ? { standby_mode: true } : {} }));
  const bin = path.join(root, 'bin');
  fs.mkdirSync(bin);
  // Images: used (by a container), rollback-tagged (unused), plain unused.
  fs.writeFileSync(path.join(bin, 'docker'), `#!/usr/bin/env python3
import sys
root = ${JSON.stringify(root)}
a = sys.argv[1:]
open(root + "/docker.log", "a").write(" ".join(a) + "\\n")
imgs = {"sha256:used": (["ghcr.io/x/tb:latest"], 100), "sha256:rb": (["ghcr.io/x/tb:vibe-rollback-vibe-tb"], 200),
        "sha256:old": (["ghcr.io/x/notes:1.0"], 300)}
if a[:1] == ["info"]: sys.exit(0)
if a[:2] == ["image", "prune"]: print("Total reclaimed space: 0B"); sys.exit(0)
if a[:1] == ["ps"]: print("c1"); sys.exit(0)
if a[:1] == ["inspect"]: print("sha256:used"); sys.exit(0)
if a[:1] == ["images"]:
    for i, (tags, _) in imgs.items():
        for t in tags: print(i + " 1MB " + t)
    sys.exit(0)
if a[:2] == ["image", "inspect"]:
    i = a[-1]
    fmt = a[a.index("--format") + 1] if "--format" in a else ""
    if i not in imgs: sys.exit(1)
    if ".Size" in fmt: print(imgs[i][1])
    elif "RepoTags" in fmt: print(" ".join(imgs[i][0]))
    sys.exit(0)
if a[:1] == ["rmi"]: sys.exit(0)
sys.exit(0)
`, { mode: 0o755 });
  const r = spawnSync('bash', [path.join(app, 'prune-images.sh')], {
    encoding: 'utf8', timeout: 60000,
    env: { ...process.env, PATH: `${bin}:${process.env.PATH}`, VIBE_DIR: root, APPLIANCE_DIR: app, NO_COLOR: '1' },
  });
  return { ...r, docker: fs.readFileSync(path.join(root, 'docker.log'), 'utf8') };
}

test('prune-images: removes the unused image, keeps the used one and the rollback image', { skip }, () => {
  const r = pruneBox();
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.match(r.docker, /^rmi ghcr\.io\/x\/notes:1\.0$/m);
  assert.doesNotMatch(r.docker, /^rmi .*vibe-rollback/m);
  assert.doesNotMatch(r.docker, /^rmi ghcr\.io\/x\/tb:latest$/m);
  assert.doesNotMatch(r.docker, /image prune -a/, 'never the blanket -a prune');
  assert.match(r.stdout, /"ok":true/);
});

test('prune-images on a standby: dangling layers only, no image removed', { skip }, () => {
  const r = pruneBox({ standby: true });
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.doesNotMatch(r.docker, /^rmi /m);
});
