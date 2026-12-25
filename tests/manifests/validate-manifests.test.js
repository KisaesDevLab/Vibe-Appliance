// tests/manifests/validate-manifests.test.js
//
// Guards console/manifests/*.json against the constraints that actually
// bite at runtime. console/manifest.schema.json documents the contract
// but nothing enforced it — no runtime validation, no CI step — so it
// had drifted (vibe-shield's emergencyNote was 260 chars against a
// declared maxLength of 200, and nobody noticed).
//
// Deliberately dependency-free rather than pulling ajv into the console
// image: this is a repo-side test, and the console runtime intentionally
// ships only express + dockerode + better-sqlite3. The checks below are
// the subset whose violation causes a real failure — a full JSON Schema
// implementation would be more faithful but no more useful here.
//
// Run: npm --prefix console test   (or: node --test tests/manifests/)

'use strict';

const test   = require('node:test');
const assert = require('node:assert');
const fs     = require('node:fs');
const path   = require('node:path');

const MANIFESTS_DIR = path.join(__dirname, '..', '..', 'console', 'manifests');
const SCHEMA_PATH   = path.join(__dirname, '..', '..', 'console', 'manifest.schema.json');

const schema = JSON.parse(fs.readFileSync(SCHEMA_PATH, 'utf8'));

// App manifests only — `_`-prefixed files are special registries
// (_appliance.json) that loadManifests() deliberately skips.
const files = fs.readdirSync(MANIFESTS_DIR)
  .filter((f) => f.endsWith('.json') && !f.startsWith('_'))
  .sort();

const manifests = files.map((f) => ({
  file: f,
  data: JSON.parse(fs.readFileSync(path.join(MANIFESTS_DIR, f), 'utf8')),
}));

// Which orchestrator installs a unit. Absent means the appliance, which is
// what every manifest written before the field existed means.
const runtimeOf = (m) => m.runtime || 'appliance';
const applianceManifests = () => manifests.filter(({ data }) => runtimeOf(data) === 'appliance');

test('database roles: appUser differs from user, no role is shared, and the template carries its URL', () => {
  const TMPL = path.join(__dirname, '..', '..', 'env-templates', 'per-app');
  const seen = new Map();
  for (const { file, data } of applianceManifests()) {
    const db = data.database;
    if (!db) continue;
    for (const role of [db.user, db.appUser].filter(Boolean)) {
      assert.ok(!seen.has(role), `${file}: database role "${role}" is already used by ${seen.get(role)}`);
      seen.set(role, file);
    }
    if (db.appUser) {
      const tmpl = fs.readFileSync(path.join(TMPL, `${data.slug}.env.tmpl`), 'utf8');
      assert.match(tmpl, /^APP_DATABASE_URL=@APP_DATABASE_URL@$/m, `${file}: appUser needs APP_DATABASE_URL in its env template`);
    }
  }
});

test('there is at least one app manifest to check', () => {
  assert.ok(manifests.length > 0, 'no manifests found in ' + MANIFESTS_DIR);
});

test('every manifest carries the fields enable-app.sh pre-flight requires', () => {
  // Mirrors the `required` list in lib/enable-app.sh::_preflight_enable.
  // A manifest missing any of these fails at Enable time, after the UI
  // has already told the operator the app is installable.
  const required = ['schemaVersion', 'slug', 'displayName', 'description',
                    'image', 'subdomain', 'ports', 'routing', 'env', 'health'];
  // Only for units this appliance installs. A Sentinel module has no
  // subdomain (Falco and CrowdSec have no web surface), may ship no image at
  // all, and routes through its own ingress — lib/enable-app.sh refuses it
  // outright rather than pre-flighting it, so this list does not apply.
  for (const { file, data } of applianceManifests()) {
    for (const key of required) {
      assert.ok(key in data, `${file}: missing required field "${key}"`);
    }
  }
});

test('filename matches slug, and slug matches the console SLUG_RE', () => {
  // console/server.js gatekeeps every enable/disable/update route with
  // this pattern, and lib/enable-app.sh resolves the manifest, overlay
  // and env template by filename — a mismatch means the app is visible
  // but not togglable.
  const SLUG_RE = /^[a-z][a-z0-9-]+$/;
  for (const { file, data } of manifests) {
    assert.match(data.slug, SLUG_RE, `${file}: slug "${data.slug}" fails SLUG_RE`);
    assert.strictEqual(data.slug, file.replace(/\.json$/, ''),
      `${file}: slug "${data.slug}" does not match its filename`);
  }
});

test('every appliance manifest has a matching compose overlay and env template', () => {
  // A foreign-runtime unit has neither: its compose and env live in its own
  // installer's checkout, not in this repo. Requiring them here would force
  // empty placeholder files whose only purpose was to satisfy a test.
  const root = path.join(__dirname, '..', '..');
  for (const { file, data } of applianceManifests()) {
    const overlay = path.join(root, 'apps', `${data.slug}.yml`);
    const tmpl    = path.join(root, 'env-templates', 'per-app', `${data.slug}.env.tmpl`);
    assert.ok(fs.existsSync(overlay), `${file}: missing overlay ${overlay}`);
    assert.ok(fs.existsSync(tmpl),    `${file}: missing env template ${tmpl}`);
  }
});

test('declared maxLength constraints are respected', () => {
  // The constraint that had already drifted. Walks the schema for
  // string fields carrying maxLength and checks the manifests against
  // them, so this stays correct as the schema evolves.
  const limits = collectMaxLengths(schema);
  for (const { file, data } of manifests) {
    for (const [pathExpr, max] of limits) {
      for (const { value, at } of resolve(data, pathExpr)) {
        if (typeof value !== 'string') continue;
        assert.ok(value.length <= max,
          `${file}: ${at} is ${value.length} chars, exceeds maxLength ${max}`);
      }
    }
  }
});

test('emergencyPorts are integers in 5171-5198 and globally unique', () => {
  // lib/render-haproxy.sh refuses out-of-range ports and skips duplicate
  // declarations with only a stderr warning, so a collision silently
  // costs one app its emergency frontend.
  const seen = new Map();
  for (const { file, data } of manifests) {
    const ports = [];
    if (data.emergencyPort !== undefined) ports.push(data.emergencyPort);
    for (const sd of data.subdomains || []) {
      if (sd && sd.emergencyPort !== undefined) ports.push(sd.emergencyPort);
    }
    for (const p of ports) {
      assert.ok(Number.isInteger(p), `${file}: emergencyPort ${p} is not an integer`);
      assert.ok(p >= 5171 && p <= 5198, `${file}: emergencyPort ${p} outside 5171-5198`);
      // A top-level port duplicated by its own primary subdomains[]
      // entry is the documented mirroring pattern, not a collision.
      const owner = seen.get(p);
      if (owner && owner !== data.slug) {
        assert.fail(`emergencyPort ${p} claimed by both ${owner} and ${data.slug}`);
      }
      seen.set(p, data.slug);
    }
  }
});

test('every published emergencyPort is also published by docker-compose.yml', () => {
  // render-haproxy.sh will happily emit a frontend for a port compose
  // does not publish; the LAN then gets connection-refused with no
  // indication why. docker-compose.yml's own comment asks for these to
  // be kept in sync — this asserts it.
  const compose = fs.readFileSync(
    path.join(__dirname, '..', '..', 'docker-compose.yml'), 'utf8');
  const block = compose.split(/^  emergency-proxy:\s*$/m)[1] || '';
  const stop  = block.search(/^  [a-zA-Z0-9_.-]+:\s*$/m);
  const ports = new Set(
    [...(stop >= 0 ? block.slice(0, stop) : block)
      .matchAll(/^\s*-\s*"(?:\d{1,3}(?:\.\d{1,3}){3}:)?(\d+):\d+"/gm)]
      .map((m) => Number(m[1])));

  for (const { file, data } of manifests) {
    const declared = [];
    if (data.emergencyPort !== undefined) declared.push(data.emergencyPort);
    for (const sd of data.subdomains || []) {
      if (sd && sd.emergencyPort !== undefined) declared.push(sd.emergencyPort);
    }
    for (const p of declared) {
      assert.ok(ports.has(p),
        `${file}: emergencyPort ${p} is not published by docker-compose.yml's emergency-proxy service`);
    }
  }
});

