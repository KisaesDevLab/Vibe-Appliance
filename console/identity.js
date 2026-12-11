// console/identity.js — admin routes for Vibe Auth single sign-on.
//
// Everything here is a thin, manifest-driven front for lib/identity.sh:
// the console never decides what SSO means for an app, it spawns the
// script FILE with an argv array (`/bin/bash lib/identity.sh <action>
// <slug> [arg]`) and relays exit code + output, exactly like runToggle in
// server.js does for enable/disable. Which apps appear is read from the
// manifests (`sso.capable`, `provides: ["identity"]`) plus what the host
// reports at runtime: identity.sh probes every ENABLED app whose manifest
// has no sso block at GET /auth/status (the endpoint every product built
// on @kisaesdevlab/vibe-auth serves), so an app that gains SSO in a
// release ahead of the appliance's vendored manifest still shows up. No
// `if (slug === 'vibe-auth')` anywhere in this file.
//
// Security notes:
//   - every route is admin-gated (deps.requireAdmin) and slugs are
//     validated against SLUG_RE + the manifest table before any spawn;
//   - nothing from the request is ever interpolated into a shell string;
//   - the one-time setup token from `identity.sh setup-token` is
//     returned to the admin browser ONCE and never logged.
//
// Kept out of server.js so the route logic is unit-testable with a fake
// spawner (see tests/console/identity.test.js).

'use strict';

const path = require('path');

const MODES = ['local', 'both', 'oidc_only'];
const ACCESS_SEEDS = ['everyone', 'none'];
const STATUS_CONCURRENCY = 3;

function isSsoCapable(m) {
  return !!(m && m.sso && m.sso.capable === true);
}

function providesIdentity(m) {
  return !!(m && Array.isArray(m.provides) && m.provides.includes('identity'));
}

// Vibe Sentinel's units are installed by its own installer, on the host:
// their sign-on settings live in /etc/vibe-sentinel, which this container
// cannot see. Their actions run as the sentinel-identity host action and
// their status comes from the fact the host records (identity.sh
// report-host).
function isSentinelUnit(m) {
  return !!m && m.runtime === 'sentinel';
}

// The script prints one JSON document on stdout. Be lenient about any
// stray log line ahead of it: fall back to the last line that looks
// like an object before giving up.
function parseJsonOutput(stdout) {
  const text = String(stdout || '').trim();
  if (!text) return null;
  try { return JSON.parse(text); } catch { /* fall through */ }
  const lines = text.split('\n').map(l => l.trim()).filter(l => l.startsWith('{'));
  for (let i = lines.length - 1; i >= 0; i--) {
    try { return JSON.parse(lines[i]); } catch { /* keep looking */ }
  }
  return null;
}

// Run up to `limit` async jobs at once, preserving result order.
async function mapLimit(items, limit, fn) {
  const out = new Array(items.length);
  let next = 0;
  async function worker() {
    while (next < items.length) {
      const i = next++;
      out[i] = await fn(items[i], i);
    }
  }
  const n = Math.max(1, Math.min(limit, items.length));
  await Promise.all(Array.from({ length: n }, worker));
  return out;
}

