// tests/bootstrap/ufw-remove.test.js — the firewall rules setup adds are the
// ones a full uninstall removes, and nothing else (SSH and web stay).

'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const REPO = path.resolve(__dirname, '..', '..');
const fwd = (p) => p.replace(/\\/g, '/');

test('ufw-rules.sh --remove is the reverse of applying', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-ufw-'));
  fs.mkdirSync(path.join(dir, 'bin')); fs.mkdirSync(path.join(dir, 'logs'));
  const calls = path.join(dir, 'calls'); const after = path.join(dir, 'after.rules');
  const stock = '*filter\n:ufw-after-input - [0:0]\nCOMMIT\n';
  fs.writeFileSync(after, stock);
  fs.writeFileSync(path.join(dir, 'state.json'), JSON.stringify({ config: { mode: 'tailscale', tailscale: true, firewall_enabled_at: 'x' }, apps: {} }));
  fs.writeFileSync(path.join(dir, 'bin', 'ufw'), `#!/bin/bash\necho "$*" >> "${fwd(calls)}"\n[ "$1" = status ] && echo "Status: active"\nexit 0\n`, { mode: 0o755 });
  const src = fs.readFileSync(path.join(REPO, 'lib', 'ufw-rules.sh'), 'utf8').replace(/\r\n/g, '\n');
  const run = (fn) => {
    fs.writeFileSync(calls, '');
    const r = spawnSync('bash', ['-c', `set -euo pipefail; . "$APPLIANCE_DIR/lib/log.sh"; . "$APPLIANCE_DIR/lib/state.sh"; log_init; . "${fwd(dir)}/ufw-rules.sh"; _UFW_AFTER_RULES="${fwd(after)}"; ${fn}`], {
      encoding: 'utf8', env: { ...process.env, PATH: `${path.join(dir, 'bin')}${path.delimiter}${process.env.PATH}`, VIBE_DIR: fwd(dir), APPLIANCE_DIR: fwd(REPO), NO_COLOR: '1' } });
    assert.equal(r.status, 0, r.stdout + r.stderr);
    return fs.readFileSync(calls, 'utf8').trim().split('\n');
  };
  fs.writeFileSync(path.join(dir, 'ufw-rules.sh'), src);
  const added = run('apply_ufw_rules').filter((l) => /^(allow|deny) /.test(l)).map((l) => l.replace(/ comment .*/, ''));
  assert.ok(added.length >= 12, added.join('\n'));
  assert.notEqual(fs.readFileSync(after, 'utf8'), stock, 'the container rules went in');
  const removed = new Set(run('remove_ufw_rules').filter((l) => l.startsWith('--force delete ')).map((l) => l.slice('--force delete '.length)));
  for (const rule of added) assert.ok(removed.has(rule), `not removed: ${rule}`);
  for (const l of removed) assert.doesNotMatch(l, /\b(22|80|443)\b|disable|reset/);
  assert.equal(fs.readFileSync(after, 'utf8').trim(), stock.trim(), 'and out again');
});