test('public subdomains are unique and do not collide with infra hosts', () => {
  // Load-bearing since DOMAIN_ROUTING_MODE=subdomain-per-app landed: in
  // that mode each app is served at the root of its own
  // <subdomain>.<domain>, so two apps sharing a subdomain would emit two
  // Caddy site blocks fighting for one hostname, and cloudflared would
  // provision conflicting CNAMEs. In single-host mode the same names are
  // still used for subdomains[] extras. Also guards the reserved names
  // the appliance renders itself.
  const RESERVED = new Set(['backup', 'portainer', 'cockpit', 'www']);
  const owner = new Map();
  const claim = (name, slug, what) => {
    assert.ok(name, `${slug}: ${what} subdomain is empty`);
    assert.match(name, /^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$/,
      `${slug}: ${what} subdomain "${name}" is not a valid DNS label`);
    assert.ok(!RESERVED.has(name),
      `${slug}: ${what} subdomain "${name}" collides with a reserved infra hostname`);
    const prev = owner.get(name);
    assert.ok(!prev || prev === slug,
      `subdomain "${name}" claimed by both ${prev} and ${slug}`);
    owner.set(name, slug);
  };

  for (const { file, data } of manifests) {
    // A unit with no web surface at all declares no subdomain - Falco and
    // CrowdSec are agents, not sites. Only the appliance's own apps are
    // required to have one; every name that IS declared is still checked for
    // collisions across BOTH runtimes, because they share one firm domain and
    // two installers provisioning the same hostname is the real hazard.
    if (data.subdomain === undefined && runtimeOf(data) !== 'appliance') continue;
    assert.ok(data.subdomain, `${file}: an appliance app must declare a subdomain`);
    // The no-Caddy-surface shape (userFacing:false AND no subdomains[])
    // never has its primary subdomain rendered by ANY renderer —
    // lib/render-caddyfile.sh::_no_caddy_surface — so the name cannot
    // collide with anything this appliance serves. vibe-backup declares
    // "backup" for STANDALONE deployments while the appliance's own
    // backup.<domain> belongs to Duplicati; both are true at once
    // precisely because the appliance never emits a vhost for the app.
    // The exemption is conditioned on the exact same shape the renderer
    // gates on: give the app a subdomains[] entry or drop
    // userFacing:false, and this check fires again.
    const noCaddySurface = data.userFacing === false && !(data.subdomains || []).length;
    if (!noCaddySurface) claim(data.subdomain, data.slug, 'primary');
    for (const sd of data.subdomains || []) {
      if (sd && sd.name) claim(sd.name, data.slug, 'subdomains[]');
    }
  }
});

test('redis.db indexes are 0-15 and not shared between apps', () => {
  // Two apps on the same logical Redis DB share a keyspace; collisions
  // surface as bizarre cross-app cache behaviour rather than an error.
  const seen = new Map();
  for (const { file, data } of manifests) {
    const db = (data.redis || {}).db;
    if (db === undefined) continue;
    assert.ok(Number.isInteger(db) && db >= 0 && db <= 15,
      `${file}: redis.db ${db} outside 0-15`);
    assert.ok(!seen.has(db),
      `${file}: redis.db ${db} already used by ${seen.get(db)}`);
    seen.set(db, data.slug);
  }
});

test('routing upstreams are <service>:<port> and resolvable to services', () => {
  // lib/enable-app.sh::_app_services derives the compose service list by
  // regex over these; anything that does not match yields an empty list
  // and the enable dies with "could not derive service names".
  const UPSTREAM_RE = /^[a-z0-9.-]+:\d+$/;
  for (const { file, data } of applianceManifests()) {
    const routing = data.routing || {};
    assert.ok(routing.default_upstream, `${file}: routing.default_upstream is required`);
    assert.match(routing.default_upstream, UPSTREAM_RE,
      `${file}: default_upstream "${routing.default_upstream}" is not <service>:<port>`);
    for (const m of routing.matchers || []) {
      assert.ok(m.name, `${file}: a routing matcher has no name`);
      assert.ok(m.path, `${file}: matcher "${m.name}" has no path`);
      assert.match(m.upstream, UPSTREAM_RE,
        `${file}: matcher "${m.name}" upstream "${m.upstream}" is not <service>:<port>`);
    }
  }
});

test('a rootServedOnly app declares a subdomain and an emergency port', () => {
  // rootServedOnly means "no path mount anywhere" (its bundle asks for
  // assets at the host root). That leaves exactly two ways to reach it:
  // a per-app hostname in domain mode, and the emergency port everywhere
  // else. A manifest missing either one describes an app the operator
  // simply cannot open in one of the appliance's modes.
  //
  // The one exception is an app that declares routing.clientIpHeader: it
  // must have NO emergency port (next test), so it is domain-mode only.
  for (const { file, data } of applianceManifests()) {
    if (data.rootServedOnly !== true) continue;
    assert.ok(data.subdomain, `${file}: rootServedOnly needs a subdomain to be served at`);
    if ((data.routing || {}).clientIpHeader) continue;
    const ports = [data.emergencyPort, ...(data.subdomains || []).map((s) => s && s.emergencyPort)];
    assert.ok(ports.some(Number.isInteger),
      `${file}: rootServedOnly with no emergencyPort is unreachable in LAN/Tailscale mode`);
  }
});

test('an app that trusts routing.clientIpHeader declares no emergency port', () => {
  // Caddy sets that header itself on the app's vhost; HAProxy's emergency
  // frontend proxies straight to the app and would pass a client's own value
  // through, letting it dodge the app's per-address sign-in limits
  // (vibe-files-portal: CF-Connecting-IP).
  for (const { file, data } of applianceManifests()) {
    if (!(data.routing || {}).clientIpHeader) continue;
    const ports = [data.emergencyPort, ...(data.subdomains || []).map((s) => s && s.emergencyPort)];
    assert.ok(!ports.some(Number.isInteger),
      `${file}: routing.clientIpHeader with an emergencyPort lets a LAN client forge ${data.routing.clientIpHeader}`);
  }
});

test('emergencyPort is mirrored at the top level when subdomains[] declares one', () => {
  // console/server.js::appEmergencyPort and lib/render-haproxy.sh agree on
  // the fallback order, but the top-level field is what every consumer
  // reads first and what the docs quote. vibe-connect established the
  // mirroring pattern; a manifest that declares its port ONLY under
  // subdomains[] silently reported no emergency URL from the API.
  for (const { file, data } of manifests) {
    const subPorts = (data.subdomains || [])
      .filter((s) => s && s.name === data.subdomain && Number.isInteger(s.emergencyPort))
      .map((s) => s.emergencyPort);
    if (!subPorts.length) continue;
    assert.strictEqual(data.emergencyPort, subPorts[0],
      `${file}: primary subdomain declares emergencyPort ${subPorts[0]} but the top-level field is ${data.emergencyPort}`);
  }
});

test('health_extra entries are well-formed and name a service the overlay declares', () => {
  // lib/enable-app.sh and doctor.sh both probe these; a typo'd container
  // name would fail the enable of an otherwise healthy app.
  const root = path.join(__dirname, '..', '..');
  const UPSTREAM_RE = /^[a-z0-9.-]+:\d+$/;
  for (const { file, data } of manifests) {
    const extras = data.health_extra;
    if (extras === undefined) continue;
    assert.ok(Array.isArray(extras) && extras.length > 0,
      `${file}: health_extra must be a non-empty array`);
    const overlay = fs.readFileSync(path.join(root, 'apps', `${data.slug}.yml`), 'utf8');
    for (const e of extras) {
      assert.ok(e && e.name, `${file}: a health_extra entry has no name`);
      assert.match(e.upstream || '', UPSTREAM_RE,
        `${file}: health_extra "${e.name}" upstream "${e.upstream}" is not <service>:<port>`);
      assert.match(e.path || '', /^\//,
        `${file}: health_extra "${e.name}" path must start with /`);
      const service = e.upstream.split(':')[0];
      assert.match(overlay, new RegExp(`^\\s{2}${service}:\\s*$`, 'm'),
        `${file}: health_extra "${e.name}" targets ${service}, which apps/${data.slug}.yml does not declare`);
    }
  }
});

