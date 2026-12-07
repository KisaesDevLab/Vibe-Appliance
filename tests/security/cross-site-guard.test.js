'use strict';
const test = require('node:test');
const assert = require('node:assert');
const { isCrossSite, crossSiteGuard } = require('../../console/lib/cross-site-guard');

const auth = { authorization: 'Basic YWRtaW46eA==' };
const req = (method, headers) => ({ method, headers: { host: 'vibe.firm.example', ...headers } });

test('a forged form POST from another site is refused', () => {
  assert.equal(isCrossSite(req('POST', { ...auth, 'sec-fetch-site': 'cross-site' })), true);
});

test('a sibling subdomain (same-site) is refused too', () => {
  assert.equal(isCrossSite(req('POST', { ...auth, 'sec-fetch-site': 'same-site' })), true);
});

test('the admin page itself (same-origin) is allowed', () => {
  assert.equal(isCrossSite(req('POST', { ...auth, 'sec-fetch-site': 'same-origin' })), false);
});

test('GET is never refused, even cross-site', () => {
  assert.equal(isCrossSite(req('GET', { ...auth, 'sec-fetch-site': 'cross-site' })), false);
});

test('requests without credentials are not this guard\'s business', () => {
  assert.equal(isCrossSite(req('POST', { 'sec-fetch-site': 'cross-site' })), false);
});

test('no Sec-Fetch-Site: Origin must match Host', () => {
  assert.equal(isCrossSite(req('POST', { ...auth, origin: 'https://vibe.firm.example' })), false);
  assert.equal(isCrossSite(req('POST', { ...auth, origin: 'https://evil.example' })), true);
  assert.equal(isCrossSite(req('POST', { ...auth, origin: 'null' })), true);
  assert.equal(isCrossSite(req('DELETE', { ...auth, origin: 'http://vibe.firm.example:8443' })), true);
});

test('LAN with a port: Origin host:port matches Host', () => {
  const r = { method: 'POST', headers: { ...auth, host: '192.168.1.20:8080', origin: 'http://192.168.1.20:8080' } };
  assert.equal(isCrossSite(r), false);
});

test('server-to-server calls (no browser headers) pass', () => {
  assert.equal(isCrossSite(req('POST', { ...auth })), false);
});

test('middleware answers 403 and does not call next', () => {
  let code; let called = false;
  const res = { status(c) { code = c; return this; }, type() { return this; }, send() { return this; } };
  crossSiteGuard(req('POST', { ...auth, 'sec-fetch-site': 'cross-site' }), res, () => { called = true; });
  assert.equal(code, 403);
  assert.equal(called, false);
});
