// tests/bootstrap/preflight-tailscale-serve.test.js
//
// In tailscale mode bootstrap runs `tailscale serve --https=443`, so on
// every re-run tailscaled is listening on <tailnet-ip>%tailscale0:443.
// Pre-flight must treat that as our own listener (Caddy binds 127.0.0.1
// in that mode), and must still fail — with a Serve-specific hint — in
// domain/LAN mode, where Caddy's 0.0.0.0:443 bind would collide.
// Runs preflight_port against a stand-in `ss`.

'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const REPO = path.resolve(__dirname, '..', '..');

const TS4 = 'LISTEN 0 4096 100.78.10.125%tailscale0:443 0.0.0.0:* users:(("tailscaled",pid=1150,fd=25))';
const TS6 = 'LISTEN 0 4096 [fd7a:115c:a1e0::1a01:a7d]%tailscale0:443 [::]:* users:(("tailscaled",pid=1150,fd=26))';
const NGINX = 'LISTEN 0 511 0.0.0.0:443 0.0.0.0:* users:(("nginx",pid=700,fd=6))';
const TS_PUBLIC = 'LISTEN 0 4096 0.0.0.0:443 0.0.0.0:* users:(("tailscaled",pid=1150,fd=27))';

function run(listeners, mode) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-pf-'));
  const bin = path.join(root, 'bin');
  fs.mkdirSync(bin);
  fs.writeFileSync(path.join(root, 'listeners'), listeners.join('\n') + (listeners.length ? '\n' : ''));
  // Same lines with or without -p; preflight only reads the process
  // column from the -p call.
  fs.writeFileSync(path.join(bin, 'ss'), `#!/bin/sh\ncat "${root}/listeners"\n`, { mode: 0o755 });
  const script = `
    set -uo pipefail
    source "${REPO}/lib/log.sh"
    source "${REPO}/lib/preflight.sh"
    preflight_port 443
  `;
  const r = spawnSync('bash', ['-c', script], {
    encoding: 'utf8',
    env: {
      ...process.env,
      PATH: `${bin}:${process.env.PATH}`,
      CONFIG_MODE: mode,
      VIBE_LOG_DIR: path.join(root, 'logs'),
      VIBE_LOG_FILE: path.join(root, 'logs', 'test.log'),
      NO_COLOR: '1',
    },
  });
  return { status: r.status, out: (r.stdout || '') + (r.stderr || '') };
}

test('tailscale mode: tailscaled on the tailnet IP (v4+v6) passes', () => {
  const r = run([TS4, TS6], 'tailscale');
  assert.equal(r.status, 0, r.out);
  assert.match(r.out, /tailscale serve/);
});

test('lan/domain mode: tailscaled on the tailnet IP fails with a Serve hint', () => {
  for (const mode of ['lan', 'domain']) {
    const r = run([TS4], mode);
    assert.notEqual(r.status, 0, r.out);
    assert.match(r.out, /tailscale serve --https=443 off/);
  }
});

test('tailscale mode: another process alongside tailscaled still fails', () => {
  const r = run([TS4, NGINX], 'tailscale');
  assert.notEqual(r.status, 0, r.out);
  assert.doesNotMatch(r.out, /Tailscale Serve is listening/);
});

test('tailscale mode: tailscaled on a non-tailnet address still fails', () => {
  const r = run([TS_PUBLIC], 'tailscale');
  assert.notEqual(r.status, 0, r.out);
});

test('nothing listening passes', () => {
  const r = run([], 'lan');
  assert.equal(r.status, 0, r.out);
});