// Seconds in a compose duration ("30s", "2m", "500ms"); NaN when unparsable.
function composeSeconds(v) {
  const m = /^(\d+)(ms|s|m|h)?$/.exec(String(v).trim());
  if (!m) return NaN;
  return Number(m[1]) * { ms: 0.001, s: 1, m: 60, h: 3600 }[m[2] || 's'];
}

// The text of one service block in an overlay (2-space-indented key), or null.
function overlayService(overlay, name) {
  const m = new RegExp(`^  ${name.replace(/\./g, '\\.')}:\\s*$`, 'm').exec(overlay);
  if (!m) return null;
  const rest = overlay.slice(m.index + m[0].length);
  const end = rest.search(/^ {0,2}[a-z0-9][a-z0-9_.-]*:\s*$/m);
  return end < 0 ? rest : rest.slice(0, end);
}

test('a health upstream another service waits on stays "starting" for the whole manifest wait', () => {
  // `compose up -d` blocks on depends_on: service_healthy and FAILS once
  // docker marks the dependency unhealthy (start_period + retries x
  // interval). When that is shorter than health_timeout_s, the enable dies
  // in compose before the manifest wait has had its time: Vibe MyBooks's
  // api, migrating on a loaded box, was marked unhealthy at 150 s and the
  // enable failed although /health answered shortly after.
  const root = path.join(__dirname, '..', '..');
  for (const { file, data } of applianceManifests()) {
    const r = data.routing || {};
    const up = ((r.matchers && r.matchers[0]) ? r.matchers[0].upstream : r.default_upstream || '').split(':')[0];
    const overlayPath = path.join(root, 'apps', `${data.slug}.yml`);
    if (!up || !fs.existsSync(overlayPath)) continue;
    const overlay = fs.readFileSync(overlayPath, 'utf8');
    if (!new RegExp(`^\\s+${up.replace(/\./g, '\\.')}:\\s*\\n\\s+condition:\\s*service_healthy`, 'm').test(overlay)) continue;
    const body = overlayService(overlay, up);
    assert.ok(body, `${file}: health upstream ${up} is not a service of apps/${data.slug}.yml`);
    const hc = /^ {4}healthcheck:\s*\n((?: {6,}.*\n?)+)/m.exec(body);
    if (!hc) continue; // no healthcheck: healthy as soon as it runs
    const get = (k, def) => { const m = new RegExp(`^\\s+${k}:\\s*(\\S+)`, 'm').exec(hc[1]); return m ? m[1] : def; };
    const windowS = composeSeconds(get('start_period', '0s')) + composeSeconds(get('interval', '30s')) * Number(get('retries', '3'));
    const waitS = data.health_timeout_s || 120;
    assert.ok(windowS >= waitS,
      `${file}: ${up}'s healthcheck gives up after ${windowS}s (start_period + retries x interval) but the manifest waits ${waitS}s; raise start_period/retries in apps/${data.slug}.yml`);
  }
});

test('Vibe MyBooks waits long enough for a first boot that runs its migrations', () => {
  const m = manifests.find((x) => x.data.slug === 'vibe-mybooks');
  assert.ok(m, 'vibe-mybooks manifest present');
  assert.ok(m.data.health_timeout_s >= 300, 'health_timeout_s >= 300');
});

test('the identity recreate waits with the manifest health_timeout_s, like enable', () => {
  // `vibe identity register|mode|rotate|disable` recreate the product and
  // then wait for /health; a shorter wait than enable's died on a product
  // still migrating and skipped the break-glass step after it.
  const src = fs.readFileSync(path.join(__dirname, '..', '..', 'lib', 'identity.sh'), 'utf8');
  const body = src.slice(src.indexOf('_id_recreate() {'), src.indexOf('\n}\n', src.indexOf('_id_recreate() {')));
  assert.match(body, /m="\$\(_id_manifest "\$slug"\)"/);
  assert.match(body, /_wait_for_app_health "\$slug" "\$m"/);
  const en = fs.readFileSync(path.join(__dirname, '..', '..', 'lib', 'enable-app.sh'), 'utf8');
  assert.match(en, /timeout_s="\$\(_manifest_field "\$manifest" 'data\.get\("health_timeout_s", 120\)'\)"/);
});

// Does a routing matcher path (Caddy syntax, as the renderers read it: an
// exact path, or a `/prefix/*` wildcard) route request path `p`?
function matcherCovers(matcherPath, p) {
  if (matcherPath === p) return true;
  return matcherPath.endsWith('/*') && p.startsWith(matcherPath.slice(0, -1));
}

