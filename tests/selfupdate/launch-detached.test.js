// tests/selfupdate/launch-detached.test.js
//
// The console starts lib/self-update.sh through runOnHost: a short-lived
// privileged helper container that nsenters the host. nsenter does not
// move the process out of the helper's cgroup, so a `setsid nohup … &`
// child is killed when systemd tears that scope down as the helper exits.
// On a systemd host the "Update the appliance" button then did nothing:
// status stuck on phase=launch, empty log. (Reproduced on an Ubuntu 24.04
// systemd host; the systemd-run launch ran to completion there.)
//
// This locks the launch to a transient systemd unit, with setsid kept
// only as the fallback for hosts without systemd.

'use strict';

const test = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const path = require('node:path');

const SERVER = path.resolve(__dirname, '..', '..', 'console', 'server.js');

function loadLaunchCommand() {
  const src = fs.readFileSync(SERVER, 'utf8');
  const a = src.indexOf('function selfUpdateLaunchCommand');
  assert.ok(a >= 0, 'selfUpdateLaunchCommand exists in console/server.js');
  const b = src.indexOf('\n}\n', a) + 3;
  // eslint-disable-next-line no-new-func
  return new Function('path', 'LOGS_DIR', 'VIBE_DIR', 'APPLIANCE_DIR', 'SELF_UPDATE_SCRIPT',
    src.slice(a, b) + '\nreturn selfUpdateLaunchCommand;')(
    path.posix, '/opt/vibe/logs', '/opt/vibe', '/opt/vibe/appliance',
    '/opt/vibe/appliance/lib/self-update.sh');
}

test('self-update launches as its own systemd unit when systemd-run exists', () => {
  const cmd = loadLaunchCommand()(1796655997000);
  assert.match(cmd, /^if command -v systemd-run >\/dev\/null 2>&1; then systemd-run /);
  const viaSystemd = cmd.split('; else ')[0];
  assert.match(viaSystemd, /--unit=vibe-self-update-1796655997 /);
  assert.match(viaSystemd, /--collect/);
  assert.match(viaSystemd, /StandardOutput=append:\/opt\/vibe\/logs\/self-update\.log/);
  assert.match(viaSystemd, /StandardError=append:\/opt\/vibe\/logs\/self-update\.log/);
  assert.match(viaSystemd, /--setenv="VIBE_DIR=\/opt\/vibe"/);
  assert.match(viaSystemd, /--setenv="APPLIANCE_DIR=\/opt\/vibe\/appliance"/);
  assert.match(viaSystemd, /\/bin\/bash "\/opt\/vibe\/appliance\/lib\/self-update\.sh" && echo launched$/);
  assert.doesNotMatch(viaSystemd, /setsid|nohup|[^&]&\s*echo/, 'no backgrounding in the systemd path');
});

test('setsid remains only as the fallback for hosts without systemd', () => {
  const cmd = loadLaunchCommand()(0);
  const fallback = cmd.split('; else ')[1];
  assert.match(fallback, /^setsid nohup env /);
  assert.match(fallback, /fi$/);
});

test('the command survives runOnHost quoting (no $ for the outer shells to expand)', () => {
  const cmd = loadLaunchCommand()(1);
  assert.doesNotMatch(cmd, /\$/);
  assert.doesNotMatch(cmd, /'/);
});
