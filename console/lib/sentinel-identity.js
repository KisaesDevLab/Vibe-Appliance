// console/lib/sentinel-identity.js — Vibe Sentinel's single sign-on, run on
// the host.
//
// Sentinel's settings live in /etc/vibe-sentinel, which the console
// container cannot see, so each identity.sh verb for it is one
// sentinel-identity host action (lib/host-runner.sh). stdout comes back in
// done/<id>.out - it can hold a break-glass password shown once - and is read
// here once and deleted; it is never in the transcript, and the runner
// deletes one left uncollected for an hour.
'use strict';

const fs = require('fs');
const path = require('path');

const PICKUP_MS = 90 * 1000;

function createSentinelIdentity({ enqueueHostAction, hostActionsDir, hostActionsLogDir, tailFile, pickupMs = PICKUP_MS, now = Date.now }) {
  function start(slug, verb) {
    return enqueueHostAction('sentinel-identity', slug, { verb });
  }

  // null while the host is still working on it; otherwise
  // { code, stdout, stderr, spawnError? } like identity.js's runIdentity.
  function result(id) {
    const doneP = path.join(hostActionsDir, 'done', `${id}.json`);
    const queuedP = path.join(hostActionsDir, 'queue', `${id}.json`);
    if (!fs.existsSync(doneP)) {
      const queuedFor = now() - Number(String(id).split('-')[0]);
      if (fs.existsSync(queuedP) && queuedFor > pickupMs) {
        // Take the request back so it cannot run later with nobody waiting
        // for its output. The runner claims with the same kind of rename,
        // so exactly one of us wins; if it already has, keep waiting.
        const withdrawn = path.join(hostActionsDir, `.withdrawn-${id}`);
        try { fs.renameSync(queuedP, withdrawn); } catch { return null; }
        try { fs.unlinkSync(withdrawn); } catch { /* gone */ }
        return { code: null, stdout: '', stderr: '',
          spawnError: `the host did not pick up the request in ${Math.round(pickupMs / 1000)} seconds (action ${id}), so it was withdrawn and nothing changed. `
            + 'The host-action runner is not running, or is busy with a long action such as a Sentinel install. '
            + 'Diagnose: sudo vibe doctor ; Fix: wait for the other action to finish, or sudo bash /opt/vibe/appliance/infra/host-runner-install.sh, then try again.' };
      }
      return null;
    }
    let done = {};
    try { done = JSON.parse(fs.readFileSync(doneP, 'utf8')); } catch { /* exit unknown */ }
    const outP = path.join(hostActionsDir, 'done', `${id}.out`);
    let stdout = '';
    try { stdout = fs.readFileSync(outP, 'utf8'); } catch { /* nothing printed, or already collected */ }
    try { fs.unlinkSync(outP); } catch { /* already gone */ }
    let stderr = '';
    try { stderr = tailFile(path.join(hostActionsLogDir, `${id}.log`), 16 * 1024); } catch { /* no transcript */ }
    if (done.action === 'rejected') {
      return { code: null, stdout: '', stderr, spawnError: done.note || 'the host refused the request' };
    }
    return { code: Number.isInteger(done.exit_code) ? done.exit_code : null, stdout, stderr };
  }

  // For the short verbs (breakglass-status): queue and wait.
  async function run(slug, verb, { pollMs = 1000 } = {}) {
    const id = start(slug, verb);
    for (;;) {
      const r = result(id);
      if (r) return r;
      await new Promise((resolve) => setTimeout(resolve, pollMs));
    }
  }

  return { start, result, run };
}

module.exports = { createSentinelIdentity, PICKUP_MS };
