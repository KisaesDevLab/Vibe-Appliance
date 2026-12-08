// console/lib/tailscale-serve.js — which tailnet HTTPS port fronts Caddy.
//
// Mirrors lib/tailscale-serve.sh; keep the two in step.
//
// `tailscale serve --https=<port> http://127.0.0.1:80` makes tailscaled
// listen on <tailnet-ip>:<port>. In LAN and domain mode Caddy publishes
// 0.0.0.0:443 itself, and the kernel refuses that bind while tailscaled
// holds 443, so Caddy cannot start. Tailscale mode binds Caddy to
// 127.0.0.1 and leaves 443 to tailscaled.
//
//   tailscale mode     → 443   https://<host>.<tailnet>.ts.net
//   lan / domain mode  → 8443  https://<host>.<tailnet>.ts.net:8443

'use strict';

const CADDY_TARGET = 'http://127.0.0.1:80';
const CADDY_PROXIES = new Set([
  'http://127.0.0.1:80', 'http://localhost:80', '127.0.0.1:80', 'localhost:80',
]);

function servePortForMode(mode) {
  return mode === 'tailscale' ? 443 : 8443;
}

// Ports (numbers, in config order) whose serve handler proxies to local
// Caddy, from `tailscale serve status --json` output. [] on bad input.
function caddyServePorts(jsonText) {
  let d;
  try { d = JSON.parse(jsonText || '{}') || {}; } catch { return []; }
  const out = [];
  for (const [hostPort, web] of Object.entries(d.Web || {})) {
    const port = Number(String(hostPort).split(':').pop());
    if (!Number.isInteger(port)) continue;
    const handlers = Object.values((web && web.Handlers) || {});
    const fronts = handlers.some(h => CADDY_PROXIES.has(String((h && h.Proxy) || '').replace(/\/+$/, '')));
    if (fronts && !out.includes(port)) out.push(port);
  }
  return out;
}

// The port to show for the tailnet HTTPS address: the mode's port when
// a rule is there, otherwise whichever port actually fronts Caddy.
function activeServePort(ports, mode) {
  if (!ports || ports.length === 0) return null;
  const want = servePortForMode(mode);
  return ports.includes(want) ? want : ports[0];
}

function tailnetBaseUrl(hostname, port) {
  if (!hostname) return null;
  return 'https://' + hostname + (port && port !== 443 ? ':' + port : '');
}

function serveCommand(mode) {
  return `sudo tailscale serve --bg --https=${servePortForMode(mode)} ${CADDY_TARGET}`;
}

// Put the Caddy rule on the mode's port and drop it from any other port.
// `create`: add the rule even when none exists (Connect). Without it, an
// absent rule stays absent (mode switch: move, never create). Other
// rules (Cockpit's :9090) are left alone. `tsHost(...args)` resolves to
// { code, stdout, stderr }.
async function convergeServe(tsHost, mode, { create = false } = {}) {
  const want = servePortForMode(mode);
  const status = await tsHost('serve', 'status', '--json');
  const ports = status.code === 0 ? caddyServePorts(status.stdout) : [];
  const result = { port: want, added: false, removed: [], errors: [] };
  if (ports.length === 0 && !create) return result;
  if (!ports.includes(want)) {
    const add = await tsHost('serve', '--bg', `--https=${want}`, CADDY_TARGET);
    if (add.code !== 0) {
      result.errors.push(`serve --https=${want}: ${(add.stderr || add.stdout || '').trim()}`);
      // Tailscale mode: the old rule (8443) harms nothing, so keep it and
      // the tailnet HTTPS address keeps working. Otherwise the old rule
      // is on 443 and keeps Caddy from starting, so it goes regardless.
      if (want === 443) return result;
    } else {
      result.added = true;
    }
  }
  for (const p of ports) {
    if (p === want) continue;
    const off = await tsHost('serve', `--https=${p}`, 'off');
    if (off.code === 0) result.removed.push(p);
    else result.errors.push(`serve --https=${p} off: ${(off.stderr || off.stdout || '').trim()}`);
  }
  return result;
}

module.exports = {
  CADDY_TARGET,
  servePortForMode,
  caddyServePorts,
  activeServePort,
  tailnetBaseUrl,
  serveCommand,
  convergeServe,
};
