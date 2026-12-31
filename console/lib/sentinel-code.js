'use strict';
// The pairing code a Sentinel server makes (vibe-sentinel-installer,
// modules/mesh/pair-appliance.sh): "VSP1-" and base64url JSON with the four values
// the form otherwise asks for. m: NetBird management URL, k: one-time setup key,
// w: Sentinel's mesh address, p: agent enrollment password.
//
// Only decodes. The values are untrusted input and go through the same checks as
// typed ones. The code holds secrets: never log it or repeat it in an error.

const PREFIX = 'VSP1-';

function decodePairingCode(raw) {
  // A long code is often copied with line breaks in it.
  const code = String(raw == null ? '' : raw).replace(/\s+/g, '');
  if (!code.startsWith('VSP')) {
    return { error: 'That is not a pairing code. It starts with VSP1- and is made on the Sentinel server.' };
  }
  if (!code.startsWith(PREFIX)) {
    return { error: 'This pairing code is from a newer Sentinel. Update this appliance, then try again.' };
  }
  const body = code.slice(PREFIX.length);
  let v = null;
  if (body.length <= 2000 && /^[A-Za-z0-9_-]+$/.test(body)) {
    try { v = JSON.parse(Buffer.from(body, 'base64url').toString('utf8')); } catch (_) { v = null; }
  }
  if (!v || ['m', 'k', 'w', 'p'].some((f) => typeof v[f] !== 'string' || v[f] === '')) {
    return { error: 'The pairing code is incomplete. Copy the whole line again, from VSP1- to the end.' };
  }
  return { values: { management_url: v.m, setup_key: v.k, wazuh_manager: v.w, wazuh_password: v.p } };
}

module.exports = { decodePairingCode };
