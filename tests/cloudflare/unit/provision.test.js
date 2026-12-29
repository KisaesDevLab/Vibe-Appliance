// tests/cloudflare/unit/provision.test.js — infra/cloudflared-up.sh from start
// to finish against a stand-in Cloudflare: request bodies arrive whole, no
// secret is ever an argument, and a refused connector token is not printed.

'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const REPO = path.resolve(__dirname, '..', '..', '..');
const fwd = (p) => p.replace(/\\/g, '/');
const ID = '11111111-2222-3333-4444-555555555555';

const CURL = `#!/usr/bin/env python3
import json, os, sys
a = sys.argv[1:]
hdr = sys.stdin.read() if "@-" in a else ""
m = a[a.index("-X") + 1] if "-X" in a else "GET"
body = a[a.index("--data") + 1] if "--data" in a else None
url = next((x for x in a if x.startswith("http")), "")
with open(os.environ["CALLS"], "a") as f:
    f.write(json.dumps({"m": m, "url": url, "body": body, "argv": a, "auth": hdr.strip()}) + "\\n")
if "api.cloudflare.com" not in url:
    print("200" if any("http_code" in x for x in a) else ""); sys.exit(0)
p = url.split("/client/v4", 1)[1]
res = []
if p.endswith("/tokens/verify"): res = {"status": "active"}
elif p.startswith("/zones/") and "dns_records" not in p: res = {"id": "zone", "name": "firm.test"}
elif p.endswith("/token"):
    if os.environ.get("REFUSE"):
        print(json.dumps({"success": False, "errors": [{"code": 9109, "message": "Unauthorized"}], "result": "connector-secret"})); sys.exit(0)
    res = "connector-secret"
elif p.endswith("/configurations"): res = {"config": {"ingress": []}}
elif p.endswith("/cfd_tunnel") and m == "POST": res = {"id": "${ID}", "name": json.loads(body)["name"]}
elif "/cfd_tunnel/" in p: res = {"id": "${ID}", "name": "vibe-appliance", "deleted_at": None}
elif "dns_records" in p and m in ("POST", "PUT"): res = {"id": "rec1", **json.loads(body)}
print(json.dumps({"success": True, "errors": [], "result": res, "result_info": {"total_pages": 1, "total_count": 0}}))
`;

function provision(env = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'vibe-cfup-'));
  for (const d of ['bin', 'env', 'logs', 'data/caddy']) fs.mkdirSync(path.join(dir, d), { recursive: true });
  fs.writeFileSync(path.join(dir, 'bin', 'curl'), CURL, { mode: 0o755 });
  fs.writeFileSync(path.join(dir, 'bin', 'docker'), `#!/bin/bash\necho "$*" >> "${fwd(dir)}/docker"\ncase "$*" in *State.Status*|*State.Running*) echo running;; *logs*) echo "Registered tunnel connection";; "ps "*) echo abc;; esac\nexit 0\n`, { mode: 0o755 });
  fs.writeFileSync(path.join(dir, 'env', 'shared.env'), 'POSTGRES_PASSWORD=keep\n');
  fs.writeFileSync(path.join(dir, 'env', 'appliance.env'), 'CLOUDFLARE_TUNNEL_API_TOKEN=cf-secret-token\nCLOUDFLARE_ACCOUNT_ID=acc\nCLOUDFLARE_ZONE_ID=zone\nCLOUDFLARE_TUNNEL_ENABLED=true\nCLOUDFLARE_TUNNEL_PUBLISH=vibe-tb\n');
  fs.writeFileSync(path.join(dir, 'state.json'), JSON.stringify({ config: { mode: 'domain', domain: 'firm.test', email: 'a@firm.test' }, apps: { 'vibe-tb': { enabled: true, status: 'running' } } }));
  const calls = path.join(dir, 'calls'); fs.writeFileSync(calls, '');
  const r = spawnSync('bash', [fwd(path.join(REPO, 'infra', 'cloudflared-up.sh'))], {
    encoding: 'utf8', timeout: 80_000,
    env: { ...process.env, PATH: `${path.join(dir, 'bin')}${path.delimiter}${process.env.PATH}`, VIBE_DIR: fwd(dir), APPLIANCE_DIR: fwd(REPO), CALLS: fwd(calls), NO_COLOR: '1', ...env },
  });
  const logs = fs.readdirSync(path.join(dir, 'logs')).map((f) => fs.readFileSync(path.join(dir, 'logs', f), 'utf8')).join('');
  return { status: r.status, out: r.stdout + r.stderr + logs, calls: fs.readFileSync(calls, 'utf8').trim().split('\n').filter(Boolean).map((l) => JSON.parse(l)), shared: fs.readFileSync(path.join(dir, 'env', 'shared.env'), 'utf8'), docker: fs.readFileSync(path.join(dir, 'docker'), 'utf8') };
}

test('a tunnel is created and configured; the token travels on stdin only', { timeout: 90_000 }, () => {
  const r = provision();
  const api = r.calls.filter((c) => c.url.includes('api.cloudflare.com'));
  const made = api.find((c) => c.m === 'POST' && c.url.endsWith('/cfd_tunnel'));
  assert.ok(made, r.out.slice(-1500));
  assert.ok(JSON.parse(made.body).name);
  const cfg = api.filter((c) => c.m === 'PUT' && c.url.endsWith('/configurations')).pop();
  const { ingress } = JSON.parse(cfg.body).config;
  assert.ok(ingress.some((i) => /firm\.test$/.test(i.hostname || '')), cfg.body);
  assert.ok(api.some((c) => c.m === 'POST' && c.url.includes('dns_records') && JSON.parse(c.body).content === `${ID}.cfargotunnel.com`));
  for (const c of api) {
    assert.equal(c.auth, 'Authorization: Bearer cf-secret-token', c.url);
    assert.ok(!c.argv.join(' ').includes('cf-secret-token'));
  }
  assert.match(r.shared, /^TUNNEL_TOKEN=connector-secret$/m);
  assert.match(r.shared, /^POSTGRES_PASSWORD=keep$/m);
  assert.doesNotMatch(r.out, /connector-secret|cf-secret-token/);
  assert.equal(r.status, 0, r.out.slice(-1500));
});

test('a refused connector token: the reason is shown, the response is not', { timeout: 90_000 }, () => {
  const r = provision({ REFUSE: '1' });
  assert.notEqual(r.status, 0);
  assert.match(r.out, /9109 Unauthorized/);
  assert.doesNotMatch(r.out, /connector-secret|cf-secret-token/);
  assert.doesNotMatch(r.shared, /TUNNEL_TOKEN/);
});