test('an sso-capable manifest carries everything lib/identity.sh needs', () => {
  // lib/identity.sh registers the product from this block: for a product whose
  // SPA is a separate container, the auth matchers are what let the broker's
  // back-channel logout and the browser's OIDC callback reach the API tier
  // (render-caddyfile.sh builds routes ONLY from routing.matchers — nothing is
  // derived from sso.redirectPaths).
  //
  // Most such products route `/auth/*` wholesale. That is not required, and one
  // product cannot: vibe-payroll's SPA owns /auth/magic and /auth/reset
  // (emailed login-link and password-reset landing pages), so it routes the
  // engine's paths one by one. What IS required is asserted below — every
  // path the broker registers is routed, all to ONE tier, and that tier is
  // the one lib/identity.sh will pick (its first matcher under /auth).
  //
  // breakglassCommand is docker-exec'd in breakglassService with the image's
  // own WORKDIR and no shell, so it must be an argv array whose "ensure"
  // element identity.sh can swap for "rotate". A product that declares
  // sso.capable without these registers "successfully" and then cannot
  // complete a login or provision its break-glass admin.
  const root = path.join(__dirname, '..', '..');
  for (const { file, data } of applianceManifests()) {
    const sso = data.sso;
    if (!sso || sso.capable !== true) continue;
    assert.ok(Array.isArray(data.requires) && data.requires.includes('identity'),
      `${file}: sso.capable requires "identity" in requires[]`);
    const routing = data.routing || {};
    const matchers = routing.matchers || [];
    // The matchers under /auth (the path itself or a sub-path — /authors/*
    // is not one). lib/identity.sh resolves the auth tier from
    // sso.internalUrl first and only then from the first of these, so
    // matcher ORDER is not load-bearing; what is asserted below is that
    // every /auth matcher names ONE tier and it is the internalUrl tier.
    const underAuth = (p) => p === '/auth' || p.startsWith('/auth/');
    const authMatchers = matchers.filter((m) => underAuth(String(m.path || '')));
    const auth = authMatchers[0];
    for (const m of authMatchers) {
      assert.strictEqual(m.upstream, auth.upstream,
        `${file}: /auth matcher "${m.path}" routes to ${m.upstream} but "${auth.path}" routes to ${auth.upstream}; every engine route must reach the same tier`);
    }
    if (sso.internalUrl !== undefined) {
      assert.match(sso.internalUrl, /^https?:\/\/[a-z0-9.-]+:\d+$/,
        `${file}: sso.internalUrl "${sso.internalUrl}" is not http://<service>:<port>`);
    }
    // The matchers only matter when /auth/* would otherwise land somewhere else:
    // a product with a separate SPA container (vibe-1099, vibe-tb, vibe-payroll)
    // routes by default to the web tier, so the engine's paths need their own
    // route to the API tier. A single-service product (vibe-1040) already has
    // the default route pointing at the tier that serves /auth/*, and needs no
    // matcher. Nor does a product whose own web tier proxies the engine routes
    // to its api in the image (vibe-time-billing): it declares
    // sso.authViaDefaultUpstream, and a blanket /auth/* matcher would in fact
    // break the SPA pages it serves at /auth/login and /auth/verify.
    const apiTier = sso.internalUrl ? sso.internalUrl.replace(/^https?:\/\//, '') : null;
    const needsMatcher = !!apiTier && apiTier !== routing.default_upstream && sso.authViaDefaultUpstream !== true;
    if (sso.authViaDefaultUpstream === true) {
      assert.ok(apiTier && apiTier !== routing.default_upstream,
        `${file}: sso.authViaDefaultUpstream only means something when the api tier differs from routing.default_upstream`);
      assert.ok(!auth, `${file}: sso.authViaDefaultUpstream says the web tier proxies /auth/*, so drop the /auth matchers`);
    }
    if (needsMatcher) {
      assert.ok(auth, `${file}: sso.capable with an API tier (${apiTier}) behind a different default upstream (${routing.default_upstream}) needs routing matchers under /auth`);
      const registered = [...(sso.redirectPaths || []), ...(sso.logoutPaths || [])];
      assert.ok(registered.length > 0, `${file}: sso.capable needs redirectPaths / logoutPaths`);
      // The engine's FIXED routes (docs/MANIFEST_SCHEMA.md, sso section)
      // must reach the API tier too: lib/identity.sh probes /auth/status
      // to detect SSO support, and the SPA's SSO button reads it. A
      // product that routes /auth one path at a time can drop one of
      // these and still pass every other assertion here.
      const engineRoutes = ['/auth/status', '/auth/me', '/auth/settings', '/auth/settings/test'];
      for (const p of [...registered, ...engineRoutes]) {
        const hit = matchers.find((m) => matcherCovers(String(m.path || ''), p));
        assert.ok(hit, `${file}: sso path "${p}" is not routed by any routing matcher — it would land on the default upstream (the SPA)`);
        assert.strictEqual(hit.upstream, auth.upstream,
          `${file}: sso path "${p}" routes to ${hit.upstream}, but lib/identity.sh resolves the auth tier as ${auth.upstream}`);
      }
    }
    if (auth && apiTier) {
      assert.strictEqual(apiTier, auth.upstream,
        `${file}: sso.internalUrl must name the same upstream as the auth matcher`);
    }
    const overlay = fs.readFileSync(path.join(root, 'apps', `${data.slug}.yml`), 'utf8');
    const service = sso.breakglassService || `${data.slug}-server`;
    assert.match(overlay, new RegExp(`^\\s{2}${service}:\\s*$`, 'm'),
      `${file}: sso.breakglassService "${service}" is not a service in apps/${data.slug}.yml`);
    const cmd = sso.breakglassCommand;
    if (cmd !== undefined) {
      assert.ok(Array.isArray(cmd) && cmd.length >= 3 && cmd.every((c) => typeof c === 'string'),
        `${file}: sso.breakglassCommand must be an argv array`);
      assert.ok(cmd.includes('ensure'),
        `${file}: sso.breakglassCommand needs a literal "ensure" element (identity.sh rewrites it to "rotate")`);
      assert.ok(cmd.includes('--json'), `${file}: sso.breakglassCommand must produce JSON (--json)`);
      assert.notStrictEqual(cmd[0], 'sh', `${file}: sso.breakglassCommand must not go through a shell (argv substitution)`);
    }
    // What identity.sh recreates on register/rotate/mode: real services of
    // the overlay, and never a one-shot.
    if (sso.recreate !== undefined) {
      assert.ok(Array.isArray(sso.recreate) && sso.recreate.length > 0, `${file}: sso.recreate must be a non-empty array`);
      for (const svc of sso.recreate) {
        assert.match(overlay, new RegExp(`^\\s{2}${svc}:\\s*$`, 'm'),
          `${file}: sso.recreate names "${svc}", which is not a service in apps/${data.slug}.yml`);
      }
      assert.ok(sso.recreate.includes(service),
        `${file}: sso.recreate must include the break-glass service "${service}" (it reads VIBE_AUTH_MODE)`);
    }
    if (sso.breakglassStatusCommand !== undefined) {
      const sc = sso.breakglassStatusCommand;
      assert.ok(Array.isArray(sc) && sc.length >= 1 && sc.every((c) => typeof c === 'string'),
        `${file}: sso.breakglassStatusCommand must be an argv array`);
      assert.notStrictEqual(sc[0], 'sh', `${file}: sso.breakglassStatusCommand must not go through a shell`);
    }
    // The old recipe said vibe-breakglass@localhost; most login validators reject it.
    if (sso.breakglassIdentifier !== undefined && sso.breakglassIdentifier.includes('@')) {
      assert.match(sso.breakglassIdentifier, /^[^@\s]+@[^@\s]+\.[^@\s]+$/,
        `${file}: sso.breakglassIdentifier "${sso.breakglassIdentifier}" needs a dotted domain (not @localhost)`);
    }
    if (sso.minBroker !== undefined) {
      assert.match(sso.minBroker, /^\d+\.\d+\.\d+$/, `${file}: sso.minBroker must be x.y.z`);
    }
    // identity.sh derives the registered base URL from ALLOWED_ORIGIN in the
    // product's env file and dies without it.
    const tmpl = path.join(root, 'env-templates', 'per-app', `${data.slug}.env.tmpl`);
    if (fs.existsSync(tmpl)) {
      assert.match(fs.readFileSync(tmpl, 'utf8'), /^ALLOWED_ORIGIN=/m,
        `${file}: sso.capable needs ALLOWED_ORIGIN= in env-templates/per-app/${data.slug}.env.tmpl (identity.sh registers from it)`);
    }
  }
});

test('every sso-capable app renders ALLOWED_ORIGIN into its env file', () => {
  // lib/identity.sh (_id_product_base_url) reads ALLOWED_ORIGIN from
  // /opt/vibe/env/<slug>.env to build the base URL it registers with the broker.
  // Products whose template carried only APP_BASE_URL=@ALLOWED_ORIGIN@ — or no
  // origin key at all — failed registration on the LAN box with "ALLOWED_ORIGIN
  // missing" (vibe-1099, then vibe-1040). The bare key is what the script reads,
  // so it belongs in the template AND in the manifest's env contract.
  const root = path.join(__dirname, '..', '..');
  for (const { file, data } of applianceManifests()) {
    if (!(data.sso && data.sso.capable === true)) continue;
    const tmpl = path.join(root, 'env-templates', 'per-app', `${data.slug}.env.tmpl`);
    assert.ok(fs.existsSync(tmpl), `${file}: sso.capable but no env template at env-templates/per-app/${data.slug}.env.tmpl`);
    assert.match(fs.readFileSync(tmpl, 'utf8'), /^ALLOWED_ORIGIN=@ALLOWED_ORIGIN@$/m,
      `${file}: ${data.slug}.env.tmpl must set ALLOWED_ORIGIN=@ALLOWED_ORIGIN@ (the bare key identity.sh reads), not only APP_BASE_URL`);
    const env = data.env || {};
    const declared = [...(env.required || []), ...(env.optional || [])].some((e) => e.name === 'ALLOWED_ORIGIN');
    assert.ok(declared, `${file}: declare ALLOWED_ORIGIN in env.required (from: "subdomain-url") so it is part of the app's contract`);
  }
});

test('routing.deny_paths entries are absolute paths', () => {
  for (const { file, data } of manifests) {
    const denied = (data.routing || {}).deny_paths;
    if (denied === undefined) continue;
    assert.ok(Array.isArray(denied) && denied.length > 0,
      `${file}: routing.deny_paths must be a non-empty array`);
    for (const p of denied) {
      assert.strictEqual(typeof p, 'string', `${file}: deny_paths entries must be strings`);
      assert.match(p, /^\//, `${file}: deny_paths entry "${p}" must start with /`);
    }
  }
});

test('a manifest declaring a seed block declares a runnable command array', () => {
  // lib/enable-app.sh::_run_app_seed_if_needed json.dumps()es this and
  // mapfiles it into a bash array. A non-array (or empty) value means
  // the seed is skipped and the app's default admin user is never
  // created — the failure that made vibe-tb's documented first login
  // return "invalid credentials".
  for (const { file, data } of manifests) {
    if (!data.seed) continue;
    assert.ok(Array.isArray(data.seed.command),
      `${file}: seed.command must be an array`);
    assert.ok(data.seed.command.length > 0,
      `${file}: seed.command is empty`);
    for (const arg of data.seed.command) {
      assert.strictEqual(typeof arg, 'string',
        `${file}: seed.command entries must all be strings`);
    }
  }
});

test('requiredApps name manifests that exist and are not self-referential', () => {
  // lib/enable-app.sh's pre-flight resolves each entry to
  // console/manifests/<slug>.json and refuses the enable if it is absent.
  // A typo here would block the app from ever being enabled, with an
  // error message that reads like a packaging bug because it is one.
  const slugs = new Set(manifests.map((m) => m.data.slug));
  for (const { file, data } of manifests) {
    const req = data.requiredApps;
    if (req === undefined) continue;
    assert.ok(Array.isArray(req) && req.length > 0,
      `${file}: requiredApps must be a non-empty array`);
    for (const dep of req) {
      assert.notStrictEqual(dep, data.slug, `${file}: requiredApps lists itself`);
      assert.ok(slugs.has(dep),
        `${file}: requiredApps names "${dep}", which has no manifest`);
    }
  }
});

test('requiredApps has no cycles', () => {
  // Two apps each requiring the other can never both be enabled: whichever
  // you try first fails pre-flight on the other being disabled.
  const graph = new Map(manifests.map((m) => [m.data.slug, m.data.requiredApps || []]));
  const state = new Map();
  const walk = (slug, trail) => {
    if (state.get(slug) === 'done') return;
    assert.ok(state.get(slug) !== 'open',
      `requiredApps cycle: ${[...trail, slug].join(' -> ')}`);
    state.set(slug, 'open');
    for (const dep of graph.get(slug) || []) walk(dep, [...trail, slug]);
    state.set(slug, 'done');
  };
  for (const slug of graph.keys()) walk(slug, []);
});

test('dataOwner is uid:gid and every overlay service pins the same user', () => {
  // dataOwner and the overlay's `user:` keys are two halves of one
  // decision — enable-app chowns the host directory to dataOwner, and the
  // containers have to run as that same pair or they hit EACCES on first
  // write. Nothing else keeps them in step, so this does.
  const root = path.join(__dirname, '..', '..');
  for (const { file, data } of manifests) {
    const owner = data.dataOwner;
    if (owner === undefined) continue;
    assert.match(owner, /^\d+:\d+$/, `${file}: dataOwner "${owner}" is not <uid>:<gid>`);
    const overlay = fs.readFileSync(path.join(root, 'apps', `${data.slug}.yml`), 'utf8');
    const services = [...overlay.matchAll(/^ {2}([a-z0-9][a-z0-9_.-]*):\s*$/gm)].map((m) => m[1]);
    assert.ok(services.length > 0, `${file}: could not read services from the overlay`);
    const pinned = [...overlay.matchAll(/^ {4}user:\s*"?([0-9]+:[0-9]+)"?\s*$/gm)].map((m) => m[1]);
    assert.strictEqual(pinned.length, services.length,
      `${file}: declares dataOwner but only ${pinned.length} of ${services.length} overlay services pin a user`);
    for (const u of pinned) {
      assert.strictEqual(u, owner,
        `${file}: overlay pins user ${u} but dataOwner is ${owner}`);
    }
  }
});

test('root_redirect is an absolute path and only on a root-served app', () => {
  // The renderers emit it on the per-app vhost and the emergency frontend
  // only. Declaring it on a path-mounted app would silently do nothing,
  // which is worse than being told.
  for (const { file, data } of manifests) {
    const redirect = (data.routing || {}).root_redirect;
    if (redirect === undefined) continue;
    assert.match(redirect, /^\/.+$/,
      `${file}: root_redirect "${redirect}" must be an absolute path with a target`);
    assert.strictEqual(data.rootServedOnly, true,
      `${file}: root_redirect only takes effect on a rootServedOnly app`);
  }
});

test('generated: env entries name a shape the renderer can produce', () => {
  // _render_app_env fills @NAME@ for these; an unknown shape leaves the
  // marker unfilled, which pre-flight then reports as an unsubstituted
  // marker. Catching it here names the manifest instead.
  const SHAPES = new Set(['hex32', 'hex16', 'base64-32bytes']);
  const renderer = fs.readFileSync(
    path.join(__dirname, '..', '..', 'lib', 'enable-app.sh'), 'utf8');
  for (const { file, data } of manifests) {
    const env = data.env || {};
    for (const section of ['required', 'optional']) {
      for (const e of env[section] || []) {
        if (typeof e.from !== 'string' || !e.from.startsWith('generated:')) continue;
        const shape = e.from.slice('generated:'.length);
        assert.ok(SHAPES.has(shape),
          `${file}: ${e.name} declares generated:${shape}, which the renderer cannot produce`);
        // And the shape has to still be in the renderer's case statement.
        assert.ok(renderer.includes(`${shape})`),
          `lib/enable-app.sh no longer handles generated:${shape} (used by ${file})`);
      }
    }
  }
});

test('a generated: secret is referenced by its env template as @NAME@', () => {
  // The manifest entry is what makes the renderer generate the value; the
  // template marker is what puts it in the file. Declaring one without the
  // other produces a silently missing secret rather than an error.
  const root = path.join(__dirname, '..', '..');
  for (const { file, data } of manifests) {
    const tmplPath = path.join(root, 'env-templates', 'per-app', `${data.slug}.env.tmpl`);
    if (!fs.existsSync(tmplPath)) continue;
    const tmpl = fs.readFileSync(tmplPath, 'utf8');
    const env = data.env || {};
    for (const section of ['required', 'optional']) {
      for (const e of env[section] || []) {
        if (typeof e.from !== 'string' || !e.from.startsWith('generated:')) continue;
        assert.ok(tmpl.includes(`@${e.name}@`),
          `${file}: ${e.name} is generated but env-templates/per-app/${data.slug}.env.tmpl never references @${e.name}@`);
      }
    }
  }
});

test('hostPorts are well-formed and globally unique across every manifest', () => {
  // This is the cross-appliance conflict check, and the reason the field is
  // declared at all. Two units claiming one host port produce a container
  // that will not bind \u2014 which is how the appliance's Caddy on 0.0.0.0:443
  // and Vaultwarden's mesh :443 currently collide with nothing to catch it.
  // `any` binds every interface, so it conflicts with a specific-IP bind on
  // the same port; two different specific binds do not.
  const claims = [];
  for (const { file, data } of manifests) {
    const ports = data.hostPorts;
    if (ports === undefined) continue;
    for (const p of ports) {
      const end = p.portEnd === undefined ? p.port : p.portEnd;
      assert.ok(end >= p.port,
        `${file}: hostPorts range ${p.port}-${p.portEnd} ends before it starts`);
      claims.push({ file, slug: data.slug, proto: p.proto || 'tcp', bind: p.bind,
                    lo: p.port, hi: end, label: p.label || '' });
    }
  }
  for (let i = 0; i < claims.length; i++) {
    for (let j = i + 1; j < claims.length; j++) {
      const a = claims[i], b = claims[j];
      if (a.slug === b.slug) continue;
      if (a.proto !== b.proto) continue;
      if (a.hi < b.lo || b.hi < a.lo) continue;          // ranges do not touch
      if (a.bind !== b.bind && a.bind !== 'any' && b.bind !== 'any') continue;
      assert.fail(`host port overlap on ${a.proto} ${a.lo}-${a.hi} (${a.bind}) ` +
                  `between ${a.slug} and ${b.slug}`);
    }
  }
});

test('a hostPort `when` names a config path and a plain value', () => {
  // `when` makes a publish conditional on the owning installer's config
  // (vibe-sentinel-installer reads it against /etc/vibe-sentinel/config.json;
  // a missing value means "not published"). A malformed one would make that
  // check silently treat the port as never published.
  const PATH_RE = /^(\.[A-Za-z_][A-Za-z0-9_]*)+$/;
  for (const { file, data } of manifests) {
    for (const p of data.hostPorts || []) {
      if (p.when === undefined) continue;
      assert.deepStrictEqual(Object.keys(p.when).sort(), ['config', 'equals'],
        `${file}: hostPorts ${p.port} when must have exactly config and equals`);
      assert.match(p.when.config, PATH_RE,
        `${file}: hostPorts ${p.port} when.config is not a dot path`);
      assert.ok(['string', 'boolean', 'number'].includes(typeof p.when.equals),
        `${file}: hostPorts ${p.port} when.equals must be a string, boolean or number`);
    }
  }
});

test('Vaultwarden\'s :443 is published only in mesh_only mode', () => {
  // In tunnel mode (the default beside this appliance) nothing binds :443
  // but the appliance's Caddy; the installer's port check skips the entry.
  const keys = manifests.find(({ data }) => data.slug === 'sentinel-keys');
  assert.ok(keys, 'sentinel-keys manifest missing');
  const p443 = (keys.data.hostPorts || []).find((p) => p.port === 443);
  assert.ok(p443, 'sentinel-keys declares no :443');
  assert.deepStrictEqual(p443.when,
    { config: '.modules.keys.vaultwarden_mode', equals: 'mesh_only' });
});

test('a hostPort never lands in the emergency proxy\'s reserved range', () => {
  // 5171-5198 belongs to lib/render-haproxy.sh, which publishes them from
  // docker-compose.yml unconditionally. A unit binding one of them directly
  // would race the emergency proxy for the port \u2014 and the emergency proxy
  // is the thing that is supposed to still work when everything else does not.
  for (const { file, data } of manifests) {
    for (const p of data.hostPorts || []) {
      const end = p.portEnd === undefined ? p.port : p.portEnd;
      assert.ok(end < 5171 || p.port > 5198,
        `${file}: hostPort ${p.port}-${end} overlaps the emergency range 5171-5198`);
    }
  }
});

test('fields no appliance code reads are only set on a foreign runtime', () => {
  // Setting one of these on an appliance app is silently inert: nothing in
  // enable-app.sh, the renderers or update.sh looks at them. Failing here is
  // the difference between "this does nothing" and finding out months later
  // that a declared resource floor or upgrade gate was never enforced.
  const FOREIGN_ONLY = ['hostPorts', 'ownsInfra', 'bootOrder', 'harnessGate',
                        'preUninstallExport', 'disableRequires'];
  for (const { file, data } of manifests) {
    if (runtimeOf(data) !== 'appliance') continue;
    for (const key of FOREIGN_ONLY) {
      assert.ok(!(key in data),
        `${file}: declares "${key}", which no appliance code path reads. ` +
        `Wire it up first, or set runtime to the orchestrator that honours it.`);
    }
  }
});

test('emergencyPort and rootServedOnly stay appliance-only', () => {
  // Both are answered by appliance machinery \u2014 the HAProxy frontends and the
  // Caddy root-served vhosts. render-haproxy.sh now skips foreign runtimes
  // entirely, so an emergencyPort on one would be a promise nothing keeps.
  for (const { file, data } of manifests) {
    if (runtimeOf(data) === 'appliance') continue;
    assert.ok(data.emergencyPort === undefined,
      `${file}: emergencyPort is served by this appliance's proxy, which skips ` +
      `runtime "${runtimeOf(data)}". Publish the port via hostPorts instead.`);
    for (const sd of data.subdomains || []) {
      assert.ok(!sd || sd.emergencyPort === undefined,
        `${file}: subdomains[].emergencyPort on a foreign runtime is never bound`);
    }
  }
});

test('health shape matches what its runtime can probe', () => {
  // The appliance probes an HTTP path through Caddy; it has no way to run a
  // script that lives in another installer's checkout. doctor.sh and
  // enable-app.sh both read this field as a string on the appliance path.
  for (const { file, data } of manifests) {
    const h = data.health;
    if (h === undefined) {
      assert.notStrictEqual(runtimeOf(data), 'appliance',
        `${file}: an appliance app must declare health`);
      continue;
    }
    if (runtimeOf(data) === 'appliance') {
      assert.strictEqual(typeof h, 'string',
        `${file}: appliance apps declare health as a path; nothing here runs a script`);
      assert.match(h, /^\//, `${file}: health path must be absolute`);
    } else if (typeof h === 'object') {
      assert.ok(h.script, `${file}: health object must name a script`);
    }
  }
});

test('bootOrder does not contradict requiredApps', () => {
  // requiredApps is the hard edge; bootOrder is the ordering within a tier.
  // A unit that starts before something it requires is a boot loop nobody
  // will read as an ordering bug.
  const order = new Map();
  for (const { data } of manifests) {
    if (data.bootOrder !== undefined) order.set(data.slug, data.bootOrder);
  }
  for (const { file, data } of manifests) {
    if (data.bootOrder === undefined) continue;
    for (const dep of data.requiredApps || []) {
      if (!order.has(dep)) continue;
      assert.ok(order.get(dep) < data.bootOrder,
        `${file}: bootOrder ${data.bootOrder} starts before its requiredApp ` +
        `${dep} (bootOrder ${order.get(dep)})`);
    }
  }
});

// A small JSON Schema (draft 2020-12 subset) walker: the keywords
// console/manifest.schema.json actually uses \u2014 type, enum, const, pattern,
// min/maxLength, minimum/maximum, minItems, uniqueItems, items, required,
// properties, additionalProperties, anyOf, allOf/if/then, $ref into $defs.
// Dependency-free on purpose (see the header): ajv would be more faithful
// but the console image deliberately ships no extra packages. Returns a
// list of "<path>: <problem>" strings.
function schemaErrors(schema, value, root, at = '$') {
  const errs = [];
  const typeOf = (v) => Array.isArray(v) ? 'array' : v === null ? 'null' : typeof v;
  const isType = (v, t) => t === 'integer' ? Number.isInteger(v) : t === 'number' ? typeof v === 'number' : typeOf(v) === t;
  const resolve = (s) => (s && s.$ref) ? resolve(s.$ref.replace(/^#\//, '').split('/').reduce((o, k) => (o || {})[k], root)) : s;
  const s = resolve(schema);
  if (!s || typeof s !== 'object') return errs;
  if (s.type !== undefined) {
    const types = Array.isArray(s.type) ? s.type : [s.type];
    if (!types.some((t) => isType(value, t))) { errs.push(`${at}: expected ${types.join('|')}, got ${typeOf(value)}`); return errs; }
  }
  if (s.enum !== undefined && !s.enum.some((e) => JSON.stringify(e) === JSON.stringify(value))) errs.push(`${at}: not one of ${JSON.stringify(s.enum)}`);
  if (s.const !== undefined && JSON.stringify(s.const) !== JSON.stringify(value)) errs.push(`${at}: must be ${JSON.stringify(s.const)}`);
  if (typeof value === 'string') {
    if (s.pattern && !new RegExp(s.pattern).test(value)) errs.push(`${at}: "${value}" does not match ${s.pattern}`);
    if (s.minLength !== undefined && value.length < s.minLength) errs.push(`${at}: shorter than ${s.minLength}`);
    if (s.maxLength !== undefined && value.length > s.maxLength) errs.push(`${at}: longer than ${s.maxLength}`);
  }
  if (typeof value === 'number') {
    if (s.minimum !== undefined && value < s.minimum) errs.push(`${at}: ${value} < ${s.minimum}`);
    if (s.maximum !== undefined && value > s.maximum) errs.push(`${at}: ${value} > ${s.maximum}`);
  }
  if (Array.isArray(value)) {
    if (s.minItems !== undefined && value.length < s.minItems) errs.push(`${at}: fewer than ${s.minItems} items`);
    if (s.uniqueItems && new Set(value.map((v) => JSON.stringify(v))).size !== value.length) errs.push(`${at}: items are not unique`);
    if (s.items) value.forEach((v, i) => errs.push(...schemaErrors(s.items, v, root, `${at}[${i}]`)));
  }
  if (value && typeof value === 'object' && !Array.isArray(value)) {
    for (const k of (s.required || [])) if (!(k in value)) errs.push(`${at}: missing required "${k}"`);
    const props = s.properties || {};
    for (const [k, v] of Object.entries(value)) {
      if (k in props) errs.push(...schemaErrors(props[k], v, root, `${at}.${k}`));
      else if (s.additionalProperties === false) errs.push(`${at}: additional property "${k}" is not allowed`);
      else if (s.additionalProperties && typeof s.additionalProperties === 'object') errs.push(...schemaErrors(s.additionalProperties, v, root, `${at}.${k}`));
    }
  }
  if (s.anyOf && !s.anyOf.some((alt) => schemaErrors(alt, value, root, at).length === 0)) errs.push(`${at}: matches none of the anyOf alternatives`);
  for (const sub of (s.allOf || [])) {
    if (sub.if) {
      if (schemaErrors(sub.if, value, root, at).length === 0) { if (sub.then) errs.push(...schemaErrors(sub.then, value, root, at)); }
      else if (sub.else) errs.push(...schemaErrors(sub.else, value, root, at));
    } else {
      errs.push(...schemaErrors(sub, value, root, at));
    }
  }
  return errs;
}

test('every manifest validates against the published JSON Schema', () => {
  // The backstop for everything the schema declares beyond the runtime
  // guards above \u2014 and the same check tests/federation/e2e-verify.sh runs
  // with python-jsonschema on Linux. A nested "_doc" under routing or sso
  // (additionalProperties: false) is the kind of drift this catches; the
  // schema is the contract vibe-sentinel-installer vendors, so the fix is
  // always in the manifest, never a wider schema.
  for (const { file, data } of manifests) {
    const errs = schemaErrors(schema, data, schema);
    assert.deepStrictEqual(errs, [], `${file} does not validate against console/manifest.schema.json:\n  ${errs.join('\n  ')}`);
  }
  // The walker must actually reject things, or the loop above proves nothing.
  const bad = JSON.parse(JSON.stringify(manifests[0].data));
  bad.routing = { ...(bad.routing || {}), _doc: 'x' };
  assert.ok(schemaErrors(schema, bad, schema).some((e) => /routing: additional property "_doc"/.test(e)),
    'the schema walker must reject an unknown key under routing');
});

test('the published JSON Schema keeps the runtime-conditional required branch', () => {
  // vibe-sentinel-installer relies on the exact shape of this branch.
  const schemaPath = path.join(__dirname, '..', '..', 'console', 'manifest.schema.json');
  const raw = JSON.parse(fs.readFileSync(schemaPath, 'utf8'));
  assert.ok(Array.isArray(raw.allOf) && raw.allOf.length > 0,
    'schema must carry the runtime-conditional required branch');
  const branch = raw.allOf.find((b) => b.if && b.if.properties && b.if.properties.runtime);
  assert.ok(branch, 'no runtime-conditional branch found in schema.allOf');
  assert.strictEqual(branch.if.properties.runtime.const, 'appliance',
    'the conditional must key on runtime === "appliance" so an ABSENT runtime ' +
    'still matches and legacy manifests keep their full required set');
  for (const key of ['image', 'subdomain', 'ports', 'routing', 'env', 'health']) {
    assert.ok(branch.then.required.includes(key),
      `appliance manifests must still require "${key}"`);
  }
  assert.ok(!raw.required.includes('image'),
    'the top-level required list must not demand appliance-only fields');
});

test("preflight's fallback port list matches what compose publishes", () => {
  // lib/preflight.sh keeps a hardcoded copy of the emergency-proxy publish
  // list, used only when docker-compose.yml cannot be parsed - which is
  // exactly the moment nobody is in a position to notice the copy is short.
  // It had drifted by two: 5176 (vibe-1099) and 5177 (vibe-1040) were never
  // added, so the fallback under-reported and the check it feeds passed on
  // ports that were in fact published.
  const root = path.join(__dirname, '..', '..');
  const compose = fs.readFileSync(path.join(root, 'docker-compose.yml'), 'utf8');
  const block = compose.split(/^  emergency-proxy:\s*$/m)[1] || '';
  const stop = block.search(/^  [a-zA-Z0-9_.-]+:\s*$/m);
  const published = [...(stop >= 0 ? block.slice(0, stop) : block)
    .matchAll(/^\s*-\s*"(?:\d{1,3}(?:\.\d{1,3}){3}:)?(\d+):\d+"/gm)]
    .map((m) => Number(m[1])).sort((a, b) => a - b);

  const preflight = fs.readFileSync(path.join(root, 'lib', 'preflight.sh'), 'utf8');
  const hit = preflight.match(/ports="((?:\d+ ?)+)"/);
  assert.ok(hit, 'lib/preflight.sh no longer carries a fallback port list');
  const fallback = hit[1].trim().split(/\s+/).map(Number).sort((a, b) => a - b);

  assert.deepEqual(fallback, published,
    'lib/preflight.sh fallback list and docker-compose.yml publishes disagree: ' +
    `only in compose [${published.filter((p) => !fallback.includes(p))}], ` +
    `only in fallback [${fallback.filter((p) => !published.includes(p))}]`);
});

// --- helpers ------------------------------------------------------------

// Walk the schema and return [dotted-path-with-[] for arrays, maxLength]
// pairs for every string property that declares one.
function collectMaxLengths(node, prefix = '', out = []) {
  if (!node || typeof node !== 'object') return out;
  if (node.properties) {
    for (const [key, sub] of Object.entries(node.properties)) {
      const p = prefix ? `${prefix}.${key}` : key;
      if (typeof sub.maxLength === 'number') out.push([p, sub.maxLength]);
      collectMaxLengths(sub, p, out);
    }
  }
  if (node.items) collectMaxLengths(node.items, `${prefix}[]`, out);
  return out;
}

// Resolve a dotted path (with `[]` for array traversal) against a
// manifest, yielding every concrete { value, at } it reaches.
function resolve(data, pathExpr) {
  let frontier = [{ value: data, at: '' }];
  for (const rawPart of pathExpr.split('.')) {
    const isArray = rawPart.endsWith('[]');
    const key = isArray ? rawPart.slice(0, -2) : rawPart;
    const next = [];
    for (const { value, at } of frontier) {
      if (!value || typeof value !== 'object') continue;
      const child = value[key];
      if (child === undefined) continue;
      const childAt = at ? `${at}.${key}` : key;
      if (isArray) {
        if (!Array.isArray(child)) continue;
        child.forEach((el, i) => next.push({ value: el, at: `${childAt}[${i}]` }));
      } else {
        next.push({ value: child, at: childAt });
      }
    }
    frontier = next;
  }
  return frontier;
}

// --- federation: the console must route lifecycle by runtime --------------

test('the console routes enable/disable by runtime, not by slug', () => {
  // The whole federation rests on this: a `runtime: "sentinel"` unit must
  // reach the host-action queue (queueSentinelAction → lib/host-runner.sh on
  // the host → lib/sentinel-module.sh), and everything else
  // lib/enable-app.sh in-process. A slug-based branch would be exactly the
  // `if (slug === "vibe-tb")` the manifest contract exists to prevent, and
  // would silently break the day a tenth Sentinel module appears.
  const src = fs.readFileSync(
    path.join(__dirname, '..', '..', 'console', 'server.js'), 'utf8');

  assert.match(src, /function queueSentinelAction\(/,
    'console/server.js declares no queueSentinelAction (the host-action bridge)');
  assert.match(src, /function enqueueHostAction\(/,
    'console/server.js declares no enqueueHostAction');
  assert.match(src, /function appRuntime\(/,
    'console/server.js has no appRuntime helper');

  // Slice each handler and assert on its body. Building a regex from a
  // template literal here needs double-escaping that is easy to get wrong and
  // fails as an opaque "Invalid regular expression" rather than a useful
  // message — indexOf says the same thing and cannot be mis-escaped.
  for (const route of ['enable', 'disable']) {
    const start = src.indexOf(`app.post('/api/v1/${route}/:slug'`);
    assert.ok(start >= 0, `no /api/v1/${route}/:slug handler found`);
    const body = src.slice(start, start + 2000);
    assert.ok(body.includes("appRuntime(m) !== 'appliance'"),
      `/api/v1/${route} does not branch on runtime`);
    assert.ok(body.includes('queueSentinelAction'),
      `/api/v1/${route} does not route a foreign runtime to the host-action queue`);
    const branchAt = body.indexOf("appRuntime(m) !== 'appliance'");
    const sentinelAt = body.indexOf('queueSentinelAction');
    assert.ok(sentinelAt > branchAt,
      `/api/v1/${route} reaches queueSentinelAction outside the runtime branch`);
  }

  // No slug-literal branch anywhere near the toggles. (The install form's
  // 'sentinel-core' default is a fallback value, not a branch condition.)
  assert.doesNotMatch(src, /slug\s*===\s*['"]sentinel-/,
    'found a slug-literal branch for a Sentinel module; use runtime instead');
});

test('sameProductAs links are symmetric, resolvable, and cross-installer', () => {
  // One product, two installers (vibe-printer / sentinel-print run one
  // image). The console renders "enable one, not both" from this field on
  // BOTH cards, so a one-sided link would warn on one card and silently
  // say nothing on the other; and a same-runtime twin is not a packaging
  // variant, it is a duplicate manifest.
  const bySlug = new Map();
  for (const { data } of manifests) bySlug.set(data.slug, data);
  for (const { file, data } of manifests) {
    if (data.sameProductAs === undefined) continue;
    const twin = bySlug.get(data.sameProductAs);
    assert.ok(twin,
      `${file}: sameProductAs "${data.sameProductAs}" is not in the catalog`);
    assert.equal(twin.sameProductAs, data.slug,
      `${file}: sameProductAs must be symmetric — ${twin.slug} does not name ${data.slug} back`);
    assert.notEqual(runtimeOf(twin), runtimeOf(data),
      `${file}: sameProductAs pairs the same product across DIFFERENT installers; ` +
      'two manifests with one runtime are a duplicate, not a pair');
  }
});

test('every foreign-runtime manifest carries what the console renders', () => {
  // The card shows a resource floor, a licence and where the unit is served.
  // A manifest missing them renders blank rows and, worse, skips the resource
  // gate entirely - the operator gets an Enable button on a host that cannot
  // run the module.
  for (const { file, data } of manifests) {
    if (runtimeOf(data) === 'appliance') continue;
    assert.ok(data.resources && typeof data.resources.ramMb === 'number',
      `${file}: no resources.ramMb, so the console cannot gate Enable on host size`);
    assert.ok(data.license && data.license.name,
      `${file}: no license.name, so the catalog cannot state the terms`);
    assert.ok(data.ingress && data.ingress.via,
      `${file}: no ingress.via, so the card cannot say where it is served`);
    assert.ok(data.preUninstallExport && Array.isArray(data.preUninstallExport.command),
      `${file}: no preUninstallExport, so uninstall would remove this appliance ` +
      'without exporting compliance artifacts that must outlive the tool');
  }
});

test('a Security Six module is disable-gated and a non-Six one is not', () => {
  // Guards the pairing the compensating-control flow depends on: the four
  // Security Six modules carry disableRequires, and core does not - core is
  // refused outright by modules/module.sh because turning it off is a teardown.
  const six = ['sentinel-mesh', 'sentinel-keys', 'sentinel-pulse', 'sentinel-print'];
  const bySlug = new Map(manifests.map((m) => [m.data.slug, m.data]));
  for (const slug of six) {
    const m = bySlug.get(slug);
    if (!m) continue;   // not yet copied in
    assert.strictEqual(m.disableRequires, 'compensating-control',
      `${slug} is one of the Security Six and must require a compensating control`);
  }
  const core = bySlug.get('sentinel-core');
  if (core) {
    assert.strictEqual(core.disableRequires, undefined,
      'sentinel-core must not be disable-gated; it is refused outright instead');
  }
});

test('a foreign-runtime unit is never offered to the customer landing page', () => {
  // `userFacing !== false` is the ONLY manifest-level gate on both the public
  // landing endpoint and the Settings > Customer landing tab. A Sentinel
  // module left at the default would appear there as a toggle, and an
  // operator could put Wazuh or Vaultwarden on a firm's client-facing page —
  // with a URL that 404s, because this appliance renders no route for a
  // runtime it does not own. These are staff and infrastructure surfaces.
  for (const { file, data } of manifests) {
    if (runtimeOf(data) === 'appliance') continue;
    assert.strictEqual(data.userFacing, false,
      `${file}: a ${runtimeOf(data)} unit must set userFacing:false, or it can be ` +
      'toggled onto the public customer landing page');
  }
});

// ---- Internal app-to-app ports -------------------------------------------
//
// Some apps listen on a second port that only another container may call, over
// vibe_net, with a key. Nothing may take one to the host, the LAN, Caddy or the
// Cloudflare Tunnel. Vibe Portal's 3103 is where Vibe 1099 sends payer copies,
// which carry full TINs (Vibe-Portal ADDENDUM-06 section 8).
const INTERNAL_PORTS = {
  'vibe-files-portal': [3102 /* Vibe Notes */, 3103 /* Vibe 1099 */],
  'vibe-notes':        [3111 /* other apps' messages to staff */],
  'vibe-backup':       [4001 /* Vibe QMS */],
};
const REPO = path.join(__dirname, '..', '..');
const readRepo = (...p) => fs.readFileSync(path.join(REPO, ...p), 'utf8');

// What a manifest says to people or hands to a container, not what it routes.
// Another app's env may well name such a port: calling it is what it is for.
const NOT_ROUTING = new Set(['env', '_doc', 'doc', 'description', 'note', 'helpText']);

/** Every number and string in a manifest that could route, with where it is. */
function routingValues(node, at = '') {
  if (node === null || typeof node !== 'object') return [{ at, value: String(node) }];
  return Object.entries(node)
    .filter(([key]) => !NOT_ROUTING.has(key))
    .flatMap(([key, child]) => routingValues(child, at ? `${at}.${key}` : key));
}

test('no manifest routes an internal app-to-app port', () => {
  for (const [slug, ports] of Object.entries(INTERNAL_PORTS)) {
    const own = manifests.find(({ data }) => data.slug === slug);
    assert.ok(own, `${slug} has no manifest: rename it in INTERNAL_PORTS, or this checks nothing`);
    for (const port of ports) {
      // In its own manifest the number alone routes it (ports, emergencyPort).
      const alone = new RegExp(`(^|\\D)${port}(\\D|$)`);
      for (const { at, value } of routingValues(own.data)) {
        assert.ok(!alone.test(value),
          `${own.file}: ${at} names ${port}, an internal port of ${slug} that must never be routed`);
      }
      // In any other, only with this app's name.
      const named = new RegExp(`${slug}:${port}(\\D|$)`);
      for (const { file, data } of manifests) {
        for (const { at, value } of routingValues(data)) {
          assert.ok(!named.test(value),
            `${file}: ${at} routes to ${slug}:${port}, an internal port that must never be routed`);
        }
      }
    }
  }
});

test('an app with an internal port publishes nothing to the host', () => {
  // No `ports:` at all, rather than none naming the port: a range would hide it,
  // and these apps are reached through Caddy on vibe_net. Host networking would
  // open every port the app listens on.
  for (const slug of Object.keys(INTERNAL_PORTS)) {
    const compose = readRepo('apps', `${slug}.yml`).replace(/^\s*#.*$/gm, '');
    assert.match(compose, new RegExp(`container_name:\\s*${slug}\\b`),
      `apps/${slug}.yml: the container is not called ${slug}, so this checks the wrong thing`);
    assert.doesNotMatch(compose, /^\s*["']?ports["']?\s*:/m,
      `apps/${slug}.yml: publishes a port to the host; reach it through Caddy instead`);
    assert.doesNotMatch(compose, /network_mode["']?\s*:\s*["']?host/,
      `apps/${slug}.yml: host networking would open its internal ports`);
  }
});

test('the console\'s summary port is not published and no proxy names it', () => {
  const { PORT } = require('../../console/lib/qms-summary');
  const named = new RegExp(`(^|\\D)${PORT}(\\D|$)`, 'm');
  for (const p of [['docker-compose.yml'], ['caddy', 'Caddyfile.tmpl'], ['lib', 'render-caddyfile.sh'], ['lib', 'render-haproxy.sh'],
    ['lib', 'ufw-rules.sh'], ['infra', 'cloudflared.yml'], ['infra', 'cloudflared-up.sh']]) {
    assert.doesNotMatch(readRepo(...p), named, `${p.join('/')} names ${PORT}`);
  }
  for (const { file, data } of manifests) {
    for (const { at, value } of routingValues(data)) assert.doesNotMatch(value, new RegExp(`console:${PORT}`), `${file}: ${at}`);
  }
});

test('no proxy or tunnel file names an internal app-to-app port', () => {
  const proxies = [
    ['caddy', 'Caddyfile.tmpl'],
    ...fs.readdirSync(path.join(REPO, 'caddy', 'snippets')).map((f) => ['caddy', 'snippets', f]),
    ['lib', 'render-caddyfile.sh'],
    ['lib', 'render-haproxy.sh'],
    ['infra', 'cloudflared.yml'],
    ['infra', 'cloudflared-up.sh'],
    ['docker-compose.yml'],
  ];
  for (const [slug, ports] of Object.entries(INTERNAL_PORTS)) {
    for (const port of ports) {
      for (const p of proxies) {
        assert.doesNotMatch(readRepo(...p), new RegExp(`(^|\\D)${port}(\\D|$)`, 'm'),
          `${p.join('/')}: names ${port}, an internal port of ${slug} that must never be routed`);
      }
    }
  }
});