module.exports = function registerIdentityRoutes(app, deps) {
  const {
    requireAdmin, MANIFESTS, APPLIANCE_DIR, VIBE_DIR, log, SLUG_RE,
  } = deps;
  // readState() -> state.json object; optional (unit tests omit it). With
  // it, enabled-ness is known up front and undeclared enabled apps are
  // probed for runtime SSO support; without it only declared apps appear.
  const readState = typeof deps.readState === 'function' ? deps.readState : null;
  if (typeof requireAdmin !== 'function') throw new Error('identity routes need deps.requireAdmin');
  if (!MANIFESTS) throw new Error('identity routes need deps.MANIFESTS');

  const IDENTITY_SCRIPT = deps.IDENTITY_SCRIPT || path.join(APPLIANCE_DIR, 'lib', 'identity.sh');
  const trim = deps.trim || ((s) => s);
  const testRateLimit = deps.testRateLimit || ((_req, _res, next) => next());
  const passthrough = (_req, _res, next) => next();
  // Rebase rewrites every SSO app's env and issuer — that is a global
  // operation in server.js's lock model, so it runs under globalOp when
  // the caller provides one.
  const rebaseGate = typeof deps.globalOp === 'function' ? deps.globalOp('sso-rebase') : passthrough;
  // Per-slug lock helpers; when absent (unit tests) actions are unlocked.
  const acquireSlugLock = deps.acquireSlugLock || (() => true);
  const releaseSlugLock = deps.releaseSlugLock || (() => {});
  // tryGlobalLock(action) -> release function, or null while anything else
  // runs. The res-less form, for background work; without it (unit tests
  // that do not pass one) the firm-name sync below never runs.
  const tryGlobalLock = typeof deps.tryGlobalLock === 'function' ? deps.tryGlobalLock : null;

  // spawnScript(argv) -> ChildProcess. server.js passes a closure that
  // adds the console's env and child tracking; the default is the plain
  // spawn so the module still works standalone.
  // runOnHost(slug, verb) -> Promise<{ code, stdout, stderr, spawnError }>:
  // one identity.sh verb for a Sentinel unit, run on the host (server.js
  // queues the sentinel-identity host action). Without it (unit tests that
  // do not pass one) Sentinel actions answer that the host is needed.
  const runOnHost = typeof deps.runOnHost === 'function' ? deps.runOnHost : null;
  // The long Sentinel verbs (register, rotate, disable, mode, rotate-
  // breakglass) take minutes - Sentinel's API restarts - and a request held
  // that long can be cut by a proxy (Cloudflare stops at ~100 s) with the
  // one-time password in it. So they answer 202 { hostAction } at once and
  // the panel polls GET /api/v1/identity/:slug/host-result/:id.
  // startOnHost(slug, verb) -> id; hostResult(id) -> null while running,
  // else the runIdentity-shaped result.
  const startOnHost = typeof deps.startOnHost === 'function' ? deps.startOnHost : null;
  const hostResult = typeof deps.hostResult === 'function' ? deps.hostResult : null;
  const HA_ID_RE = deps.HA_ID_RE || /^[0-9]{10,16}-[a-f0-9]{8}$/;

  const spawnScript = deps.spawnScript || ((argv) => require('child_process').spawn('/bin/bash', argv, {
    env: { ...process.env, APPLIANCE_DIR, VIBE_DIR, NO_COLOR: '1' },
    stdio: ['ignore', 'pipe', 'pipe'],
  }));

  // Promise wrapper around one script run. Resolves (never rejects) with
  // { code, stdout, stderr, spawnError }. `code` is null when the child
  // could not be started at all.
  function runIdentity(args, action, extra = {}) {
    return new Promise((resolve) => {
      log('info', 'spawn identity', { action, ...extra });
      let child;
      try {
        child = spawnScript([IDENTITY_SCRIPT, ...args]);
      } catch (err) {
        log('error', 'identity spawn failed', { action, ...extra, err: err.message });
        resolve({ code: null, stdout: '', stderr: err.message, spawnError: err.message });
        return;
      }
      let stdout = ''; let stderr = '';
      let settled = false;
      const settle = (r) => { if (!settled) { settled = true; resolve(r); } };
      child.stdout.on('data', (d) => { stdout += d.toString(); });
      child.stderr.on('data', (d) => { stderr += d.toString(); });
      child.on('error', (err) => {
        log('error', 'identity spawn failed', { action, ...extra, err: err.message });
        settle({ code: null, stdout, stderr: stderr || err.message, spawnError: err.message });
      });
      child.on('exit', (code) => {
        // Output is deliberately NOT logged: setup-token prints a secret.
        log('info', 'identity finished', { action, ...extra, code });
        settle({ code, stdout, stderr });
      });
    });
  }

  function sendResult(res, action, slug, r) {
    if (r.spawnError && r.onHost) {
      return res.status(500).json({ error: 'host action failed', detail: r.spawnError, action, slug });
    }
    if (r.spawnError) {
      return res.status(500).json({
        error: 'spawn failed',
        detail: r.spawnError + ' — is lib/identity.sh present under ' + APPLIANCE_DIR + '? ' +
                'Run the appliance self-update to restore it, then retry.',
        action, slug,
      });
    }
    res.status(r.code === 0 ? 200 : 500).json({
      action,
      slug,
      exit_code: r.code,
      stdout: trim(r.stdout),
      stderr: trim(r.stderr),
    });
  }

  // ----- firm name on every product's sign-in button ---------------------
  //
  // Enabling vibe-auth registers every product before its setup wizard has
  // run, so each one's button read "Sign in with Vibe Auth" until someone
  // registered it again. Once the broker reports setup done, run
  // `identity.sh sync-idp-name` in the background: it rewrites
  // VIBE_OIDC_IDP_NAME and recreates only the products whose name differs
  // (a broker GET per registered product otherwise). Single-flight, under
  // the global lock like rebase (it recreates products one after another);
  // when the lock is busy, the broker is not ready, or a product failed,
  // the next panel load tries again. Once it has converged it stays quiet
  // until the console restarts: the firm name is set by the wizard, once.
  const idpSync = { running: false, converged: false };
  function syncIdpNameInBackground() {
    if (!tryGlobalLock || idpSync.running || idpSync.converged) return;
    const release = tryGlobalLock('sso-idp-name');
    if (!release) return;
    idpSync.running = true;
    runIdentity(['sync-idp-name'], 'sso-idp-name').then((r) => {
      const out = r.code === 0 ? parseJsonOutput(r.stdout) : null;
      if (out && out.ready === true && Array.isArray(out.failed) && out.failed.length === 0) {
        idpSync.converged = true;
        if (Array.isArray(out.updated) && out.updated.length) {
          log('info', 'sign-in label updated to the firm name', { updated: out.updated });
        }
      } else if (!out || out.ready !== false) {
        log('warn', 'firm-name sync incomplete; retrying on the next panel load', {
          code: r.code, failed: out && out.failed, err: trim(r.stderr),
        });
      }
    }).catch((err) => {
      log('warn', 'firm-name sync threw', { err: err.message });
    }).finally(() => {
      idpSync.running = false;
      release();
    });
  }

  // Validate :slug and look up its manifest. Sends the 4xx itself and
  // returns null when the request is bad. SSO capability is NOT gated
  // here on the manifest: the script is authoritative (declared in the
  // manifest OR detected at runtime) and refuses with a precise message
  // otherwise. The identity provider itself can never be a target.
  function ssoManifestOr4xx(slug, res) {
    if (typeof slug !== 'string' || !SLUG_RE.test(slug)) {
      res.status(400).json({ error: 'invalid slug' });
      return null;
    }
    const m = MANIFESTS[slug];
    if (!m) {
      res.status(404).json({ error: 'unknown app' });
      return null;
    }
    if (providesIdentity(m)) {
      res.status(400).json({
        error: 'not sso-capable',
        detail: `${m.displayName || slug} is the identity provider; it is not registered with itself.`,
      });
      return null;
    }
    return m;
  }

  // enabled-ness from state.json: true/false, or null when unknown.
  function enabledMap() {
    if (!readState) return null;
    let state;
    try { state = readState(); } catch { return null; }
    const apps = (state && state.apps) || {};
    const out = {};
    for (const slug of Object.keys(MANIFESTS)) out[slug] = !!(apps[slug] && apps[slug].enabled === true);
    return out;
  }

  // identity.sh for this manifest: on the host for a Sentinel unit (except
  // `access`, which only talks to the broker), here for everything else.
  function runFor(m, argv, action, extra = {}) {
    if (!isSentinelUnit(m) || argv[0] === 'access') return runIdentity(argv, action, extra);
    if (!runOnHost) {
      return Promise.resolve({ code: null, stdout: '', stderr: '', onHost: true,
        spawnError: 'Vibe Sentinel\'s single sign-on runs on the host, and host actions are not available here' });
    }
    log('info', 'identity on host', { action, verb: hostVerb(argv), ...extra });
    return runOnHost(m.slug, hostVerb(argv)).then((r) => ({ ...r, onHost: true }));
  }

  function hostVerb(argv) {
    return argv[0] === 'mode' ? `mode:${argv[2]}` : argv[0];
  }

  // A Sentinel unit's status, as the host last recorded it.
  function sentinelReported(m) {
    if (!readState) return null;
    let fact = null;
    try { fact = ((readState().host_services || {})['sso:' + m.slug]) || null; } catch { return null; }
    if (!fact || !fact.detail) return null;
    try { return { ...JSON.parse(fact.detail), reportedAt: fact.at || null }; } catch { return null; }
  }

  async function statusFor(m, enabled) {
    const slug = m.slug;
    // --no-verify: the list stays fast; break-glass verification (a docker
    // exec per app) loads lazily from GET …/breakglass.
    let parsed;
    let r = { code: 0, stdout: '', stderr: '' };
    if (isSentinelUnit(m)) {
      // Not a host action per panel load: the host records it after every
      // Sentinel sign-on action and from bootstrap and doctor.
      parsed = sentinelReported(m);
    } else {
      r = await runIdentity(['status', slug, '--no-verify'], 'sso-status', { slug });
      parsed = r.code === 0 ? parseJsonOutput(r.stdout) : null;
    }
    const declared = isSsoCapable(m);
    const base = {
      slug,
      displayName: m.displayName || slug,
      ssoCapable: declared,
      declared,
      detected: false,
      enabled: enabled == null ? null : !!enabled,
      providesIdentity: providesIdentity(m),
      edgeGate: !!(m.sso && m.sso.edgeGate),
      breakglassService: (m.sso && m.sso.breakglassService) || null,
      // What the operator types at the product's /login/local page. Products
      // that validate the field as an email name the full address.
      breakglassIdentifier: (m.sso && m.sso.breakglassIdentifier) || 'vibe-breakglass',
      // false when the product has no break-glass account by design (MyBooks):
      // shown as "not provided", never as a failure; oidc_only stays refused.
      breakglassProvided: !(m.sso && m.sso.breakglassProvided === false),
    };
    if (!parsed) {
      return {
        ...base,
        registered: false,
        mode: null,
        breakglass: false,
        issuer: null,
        vibeAuthEnabled: null,
        vibeAuthHealthy: null,
        error: isSentinelUnit(m)
          ? 'This server has not reported Sentinel\'s single sign-on yet (it does after Sentinel is installed, and on every sudo vibe doctor).'
          : r.code === 0
          ? 'identity.sh status printed no JSON'
          : (trim(r.stderr) || `identity.sh status exited ${r.code}`),
        exit_code: r.code,
      };
    }
    const merged = { ...base, ...parsed, slug };
    // The script's view wins where it reports; the manifest fills the rest.
    merged.declared = declared || parsed.declared === true;
    merged.detected = parsed.detected === true;
    // A registered app stays capable (and listed) while its api is down:
    // detection alone would drop an app registered through it.
    merged.ssoCapable = merged.declared || merged.detected || merged.registered === true;
    if (merged.enabled == null && typeof parsed.enabled === 'boolean') merged.enabled = parsed.enabled;
    // Sentinel counts as enabled when installed on the host (it may have
    // been installed from a shell, with no card ever enabled).
    if (isSentinelUnit(m) && typeof parsed.enabled === 'boolean') merged.enabled = parsed.enabled;
    if (isSentinelUnit(m)) merged.reportedAt = parsed.reportedAt || null;
    return merged;
  }

  // Run every identity provider, every app whose manifest declares SSO,
  // and every ENABLED app that might have gained SSO at runtime through
  // `status`, then ask the broker for its setup state. Apps that are
  // neither declared, registered nor detected are dropped from the answer.
  async function collectIdentity() {
    const all = Object.values(MANIFESTS);
    const enabled = enabledMap();
    const providers = all.filter(providesIdentity);
    const declaredApps = all.filter(m => isSsoCapable(m) && !providesIdentity(m));
    // Runtime candidates: enabled, undeclared, and with a routed api tier
    // to probe (a manifest without `routing` has nothing to answer).
    const candidates = enabled
      ? all.filter(m => !isSsoCapable(m) && !providesIdentity(m) && enabled[m.slug] && m.routing)
      : [];
    const targets = [...providers, ...declaredApps, ...candidates];

    const statuses = await mapLimit(targets, STATUS_CONCURRENCY,
      (m) => statusFor(m, enabled ? enabled[m.slug] : null));
    const providerStatuses = statuses.filter(s => s.providesIdentity);
    const apps = statuses
      .filter(s => !s.providesIdentity && (s.declared || s.detected || s.registered === true))
      // Enabled apps first (they are the ones to configure), then by name.
      .sort((a, b) => (Number(b.enabled === true) - Number(a.enabled === true))
        || String(a.displayName).localeCompare(String(b.displayName)));

    // Broker state: prefer what the provider's own status says; fall
    // back to any app status (every status carries vibeAuth* fields).
    const witness = providerStatuses.find(s => !s.error)
      || statuses.find(s => !s.error && s.vibeAuthEnabled != null)
      || null;
    const vibeAuth = {
      installed: providers.length > 0,
      slug: providers.length ? providers[0].slug : null,
      displayName: providers.length ? (providers[0].displayName || providers[0].slug) : null,
      enabled: witness ? !!witness.vibeAuthEnabled : false,
      healthy: witness ? !!witness.vibeAuthHealthy : false,
      setupDone: null,
      setupUrl: null,
      error: null,
    };
    if (providerStatuses.length && providerStatuses.every(s => s.error)) {
      vibeAuth.error = providerStatuses[0].error;
    }

    // LAN-mode address drift (DHCP): every registered redirect URI still
    // names the old address, so every SSO sign-in fails at once while local
    // sign-in keeps working. Nothing else surfaces it.
    if (vibeAuth.installed && vibeAuth.enabled) {
      const d = await runIdentity(['address-drift'], 'sso-address-drift');
      const drift = d.code === 0 ? parseJsonOutput(d.stdout) : null;
      if (drift && drift.drift === true) vibeAuth.addressDrift = drift;
    }

    if (vibeAuth.installed && vibeAuth.enabled) {
      const r = await runIdentity(['setup-token'], 'sso-setup-token');
      const st = r.code === 0 ? parseJsonOutput(r.stdout) : null;
      if (st) {
        vibeAuth.setupDone = !!st.done;
        vibeAuth.setupUrl = typeof st.url === 'string' ? st.url : null;
        // The token is shown ONCE, only while setup is pending, and only
        // in this response — never in a log line.
        if (!st.done && typeof st.token === 'string' && st.token) {
          vibeAuth.setupToken = st.token;
        }
        // Fire-and-forget: this response never waits on a recreate.
        if (st.done) syncIdpNameInBackground();
      } else {
        vibeAuth.error = vibeAuth.error
          || trim(r.stderr)
          || 'identity.sh setup-token printed no JSON';
      }
    }
    return { vibeAuth, apps };
  }

  // ----- routes ---------------------------------------------------------

  app.get('/api/v1/identity', requireAdmin, async (_req, res) => {
    try {
      res.json(await collectIdentity());
    } catch (err) {
      log('error', 'identity status failed', { err: err.message });
      res.status(500).json({
        error: 'identity status failed',
        detail: err.message + ' — diagnose: sudo bash /opt/vibe/appliance/lib/identity.sh status <slug>',
      });
    }
  });

  // Registered before /:slug routes so POST /identity/rebase can never be
  // read as a slug.
  app.post('/api/v1/identity/rebase', requireAdmin, testRateLimit, rebaseGate, async (_req, res) => {
    const r = await runIdentity(['rebase'], 'sso-rebase');
    sendResult(res, 'rebase', null, r);
  });

  // Same global gate as rebase: it restarts vibe-auth and every registered
  // product, one after another.
  app.post('/api/v1/identity/reapply-address', requireAdmin, testRateLimit, rebaseGate, async (_req, res) => {
    const r = await runIdentity(['reapply-address'], 'sso-reapply-address');
    sendResult(res, 'reapply-address', null, r);
  });

  // ----- client portal (LANDING_REQUIRE_VIBE_AUTH) ------------------------
  //
  // The landing page registers with the broker as the edge-only
  // pseudo-product "vibe-portal" (lib/identity.sh portal-gate). It has no
  // manifest, so these routes take no :slug and never consult MANIFESTS.
  // Turning the gate on or off is the Settings → Landing page toggle (the
  // save runs `portal-gate on` / the landing-gate job); here: its status,
  // and who may sign in. Registered before the /:slug routes so
  // "portal-gate" is never read as a slug.
  const PORTAL_LOCK = 'vibe-portal';

  app.get('/api/v1/identity/portal-gate', requireAdmin, async (_req, res) => {
    const r = await runIdentity(['portal-gate', 'status'], 'sso-portal-status');
    if (r.spawnError) return sendResult(res, 'portal-gate-status', null, r);
    const parsed = r.code === 0 ? parseJsonOutput(r.stdout) : null;
    if (!parsed) {
      return res.status(500).json({
        error: 'client portal status unavailable',
        detail: trim(r.stderr) || 'identity.sh portal-gate status printed no JSON — diagnose: sudo vibe identity portal-gate status',
        exit_code: r.code,
      });
    }
    res.json(parsed);
  });

  app.get('/api/v1/identity/portal-gate/access', requireAdmin, async (_req, res) => {
    const r = await runIdentity(['portal-gate', 'access'], 'sso-portal-access-read');
    if (r.spawnError) return sendResult(res, 'portal-gate-access', null, r);
    const parsed = r.code === 0 ? parseJsonOutput(r.stdout) : null;
    if (!parsed) {
      return res.status(500).json({
        error: 'access unavailable',
        detail: trim(r.stderr) || 'identity.sh portal-gate access printed no JSON',
        exit_code: r.code,
      });
    }
    res.json(parsed);
  });

  app.post('/api/v1/identity/portal-gate/access', requireAdmin, testRateLimit, async (req, res) => {
    const body = (req.body && typeof req.body === 'object') ? req.body : {};
    if (typeof body.restricted !== 'boolean') {
      return res.status(400).json({
        error: 'invalid access',
        detail: 'body must be { restricted: true | false, seed?: "everyone" | "none" }',
      });
    }
    const seed = body.seed === undefined ? 'none' : body.seed;
    if (!ACCESS_SEEDS.includes(seed)) {
      return res.status(400).json({
        error: 'invalid seed',
        detail: `seed must be one of: ${ACCESS_SEEDS.join(', ')}`,
      });
    }
    if (!acquireSlugLock(PORTAL_LOCK, 'sso-portal-access', res)) return;
    try {
      const r = await runIdentity(['portal-gate', 'access', body.restricted ? 'restricted' : 'open', seed], 'sso-portal-access');
      releaseSlugLock(PORTAL_LOCK);
      if (!res.headersSent) sendResult(res, 'portal-gate-access', null, r);
    } catch (err) {
      releaseSlugLock(PORTAL_LOCK);
      if (!res.headersSent) res.status(500).json({ error: 'spawn failed', detail: err.message });
    }
  });

  app.get('/api/v1/identity/:slug', requireAdmin, async (req, res) => {
    const m = ssoManifestOr4xx(req.params.slug, res);
    if (!m) return;
    try {
      res.json(await statusFor(m));
    } catch (err) {
      res.status(500).json({ error: 'identity status failed', detail: err.message });
    }
  });

  // One handler shape for register / rotate / disable / mode: validate,
  // take the slug lock, spawn, relay, release.
  async function runSlugAction(req, res, action, scriptArgs) {
    const slug = req.params.slug;
    const m = ssoManifestOr4xx(slug, res);
    if (!m) return;
    const lockName = 'sso-' + action;
    if (isSentinelUnit(m) && startOnHost && hostResult) {
      // Queued on the host; the runner runs one action at a time.
      let id;
      try {
        id = startOnHost(slug, hostVerb([action, slug, ...scriptArgs]));
      } catch (err) {
        return res.status(500).json({ error: 'host action failed', detail: 'could not queue it: ' + err.message, action, slug });
      }
      log('info', 'identity on host queued', { action, slug, id });
      return res.status(202).json({ pending: true, hostAction: id, action, slug });
    }
    if (!acquireSlugLock(slug, lockName, res)) return;
    let released = false;
    const release = () => { if (!released) { released = true; releaseSlugLock(slug); } };
    try {
      const r = await runFor(m, [action, slug, ...scriptArgs], lockName, { slug });
      release();
      if (!res.headersSent) sendResult(res, action, slug, r);
    } catch (err) {
      release();
      if (!res.headersSent) res.status(500).json({ error: 'spawn failed', detail: err.message, action, slug });
    }
  }

  // Poll target for a Sentinel action queued above: 202 while the host works
  // on it, then the result once (its output is deleted as it is read).
  app.get('/api/v1/identity/:slug/host-result/:id', requireAdmin, (req, res) => {
    const m = ssoManifestOr4xx(req.params.slug, res);
    if (!m) return;
    if (!isSentinelUnit(m) || !hostResult) return res.status(404).json({ error: 'no host actions for this app' });
    const id = req.params.id;
    if (typeof id !== 'string' || !HA_ID_RE.test(id)) return res.status(400).json({ error: 'invalid action id' });
    const r = hostResult(id);
    if (!r) return res.status(202).json({ pending: true, hostAction: id, slug: m.slug });
    sendResult(res, 'host-action', m.slug, { ...r, onHost: true });
  });

  app.post('/api/v1/identity/:slug/register', requireAdmin, testRateLimit, (req, res) =>
    runSlugAction(req, res, 'register', []));

  app.post('/api/v1/identity/:slug/rotate', requireAdmin, testRateLimit, (req, res) =>
    runSlugAction(req, res, 'rotate', []));

  app.post('/api/v1/identity/:slug/disable', requireAdmin, testRateLimit, (req, res) =>
    runSlugAction(req, res, 'disable', []));

  // ----- break-glass ----------------------------------------------------
  //
  // `breakglass` in the status list only means "a password is stored here".
  // This asks the PRODUCT: does the account exist, is it active and an
  // admin, is a required second factor enrolled, and does the stored
  // password still sign in? It docker-execs into the product, so it is a
  // separate, lazily-loaded call rather than part of every status row. The
  // answer carries no secret.
  app.get('/api/v1/identity/:slug/breakglass', requireAdmin, async (req, res) => {
    const m = ssoManifestOr4xx(req.params.slug, res);
    if (!m) return;
    const r = await runFor(m, ['breakglass-status', m.slug], 'sso-breakglass-status', { slug: m.slug });
    if (r.spawnError) return sendResult(res, 'breakglass-status', m.slug, r);
    const parsed = r.code === 0 ? parseJsonOutput(r.stdout) : null;
    if (!parsed) {
      return res.status(r.code === 0 ? 502 : 500).json({
        error: 'break-glass status unavailable',
        detail: trim(r.stderr) || 'identity.sh breakglass-status printed no JSON',
        slug: m.slug,
        exit_code: r.code,
      });
    }
    res.json(parsed);
  });

  // New break-glass password (also reactivates a disabled account). The old
  // password stops working immediately, so the UI must have warned and sent
  // confirm:true. The new password is in stdout, shown to this admin once.
  app.post('/api/v1/identity/:slug/rotate-breakglass', requireAdmin, testRateLimit, (req, res) => {
    const body = (req.body && typeof req.body === 'object') ? req.body : {};
    if (body.confirm !== true) {
      return res.status(400).json({
        error: 'confirmation required',
        detail: 'Rotating replaces the break-glass password: the one in the firm password manager stops ' +
                'working at once. Re-send with { confirm: true } and store the new password that is returned.',
      });
    }
    return runSlugAction(req, res, 'rotate-breakglass', []);
  });

  // ----- who may sign in (per-product access) ---------------------------
  //
  // Open = every firm user. Restricted = the people ticked in Vibe Auth →
  // Users, plus vibe-admin members. Enforced by the identity provider:
  // nothing is written to the product's env and nothing is recreated.
  app.get('/api/v1/identity/:slug/access', requireAdmin, async (req, res) => {
    const m = ssoManifestOr4xx(req.params.slug, res);
    if (!m) return;
    const r = await runIdentity(['access', m.slug], 'sso-access-read', { slug: m.slug });
    if (r.spawnError) return sendResult(res, 'access', m.slug, r);
    const parsed = r.code === 0 ? parseJsonOutput(r.stdout) : null;
    if (!parsed) {
      return res.status(500).json({
        error: 'access unavailable',
        detail: trim(r.stderr) || 'identity.sh access printed no JSON',
        slug: m.slug,
        exit_code: r.code,
      });
    }
    res.json(parsed);
  });

  app.post('/api/v1/identity/:slug/access', requireAdmin, testRateLimit, (req, res) => {
    const body = (req.body && typeof req.body === 'object') ? req.body : {};
    if (typeof body.restricted !== 'boolean') {
      return res.status(400).json({
        error: 'invalid access',
        detail: 'body must be { restricted: true | false, seed?: "everyone" | "none" }',
      });
    }
    const seed = body.seed === undefined ? 'none' : body.seed;
    if (!ACCESS_SEEDS.includes(seed)) {
      return res.status(400).json({
        error: 'invalid seed',
        detail: `seed must be one of: ${ACCESS_SEEDS.join(', ')}`,
      });
    }
    return runSlugAction(req, res, 'access', [body.restricted ? 'restricted' : 'open', seed]);
  });

  app.post('/api/v1/identity/:slug/mode', requireAdmin, testRateLimit, (req, res) => {
    const body = (req.body && typeof req.body === 'object') ? req.body : {};
    const mode = body.mode;
    if (typeof mode !== 'string' || !MODES.includes(mode)) {
      return res.status(400).json({
        error: 'invalid mode',
        detail: `body must be { mode: "${MODES.join('" | "')}" }`,
      });
    }
    // oidc_only turns local passwords off for everyone except the
    // break-glass account. The script refuses unless the product confirms
    // that account is usable (exists, active, admin, required second
    // factor enrolled, stored password still signs in) — a stored password
    // string is not evidence. The UI must also have shown its warning and
    // sent confirm:true, so an accidental POST can never lock a firm out.
    if (mode === 'oidc_only' && body.confirm !== true) {
      return res.status(400).json({
        error: 'confirmation required',
        detail: 'oidc_only disables local password sign-in for every account except ' +
                'vibe-breakglass. Re-send with { mode: "oidc_only", confirm: true } after ' +
                'confirming the break-glass password is stored in the firm password manager.',
      });
    }
    return runSlugAction(req, res, 'mode', [mode]);
  });
};

module.exports.MODES = MODES;
module.exports.ACCESS_SEEDS = ACCESS_SEEDS;
module.exports.parseJsonOutput = parseJsonOutput;
module.exports.isSsoCapable = isSsoCapable;
module.exports.providesIdentity = providesIdentity;
module.exports.isSentinelUnit = isSentinelUnit;
