// console-key.js — proves to a console-proxied app that a request came
// through this console.
//
// Such an app signs nobody in: the console's admin login is its only door.
// But every container on vibe_net can reach it directly, without that door.
// An app whose manifest names `routing.consoleKey` (an env var of its own,
// made by enable-app.sh) refuses a request that does not carry the key.
//
// The env file is read on every call, so a key made while the console is
// running works without a restart. No key there means an app from before
// this existed: the request goes out as it always did.
'use strict';

const HEADER = 'x-vibe-console-key';

/** The header to add for this app, or none. `readEnv(slug)` returns the app's env file as a map. */
function consoleKeyHeaders(manifest, readEnv) {
  const name = manifest && manifest.routing && manifest.routing.consoleKey;
  const key = name ? (readEnv(manifest.slug) || {})[name] : '';
  return key ? { [HEADER]: key } : {};
}

module.exports = { HEADER, consoleKeyHeaders };
