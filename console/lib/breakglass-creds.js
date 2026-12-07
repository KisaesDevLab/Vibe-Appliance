// console/lib/breakglass-creds.js — a product's Vibe Auth break-glass
// admin, as the admin console's First-login panel shows it.
//
// lib/identity.sh stores each registered product's emergency-admin
// password in vibe-auth.env as VIBE_BREAKGLASS_PASSWORD_<SLUG> (slug
// upper-cased, '-' → '_', the same as identity.sh _id_breakglass_key).
// Manifest-driven: any sso-capable manifest qualifies unless it says
// sso.breakglassProvided: false (MyBooks keeps its own sign-in instead).

'use strict';

function breakglassKey(slug) {
  return 'VIBE_BREAKGLASS_PASSWORD_' + String(slug).toUpperCase().replace(/-/g, '_');
}

// → { username, password, login_url } or null when the product has no
// break-glass admin (not sso-capable, opted out, or not registered yet).
function breakglassFor(manifest, vibeAuthEnv, baseUrl) {
  const sso = (manifest && manifest.sso) || {};
  if (!sso.capable || sso.breakglassProvided === false) return null;
  const password = (vibeAuthEnv || {})[breakglassKey(manifest.slug)];
  if (!password) return null;
  const base = String(baseUrl || '');
  return {
    username: sso.breakglassIdentifier || 'vibe-breakglass',
    password,
    login_url: base.startsWith('http') ? base.replace(/\/$/, '') + '/login/local' : '/login/local',
  };
}

module.exports = { breakglassKey, breakglassFor };
