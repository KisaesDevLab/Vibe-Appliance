// console/lib/sentinel-setup.js
//
// The rules behind the Apps tab's Sentinel section and the Set up Sentinel
// flow, kept free of Express, Docker and the filesystem so node --test runs
// them as they are. server.js uses them for the catalog and to refuse a bad
// install request; admin.html loads the same file (/static/sentinel-setup.js)
// so the form refuses the same answers as the user types.
//
// The answer checks mirror vibe-sentinel-installer's lib/validate.sh
// (comp_control_check, cidr_check). The installer runs them again on the
// config it is handed; checking here means the operator fixes a typo in the
// form instead of reading a failed install.
'use strict';

// --- catalog state -----------------------------------------------------

const runtimeOf = (m) => (m && m.runtime) || 'appliance';

// Sentinel is installed on this server once any of its units is enabled:
// lib/host-runner.sh's sentinel-install marks the card it started from
// enabled when the installer finishes, and nothing else enables a sentinel
// unit before the installer has run.
function sentinelInstalled(manifests, stateApps) {
  const apps = stateApps || {};
  return Object.values(manifests || {}).some(
    (m) => runtimeOf(m) === 'sentinel' && apps[m.slug] && apps[m.slug].enabled === true);
}

// The buttons a Sentinel card offers. Before Sentinel is installed there is
// nothing a single card can do - Enable would only fail with "Sentinel is
// not installed" - so the section carries one Set up Sentinel button and
// the cards none.
function sentinelCardActions(app, installed) {
  if (!installed) return [];
  return app.enabled ? ['disable'] : ['enable'];
}

// --- answers -----------------------------------------------------------

const COMP_CONTROL_MIN_LEN = 15;
const NON_ANSWERS = ['none', 'n/a', 'na', 'no', 'nothing', 'tbd', 'todo'];

// Examples shown beside each Security Six module's control field.
const COMP_CONTROL_EXAMPLES = {
  mesh:  ['Firm uses Tailscale with MFA on every device', 'Office VPN (WireGuard) with per-user keys'],
  keys:  ['Firm uses 1Password Business with enforced MFA', 'Bitwarden Teams (cloud) with 2FA required'],
  pulse: ['Uptime Robot monitors every client-facing site', 'MSP monitors all servers 24x7 and pages us'],
  print: ['Printers on an isolated VLAN, firmware patched monthly', 'Only a home-office printer; no shared printers'],
};

// null when the text can stand on the firm record; otherwise the reason.
function compControlProblem(moduleId, text) {
  const id = String(moduleId || '').replace(/^sentinel-/, '');
  const norm = String(text || '').trim().toLowerCase();
  if (!norm) return 'An answer is required: the scorecard needs to say what covers this control.';
  if ([id, `sentinel-${id}`, `${id} module`, ...NON_ANSWERS].includes(norm)) {
    return `"${String(text).trim()}" does not say what the firm uses instead. Name the product or process.`;
  }
  if (norm.length < COMP_CONTROL_MIN_LEN) {
    return `That is too short to describe a control (${norm.length} characters; at least ` +
      `${COMP_CONTROL_MIN_LEN}). Say what the firm uses and how.`;
  }
  return null;
}

// { ok: true, network } for a network address; { ok: false, network } when
// host bits are set (network is the one to use); { ok: false, error } when
// it is not a subnet at all.
function checkCidr(cidr) {
  const s = String(cidr || '').trim();
  const m = /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})\/(\d{1,2})$/.exec(s);
  if (!m) return { ok: false, error: `"${s}" is not a subnet in CIDR form (for example 192.168.1.0/24).` };
  const oct = m.slice(1, 5).map(Number);
  if (oct.some((n) => n > 255)) return { ok: false, error: `"${s}" has a number above 255.` };
  const prefix = Number(m[5]);
  if (prefix > 32) return { ok: false, error: `"${s}" has a prefix above /32.` };
  const ip = ((oct[0] << 24) | (oct[1] << 16) | (oct[2] << 8) | oct[3]) >>> 0;
  const mask = prefix === 0 ? 0 : (0xFFFFFFFF << (32 - prefix)) >>> 0;
  const net = (ip & mask) >>> 0;
  const network = [24, 16, 8, 0].map((sh) => (net >>> sh) & 255).join('.') + '/' + prefix;
  return net === ip ? { ok: true, network } : { ok: false, network };
}

