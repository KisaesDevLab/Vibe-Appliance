// tests/console/first-login-breakglass.test.js
//
// Vibe Notes's first sign-in is its Vibe Auth break-glass admin (a Vibe
// Auth sign-in never creates a Notes account), and its First-login card
// said the password was in CREDENTIALS.txt. The panel itself never showed
// it: it read only the app's own env file, and it hid setup-wizard apps
// such as Notes altogether. These lock down where the panel finds it.

'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const REPO = path.resolve(__dirname, '..', '..');
const { breakglassKey, breakglassFor } = require(path.join(REPO, 'console', 'lib', 'breakglass-creds'));
const manifest = (slug) => JSON.parse(fs.readFileSync(path.join(REPO, 'console', 'manifests', slug + '.json'), 'utf8'));

test('the key matches lib/identity.sh _id_breakglass_key', () => {
  assert.equal(breakglassKey('vibe-notes'), 'VIBE_BREAKGLASS_PASSWORD_VIBE_NOTES');
  const sh = fs.readFileSync(path.join(REPO, 'lib', 'identity.sh'), 'utf8');
  assert.match(sh, /_id_breakglass_key\(\) \{[^}]*tr 'a-z-' 'A-Z_'[^}]*VIBE_BREAKGLASS_PASSWORD_%s/);
});

test('Vibe Notes: the break-glass admin comes from vibe-auth.env', () => {
  const env = { VIBE_BREAKGLASS_PASSWORD_VIBE_NOTES: 's3cret' };
  const bg = breakglassFor(manifest('vibe-notes'), env, 'https://notes.firm.example/');
  assert.deepEqual(bg, {
    username: 'vibe-breakglass',
    password: 's3cret',
    login_url: 'https://notes.firm.example/login/local',
  });
});

test('not registered yet: nothing to show', () => {
  assert.equal(breakglassFor(manifest('vibe-notes'), {}, 'https://notes.firm.example'), null);
});

test('an app that opts out (MyBooks) never shows one, even if a value exists', () => {
  const env = { VIBE_BREAKGLASS_PASSWORD_VIBE_MYBOOKS: 'x' };
  assert.equal(breakglassFor(manifest('vibe-mybooks'), env, 'https://books.firm.example'), null);
});

test('a manifest naming its own identifier uses it', () => {
  const m = { slug: 'x-app', sso: { capable: true, breakglassIdentifier: 'breakglass@firm.local' } };
  const bg = breakglassFor(m, { VIBE_BREAKGLASS_PASSWORD_X_APP: 'p' }, '/x-app/');
  assert.equal(bg.username, 'breakglass@firm.local');
  assert.equal(bg.login_url, '/login/local');
});

test('the panel lists an app that has a break-glass admin, whatever its type', () => {
  const html = fs.readFileSync(path.join(REPO, 'console', 'ui', 'admin.html'), 'utf8');
  assert.match(html, /\(it\.breakglass && it\.breakglass\.password\)\)/);
  assert.match(html, /<dt>emergency admin<\/dt>/);
});
