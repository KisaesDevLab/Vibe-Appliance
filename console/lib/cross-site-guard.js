'use strict';
// cross-site-guard.js — refuse state-changing admin requests that a
// browser sent on behalf of another site.
//
// Why: the console's admin login is HTTP Basic, and a browser re-sends
// cached Basic credentials on a form POST that a hostile page submits to
// the console. Without this guard such a page could, while the firm's
// admin is signed in, drive any POST under /admin or /api — including the
// proxied Vibe Backup and Vibe Standby panels, whose bodies the console
// streams through untouched (a text/plain form body can be shaped into
// valid JSON).
//
// Scope: only requests that carry an Authorization header and use an
// unsafe method. Unauthenticated requests and server-to-server calls
// (no browser, so no Sec-Fetch-Site and no Origin) are untouched.
//
// Rule:
//   1. Sec-Fetch-Site (every current browser sends it): allow only
//      "same-origin" and "none" (typed URL / bookmark). "same-site" is
//      refused too — in subdomain mode a sibling app's page is same-site
//      but must not drive the console.
//   2. Otherwise, if Origin is present, it must match the Host header
//      (Caddy and cloudflared both pass the browser's Host through).
//   3. Neither header: allow (non-browser client, or a very old browser).

const SAFE = new Set(['GET', 'HEAD', 'OPTIONS']);

function originMatchesHost(origin, host) {
  if (!origin || origin === 'null') return false;
  try {
    return new URL(origin).host.toLowerCase() === String(host || '').toLowerCase();
  } catch {
    return false;
  }
}

function isCrossSite(req) {
  if (SAFE.has(req.method)) return false;
  if (!req.headers.authorization) return false;
  const site = req.headers['sec-fetch-site'];
  if (site) return !(site === 'same-origin' || site === 'none');
  const origin = req.headers.origin;
  if (origin !== undefined) return !originMatchesHost(origin, req.headers.host);
  return false;
}

function crossSiteGuard(req, res, next) {
  if (!isCrossSite(req)) return next();
  res.status(403).type('text/plain').send(
    'Refused: this request came from another website.\n' +
    'If you clicked a button in the Vibe admin page and saw this, reload the admin page and try again.\n');
}

module.exports = { crossSiteGuard, isCrossSite };
