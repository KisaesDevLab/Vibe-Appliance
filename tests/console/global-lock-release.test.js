// tests/console/global-lock-release.test.js
//
// globalOp() holds the console's global lock for the lifetime of one admin
// request. Three ways a request ends; all three must give the lock back.
//
// The bug this pins: the Network page's Save recreates Caddy — the proxy
// the request itself came through — so the connection drops in the middle
// of the handler. 'close' fired before any header was sent (so: no
// release, on purpose, the work is still running), the handler then ran to
// completion and answered a socket that was gone, and 'finish' never
// fires on a destroyed socket. Nothing released. Every app action answered
// "A network mode switch is running (9 minute(s) so far)" for 45 minutes
// with nothing running at all.

'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { EventEmitter } = require('node:events');

const REPO = path.resolve(__dirname, '..', '..');

function load() {
  const src = fs.readFileSync(path.join(REPO, 'console', 'server.js'), 'utf8');
  const start = src.indexOf('function acquireGlobalLock(');
  const opStart = src.indexOf('function globalOp(', start);
  assert.ok(start >= 0 && opStart > start, 'acquireGlobalLock and globalOp are defined');
  const end = src.indexOf('\n}\n', opStart) + 3;
  return new Function(`
    let GLOBAL_LOCK = null;
    const refuseIfBusy = (res) => { if (GLOBAL_LOCK) { res.status(409); return true; } return false; };
    ${src.slice(start, end)}
    return { globalOp, held: () => GLOBAL_LOCK };
  `)();
}

// The slice of an http.ServerResponse that globalOp touches.
function fakeRes() {
  const res = new EventEmitter();
  res.headersSent = false;
  res.statusCode = 200;
  res.status = (c) => { res.statusCode = c; return res; };
  res.end = function end() { res.headersSent = true; res.ended = true; return res; };
  return res;
}

function start(api, action = 'network mode switch') {
  const res = fakeRes();
  let ran = false;
  api.globalOp(action)({}, res, () => { ran = true; });
  return { res, ran: () => ran };
}

test('a normal response releases on finish', () => {
  const api = load();
  const { res, ran } = start(api);
  assert.ok(ran(), 'handler runs');
  assert.equal(api.held().action, 'network mode switch');
  res.end(); res.emit('finish'); res.emit('close');
  assert.equal(api.held(), null);
});

test('a disconnect mid-work keeps the lock while the handler is still running', () => {
  const api = load();
  const { res } = start(api);
  res.emit('close');
  assert.ok(api.held(), 'the script may still be rewriting shared surfaces');
});

test('a disconnect mid-work releases once the handler answers the dead socket', () => {
  const api = load();
  const { res } = start(api);
  res.emit('close');            // Caddy was recreated under the request
  assert.ok(api.held());
  res.end();                    // handler finished; 'finish' will never fire
  assert.equal(api.held(), null, 'the lock must not outlive the work by 45 minutes');
});

test('a disconnect after the response still releases on close', () => {
  const api = load();
  const { res } = start(api);
  res.end();                    // response attempted, socket destroyed before flush
  res.emit('close');
  assert.equal(api.held(), null);
});

test('a late end never clears a newer operation\'s lock', () => {
  const api = load();
  const first = start(api, 'network mode switch');
  first.res.emit('close');
  first.res.end();
  assert.equal(api.held(), null);
  const second = start(api, 'update check');
  assert.equal(api.held().action, 'update check');
  first.res.end();              // stray second end from the old handler
  assert.equal(api.held().action, 'update check', 'release is ownership-checked');
  second.res.end(); second.res.emit('finish');
  assert.equal(api.held(), null);
});

test('a second operation is refused while the first holds the lock', () => {
  const api = load();
  start(api);
  const again = start(api, 'update check');
  assert.equal(again.ran(), false);
  assert.equal(again.res.statusCode, 409);
});
