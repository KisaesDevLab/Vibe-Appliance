// console/lib/redact.js — what may leave this box for an AI provider.
//
// lib/log.sh has no scrubber, and the scripts append command output (docker
// pull, compose, migrations, the last 50 lines of an app's container logs)
// to the same files as their own entries. App output can hold client data,
// so log text goes to a model only through this module:
//
//   1. splitLog()    keeps the lines lib/log.sh (or the console) wrote and
//                    withholds every other line. An admin may choose to
//                    share the withheld lines after reading them.
//   2. redactText()  removes secrets from whatever is sent, by value (every
//                    secret in the env files) and by pattern.
//
// Pure functions except collectSecretValues(), which reads the env files and
// THROWS if it cannot: a caller must send nothing rather than send text that
// was not checked against them.

'use strict';

const crypto = require('node:crypto');
const fs     = require('node:fs');
const path   = require('node:path');

const MASK = '[REDACTED]';
const MIN_SECRET_LEN = 6;

const SECRET_KEY_RE = /PASS|SECRET|TOKEN|SALT|CREDENTIAL|PRIVATE|WEBHOOK|DSN|(^|_)KEY(_|$)/i;
// Names that match the above but hold settings, not secrets.
const NOT_SECRET_KEY_RE = /PUBLIC_KEY|_PER_TOKEN_|_TOKENS$|_FILE$|_PATH$|_DIR$|_TTL|_DAYS$|_MODE$/i;

const isSecretKey = (key) => SECRET_KEY_RE.test(key) && !NOT_SECRET_KEY_RE.test(key);

