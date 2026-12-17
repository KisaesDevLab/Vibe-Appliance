// console/lib/doctor-run.js — runs doctor.sh for the page and the chat.
//
// One run at a time: a second caller (the admin chat, a second tab) gets the
// result of the run already in progress. Because callers share it, a hung
// run would block all of them until the console restarted, so it is killed
// at a time limit. Read-only; nothing to reverse.

'use strict';

const { spawn } = require('node:child_process');

// report({ code, stdout, stderr }) turns a finished run into what callers get.
function createDoctorRunner({ command, args, env, report = (r) => r, timeoutMs = 3 * 60 * 1000 }) {
  let current = null;

  const once = () => new Promise((resolve, reject) => {
    // Its own process group, so the limit also ends a hung curl or docker.
    const child = spawn(command, args, { env, stdio: ['ignore', 'pipe', 'pipe'], detached: process.platform !== 'win32' });
    let stdout = '';
    let stderr = '';
    child.stdout.on('data', (d) => { stdout += d; });
    child.stderr.on('data', (d) => { stderr += d; });
    const timer = setTimeout(() => {
      try { if (process.platform === 'win32') child.kill('SIGKILL'); else process.kill(-child.pid, 'SIGKILL'); } catch { /* already gone */ }
      reject(Object.assign(new Error(
        `doctor did not finish within ${Math.round(timeoutMs / 1000)} seconds and was stopped. A check is hanging, often Docker or DNS. To see which one, run: sudo bash /opt/vibe/appliance/doctor.sh`,
      ), { code: 'DOCTOR_TIMEOUT' }));
    }, timeoutMs);
    child.on('error', (err) => { clearTimeout(timer); reject(err); });
    child.on('close', (code) => { clearTimeout(timer); resolve({ code, stdout, stderr }); });
  });

  return () => {
    if (!current) current = once().then(report).finally(() => { current = null; });
    return current;
  };
}

module.exports = { createDoctorRunner };