// One message per subnet that is wrong; [] when every one is fine.
function subnetProblems(list) {
  const out = [];
  for (const cidr of list) {
    const r = checkCidr(cidr);
    if (r.ok) continue;
    out.push(r.error || `${String(cidr).trim()} is not a network address; use ${r.network}.`);
  }
  return out;
}

// --- Vibe Auth ---------------------------------------------------------

// The one URL form the installer accepts: https, a host, nothing after it.
function normalizeVibeAuthUrl(raw) {
  let u;
  try { u = new URL(String(raw || '').trim()); } catch { return null; }
  if (u.protocol !== 'https:' || !u.hostname || u.username || u.password) return null;
  return `https://${u.host}`;
}

// What the two health answers mean, in the installer's words
// (preflight/identity.sh). ak/br are HTTP codes, or 0 when nothing answered.
function vibeAuthVerdict(ak, br) {
  const up = (c) => c >= 200 && c < 400;
  if (up(ak) && up(br)) return { ok: true, message: 'Vibe Auth answers: Authentik at /auth/ and the broker at /vibe-auth/.' };
  if (ak === 0 && br === 0) return { ok: false, message: 'Nothing answered at that address (no DNS record, refused, or timed out).' };
  if (up(ak)) return { ok: false, message: `Authentik answers, but the Vibe Auth broker does not (/vibe-auth/health returned ${br}). Vibe Auth is not installed on that host, or /vibe-auth/ is not routed there.` };
  if (up(br)) return { ok: false, message: `The broker answers, but Authentik does not (/auth/-/health/live/ returned ${ak}). It may still be starting; wait a few minutes.` };
  return { ok: false, message: `Something answers, but it is not Vibe Auth (/auth/ returned ${ak}, /vibe-auth/ returned ${br}). Check the address.` };
}

// --- the panel ---------------------------------------------------------

// Continue is offered when Vibe Auth answers and the operator has ticked
// the two things only they can know. auditd is reported, never a gate: the
// Sentinel installer installs it when it is missing.
function prereqsReady({ vibeAuthOk, cloudflareConfirmed, smtpConfirmed }) {
  return vibeAuthOk === true && cloudflareConfirmed === true && smtpConfirmed === true;
}

// The Cloudflare permissions the chosen modules need, from the installer's
// preflight/cloudflare-scopes.json (copied to the appliance by the
// sentinel-prereqs host action). Module ids without the sentinel- prefix.
function requiredScopes(scopesDoc, modules, vaultwardenMode) {
  if (!scopesDoc || !Array.isArray(scopesDoc.scopes)) return [];
  const mods = new Set((modules || []).map((m) => String(m).replace(/^sentinel-/, '')));
  return scopesDoc.scopes.filter((s) => {
    // `when` absent = always; otherwise every key in it must hold.
    const w = s.when || {};
    if (w.module !== undefined && !mods.has(w.module)) return false;
    if (w.vaultwarden_mode !== undefined && (vaultwardenMode || 'tunnel') !== w.vaultwarden_mode) return false;
    return true;
  });
}

const api = {
  sentinelInstalled, sentinelCardActions,
  COMP_CONTROL_MIN_LEN, COMP_CONTROL_EXAMPLES, compControlProblem,
  checkCidr, subnetProblems,
  normalizeVibeAuthUrl, vibeAuthVerdict,
  prereqsReady, requiredScopes,
};

if (typeof module !== 'undefined' && module.exports) module.exports = api;
if (typeof window !== 'undefined') window.SentinelSetup = api;