function unquote(value) {
  const v = String(value == null ? '' : value).trim();
  const m = /^(["'])([\s\S]*)\1$/.exec(v);
  return m ? m[2] : v;
}

// The secret values in one { KEY: value } map: values of secret-looking (or
// declared-secret) keys, and the password inside any URL value.
function secretValuesIn(env, declaredSecret = () => false) {
  const out = new Set();
  const add = (v) => {
    if (!v || v.length < MIN_SECRET_LEN) return;
    if (/^(true|false|\d{1,7})$/i.test(v)) return;
    out.add(v);
  };
  for (const [key, raw] of Object.entries(env || {})) {
    const value = unquote(raw);
    if (!value) continue;
    if (isSecretKey(key) || declaredSecret(key)) add(value);
    const url = /^[a-z][a-z0-9+.-]*:\/\/[^\s/@]*?:([^\s@]+)@/i.exec(value);
    if (url) {
      add(url[1]);
      try { add(decodeURIComponent(url[1])); } catch { /* not encoded */ }
    }
  }
  return out;
}

function parseEnv(text) {
  const out = {};
  for (const raw of text.split('\n')) {
    const line = raw.trim().replace(/^export\s+/, '');
    const eq = line.indexOf('=');
    if (!line || line.startsWith('#') || eq < 1) continue;
    out[line.slice(0, eq).trim()] = line.slice(eq + 1);
  }
  return out;
}

// Every secret value the console knows of. `envDir` holds shared.env,
// appliance.env and <slug>.env; `extraEnv` is process.env (values baked in at
// container start may since have been rotated on disk, so both are checked).
function collectSecretValues({ envDir, extraEnv, extraValues = [], declaredSecret }) {
  const values = secretValuesIn(extraEnv, declaredSecret);
  // Not just *.env: a hand-made copy (shared.env.bak) holds live secrets too.
  for (const ent of fs.readdirSync(envDir, { withFileTypes: true })) {
    if (!ent.isFile() || !/\.env(\.|$)/.test(ent.name)) continue;
    const text = fs.readFileSync(path.join(envDir, ent.name), 'utf8');
    for (const v of secretValuesIn(parseEnv(text), declaredSecret)) values.add(v);
  }
  for (const v of extraValues) if (v && v.length >= MIN_SECRET_LEN) values.add(v);
  return values;
}

const PATTERNS = [
  // PEM private keys, real line breaks or escaped ones.
  [/-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?(-----END [A-Z ]*PRIVATE KEY-----|$)/g, MASK],
  // user:password@ in a URL.
  [/([a-z][a-z0-9+.-]*:\/\/[^\s/:@"']*:)[^\s@"']+@/gi, `$1${MASK}@`],
  // Query strings and fragments of URLs carry sign-in codes and tokens.
  [/(https?:\/\/[^\s?#"'\\<>]+[?#])[^\s"'\\<>]+/gi, `$1${MASK}`],
  // Headers.
  [/((?:proxy-)?authorization\\?["']?\s*[:=]\s*\[?\\?["']?)(?:(?:basic|bearer|token)\s+)?[^\s"'\\,\]]+/gi, `$1${MASK}`],
  [/((?:set-)?cookie\\?["']?\s*[:=]\s*\[?\\?["']?)[^"'\\\r\n]+/gi, `$1${MASK}`],
  [/\b(bearer|basic)\s+(?=[A-Za-z0-9+/_.=-]*[0-9+/_=.-])[A-Za-z0-9+/_.=-]{12,}/gi, `$1 ${MASK}`],
  // Well-known token shapes.
  [/\bsk-[A-Za-z0-9_-]{16,}/g, MASK],
  [/\b(?:gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,})/g, MASK],
  [/\b(?:AKIA|ASIA)[A-Z0-9]{16}\b/g, MASK],
  [/\btskey-[A-Za-z0-9-]{10,}/g, MASK],
  [/\bxox[a-z]-[A-Za-z0-9-]{10,}/g, MASK],
  [/\bre_[A-Za-z0-9_]{16,}/g, MASK],
  [/\beyJ[A-Za-z0-9_-]{8,}(?:\.[A-Za-z0-9_-]+){0,2}/g, MASK],
  // Social Security numbers and EINs: no diagnosis ever needs one.
  [/\b\d{3}-\d{2}-\d{4}\b/g, MASK],
  [/\b\d{2}-\d{7}\b/g, MASK],
];

// NAME=value / "name": "value" for names that sound secret. With a colon and
// no quotes, a plain lower-case word is prose ("token: rejected") and stays.
const ASSIGN_RE = /([A-Za-z0-9_.-]*(?:passw(?:or)?d|passphrase|secret|token|api[_-]?key|private[_-]?key|access[_-]?key|encryption[_-]?key|master[_-]?key)[A-Za-z0-9_-]*)(\\?["']?\s*)([:=])(\s*)(\\?["']?)([^\s"'\\,;&}\])]{4,})/gi;

function redactText(text, secretValues = []) {
  let s = String(text == null ? '' : text);
  // Longest first, so a secret that contains another is removed whole.
  const forms = new Set();
  for (const v of secretValues) {
    forms.add(v);
    forms.add(JSON.stringify(v).slice(1, -1));
    forms.add(encodeURIComponent(v));
    if (v.length >= 8) forms.add(Buffer.from(v, 'utf8').toString('base64'));
  }
  for (const f of [...forms].sort((a, b) => b.length - a.length)) {
    if (f && s.includes(f)) s = s.split(f).join(MASK);
  }
  for (const [re, to] of PATTERNS) s = s.replace(re, to);
  s = s.replace(ASSIGN_RE, (m, name, close, sep, space, open, value) => {
    if (value.startsWith('[REDACTED')) return m;
    if (sep === ':' && !open && /^[a-z]+\.?$/.test(value)) return m;
    if (/^(true|false|null|undefined)$/i.test(value)) return m;
    return name + close + sep + space + open + MASK;
  });
  return s;
}

// True only for a line in the exact shape lib/log.sh and the console write.
// Parsing as JSON is not enough: several apps log JSON of their own.
const OWN_LINE_RE = /^\{"ts":"\d{4}-\d\d-\d\dT[\d:.]+Z","phase":"/;
function isApplianceLine(line) {
  if (!OWN_LINE_RE.test(line)) return false;
  try {
    const o = JSON.parse(line);
    return [o.ts, o.phase, o.level, o.msg].every((v) => typeof v === 'string');
  } catch {
    return false;
  }
}

// Keep the LAST `max` characters, cut at a line start: errors are at the end.
function keepEnd(text, max) {
  if (text.length <= max) return text;
  const slice = text.slice(text.length - max);
  const nl = slice.indexOf('\n');
  return '[…earlier lines truncated…]\n' + (nl >= 0 ? slice.slice(nl + 1) : slice);
}

// The end of a log, as it may be sent. Walks back from the last line until
// `lines` appliance lines are found. Both texts come back redacted; `digest`
// identifies the withheld text, so a caller can send exactly what the admin
// read and nothing that arrived since.
function splitLog(raw, { lines = 300, maxChars = 16384, maxWithheldChars = 8192, secretValues = [] } = {}) {
  const kept = [];
  const held = [];
  const all = String(raw || '').split('\n');
  for (let i = all.length - 1; i >= 0 && kept.length < lines; i--) {
    const line = all[i].replace(/\r$/, '');
    if (!line.trim()) continue;
    (isApplianceLine(line) ? kept : held).push(line);
  }
  // Redact before trimming: a secret cut in half would no longer match.
  const clean = (a, max) => keepEnd(redactText(a.reverse().join('\n'), secretValues), max);
  const withheldCount = held.length;
  const linesKept = kept.length;
  const withheldText = clean(held, maxWithheldChars);
  return {
    text: clean(kept, maxChars),
    linesKept,
    withheldCount,
    withheldText,
    digest: withheldCount ? crypto.createHash('sha256').update(withheldText).digest('hex').slice(0, 32) : null,
  };
}

module.exports = { redactText, splitLog, isApplianceLine, collectSecretValues, secretValuesIn, isSecretKey, MASK };
