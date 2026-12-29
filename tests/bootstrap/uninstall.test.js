// tests/bootstrap/uninstall.test.js — uninstall.sh and a stack another
// orchestrator installed (Vibe Sentinel): its containers, images and records
// stay, a full uninstall refuses, and manifest content is never run.

'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const SRC = fs.readFileSync(path.join(__dirname, '..', '..', 'uninstall.sh'), 'utf8').replace(/\r\n/g, '\n');
const fwd = (p) => p.replace(/\\/g, '/');
const fn = (name) => { const a = SRC.indexOf(`${name}() {`); assert.ok(a > 0, name); return SRC.slice(a, SRC.indexOf('\n}\n', a) + 3); };

// docker as the script sees it: an appliance container left over from an old
// compose project name, one with no label, and two of Sentinel's.
function run(body, { sentinel = true } = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-uninst-'));
  fs.mkdirSync(path.join(dir, 'console', 'manifests'), { recursive: true });
  fs.mkdirSync(path.join(dir, 'etc'));
  fs.writeFileSync(path.join(dir, 'console', 'manifests', 'sentinel-core.json'), JSON.stringify({
    slug: 'sentinel-core', runtime: 'sentinel', preUninstallExport: { command: ['touch', `${fwd(dir)}/PWNED`] },
  }));
  fs.writeFileSync(path.join(dir, 'console', 'manifests', 'x.json'), JSON.stringify({ slug: 'x', runtime: 'a;touch PWNED' }));
  if (sentinel) { fs.mkdirSync(path.join(dir, 'etc', 'vibe-sentinel')); fs.writeFileSync(path.join(dir, 'etc', 'vibe-sentinel', 'config.json'), '{}'); }
  const r = spawnSync('bash', ['-c', `set -euo pipefail
APPLIANCE_DIR="${fwd(dir)}"; VIBE_DIR="${fwd(dir)}/vibe"; export VIBE_FOREIGN_ETC="${fwd(dir)}/etc"
step() { :; }; ok() { :; }; warn() { echo "warn: $*"; }; note() { echo "$*"; }
# A program, not a function: xargs would run the developer's real docker.
mkdir bin; cat > bin/docker <<'D'
#!/bin/bash
  case "$*" in
    "ps -a --filter name=^vibe-"*) printf 'a1|vibe\\na2|\\na3|vibe-drill\\ns1|vibe-sentinel\\ns2|vibe-sentinel\\n';;
    "ps -aq --filter label"*) ;;
    "images "*|"image ls "*) printf 'ghcr.io/kisaesdevlab/vibe-tb:latest\\nghcr.io/kisaesdevlab/vibe-sentinel-core:1\\n';;
    "rm "*|"rmi "*) echo "DOCKER $*";;
  esac
D
chmod +x bin/docker; export PATH="$PWD/bin:$PATH"; [[ "$(command -v docker)" == "$PWD/bin/docker" ]]
touch docker-compose.yml
${['_foreign_runtimes', 'check_foreign_runtimes', 'stop_containers', 'remove_images'].map(fn).join('\n')}
${body}`], { encoding: 'utf8', cwd: dir });
  return { ...r, out: r.stdout + r.stderr, pwned: fs.existsSync(path.join(dir, 'PWNED')) };
}

test('--full refuses while Sentinel is installed, and says how to remove it', () => {
  const r = run('check_foreign_runtimes full; echo WENT-ON');
  assert.equal(r.status, 1);
  assert.doesNotMatch(r.out, /WENT-ON/);
  assert.match(r.out, /sudo bash \/opt\/vibe-sentinel-installer\/uninstall\.sh/);
  assert.equal(r.pwned, false, 'the manifest command is not run');
});

test('--remove-data goes on and leaves Sentinel alone; without Sentinel --full goes on too', () => {
  assert.match(run('check_foreign_runtimes data; echo WENT-ON').out, /left as it is[\s\S]*WENT-ON/);
  assert.match(run('check_foreign_runtimes full; echo WENT-ON', { sentinel: false }).out, /^WENT-ON/m);
});

test('only this appliance\'s containers and images are removed', () => {
  const r = run('stop_containers; remove_images');
  assert.equal(r.status, 0, r.out);
  const removed = r.out.split('\n').filter((l) => l.startsWith('DOCKER')).join(' ');
  assert.match(removed, /\ba1\b.*\ba2\b.*\ba3\b/);
  assert.match(removed, /vibe-tb/);
  assert.doesNotMatch(removed, /\bs1\b|\bs2\b|sentinel/);
});
