// Regressions from the December 2026 review: the ways a failover could lose
// work or leave two boxes live. No Postgres, restic or network needed.
import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test, type TestContext } from "node:test";
import { runCapture } from "../src/capture/capture.ts";
import { loadConfig } from "../src/config.ts";
import { FakeAppliance } from "../src/contracts/fakes/fakeAppliance.ts";
import { FakeRepository, FakeRepositoryBackend } from "../src/contracts/fakes/fakeRepository.ts";
import { loadOrCreateIdentity } from "../src/crypto/identity.ts";
import { BucketLink, DirectLink, knownLease, rememberLease } from "../src/link/link.ts";
import { Store } from "../src/overlay/store.ts";
import { setPairing } from "../src/pairing/state.ts";
import type { Paths } from "../src/paths.ts";
import type { Pg } from "../src/pg/pg.ts";
import { cancelSwitchover } from "../src/promote/failback.ts";
import { promoteChecks, runPromote, type PromoteDeps } from "../src/promote/promote.ts";
import { ResticRepository } from "../src/repo/restic.ts";
import { Runtime } from "../src/runtime.ts";
import { computeStatus } from "../src/status.ts";
import { runSync, type SyncDeps, type SyncStep, type VerifiedCopy } from "../src/sync/sync.ts";
import { FakeBucket, FakeS3 } from "./helpers/fakeS3.ts";

const P = "a".repeat(32), S = "b".repeat(32);
const copyOf = (id: string, at = new Date().toISOString()): VerifiedCopy => ({ snapshotId: id, createdAt: at, verifiedAt: at, applianceCommit: "a", enabledApps: [], databases: [] });
const pgStub = {
  listDatabases: async () => [], dumpGlobals: async (f: string) => writeFileSync(f, "--"), applyGlobals: async () => "",
  exists: async () => false, recoverSwap: async () => "none", dropIncoming: async () => {},
} as unknown as Pg;

function standbyStore(copy = copyOf("s1")): Store {
  const ss = new Store(":memory:");
  ss.setRole("standby", "t", "t");
  setPairing(ss, { mode: "direct", peerNodeId: P, repoPassword: "repo-password", pairedAt: new Date().toISOString() });
  ss.set("verifiedCopy", copy);
  return ss;
}

/** A primary and a standby sharing one repository; the databases are stubbed. */
function boxes() {
  const root = mkdtempSync(join(tmpdir(), "vs-safe-")), tree = join(root, "tree"), stage = join(root, "stage");
  mkdirSync(join(tree, "data/apps"), { recursive: true });
  mkdirSync(join(tree, "env"));
  writeFileSync(join(tree, "state.json"), "{}");
  writeFileSync(join(tree, "data/apps/a"), "1");
  const paths = (n: string, appliance: string): Paths => ({ appliance, stage, mirror: join(root, n, "mirror"), mirrorPrev: join(root, n, "mirror.prev"), hostedRepo: join(root, n, "repo"), archive: join(root, n, "archive"), cache: join(root, n, "cache") });
  const ps = new Store(":memory:"); ps.setRole("primary", "t", "t");
  const ss = standbyStore(); ss.unset("verifiedCopy");
  const be = new FakeRepositoryBackend(), rw = new FakeRepository("read-write", be), ro = new FakeRepository("read-only", be);
  const pBox = new FakeAppliance({ apps: ["vibe-tb"], applianceCommit: "aaa1111" });
  const sBox = new FakeAppliance({ apps: [], standbyMode: true, applianceCommit: "aaa1111" });
  return {
    ss, pBox, sBox, ids: () => be.snapshots.map((s) => s.info.id),
    capture: () => runCapture({ store: ps, repo: rw, pg: pgStub, appliance: pBox, paths: paths("p", tree), pruneAfter: false }),
    sync: (x: Partial<SyncDeps> = {}) => runSync({ store: ss, repo: ro, pg: pgStub, appliance: sBox, paths: paths("s", join(root, "st")), pruneHosted: (k: string[]) => rw.prune(k), ...x }),
  };
}

test("sync: a copy that arrives while an older one is being restored is not deleted", async () => {
  const w = boxes();
  const older = await w.capture();
  let newer = "";
  const r = await w.sync({ onStep: async (s: SyncStep) => { if (s === "verify-databases") newer = (await w.capture()).snapshotId; } });
  assert.equal(r.status, "ok");
  assert.ok(newer && w.ids().includes(newer), "the newer copy (the final copy of a switchover, at worst) is still there");
  assert.equal((await w.sync()).status, "ok");
  assert.equal(w.ss.get<VerifiedCopy>("verifiedCopy")!.snapshotId, newer);
  assert.ok(!w.ids().includes(older.snapshotId), "the older copy goes once the newer one is in place");
});

test("sync: an abort stops an image download at once; a sync past the swap still finishes", async () => {
  const w = boxes();
  await w.capture();
  w.pBox.current.imageDigests = { "vibe-tb": "x@sha256:1" };
  await w.capture();
  const abort = new AbortController();
  w.sBox.pullImages = (_d: Record<string, string>, signal?: AbortSignal) => new Promise<{ failed: string[] }>((_ok, no) => { signal!.addEventListener("abort", () => no(signal!.reason as Error)); });
  setTimeout(() => abort.abort(new Error("stopped because a promote started")), 50);
  const out = await w.sync({ signal: abort.signal }).then((r) => JSON.stringify(r), (e: Error) => e.message);
  assert.match(out, /promote started/);
  assert.equal(w.ss.get("imagesReady") ?? null, null, "a stopped download is not recorded as images missing");
});

test("sync: a version the host never moves to is reported, once it has had time to", async () => {
  const w = boxes();
  let t = Date.UTC(2026, 11, 1, 3);
  const now = () => new Date(t);
  w.pBox.current.applianceCommit = "bbb2222";
  w.sBox.mirrorVersion = async () => {}; // queued; the host action fails every night
  const issues: string[][] = [];
  for (let night = 0; night < 3; night++) {
    await w.capture();
    const r = await w.sync({ now });
    issues.push(r.status === "ok" ? r.versionIssues : ["not ok"]);
    t += 24 * 3_600_000;
  }
  assert.deepEqual(issues[0], [], "the first request has only just been made");
  for (const i of issues.slice(1)) { assert.equal(i.length, 1); assert.match(i[0]!, /could not move to the primary's appliance version/); assert.match(i[0]!, /bbb2222/); }
  w.sBox.current.applianceCommit = "bbb2222";
  await w.capture();
  const healed = await w.sync({ now });
  assert.deepEqual(healed.status === "ok" && healed.versionIssues, []);
});

test("promote checks (bucket): a heartbeat that cannot be read is 'cannot tell', never 'primary is down'", async () => {
  const bucket = new FakeBucket(), ss = standbyStore(), s3 = new FakeS3(bucket, true);
  bucket.objects.set("control/heartbeat.json", JSON.stringify({ nodeId: P, at: new Date().toISOString(), switchover: null }));
  const get = s3.get.bind(s3);
  s3.get = async (k: string) => { if (k.includes("heartbeat")) throw new Error("503 ServiceUnavailable"); return get(k); };
  const c = await promoteChecks({ store: ss, link: new BucketLink(ss, s3) });
  assert.equal(c.blocked, true);
  assert.equal(c.bucketUnreachable, true);
});

test("promote: Continue refuses when the primary has come back, as long as the lease has not moved", async () => {
  const ss = standbyStore();
  rememberLease(ss, { epoch: 1, holderNodeId: P, writtenAt: "x", reason: "pairing" });
  const box = new FakeAppliance({ apps: ["vibe-tb"], standbyMode: true });
  let up = false, broken = true;
  const link = new DirectLink(ss, { request: async (_m: string, p: string) => {
    if (!up) throw new Error("down");
    return (p === "/peer/hello" ? { nodeId: P, role: "primary", switchover: null } : []) as never;
  } });
  const d = { store: ss, link, appliance: box, recoverSync: async () => { if (broken) throw new Error("database is down"); }, takeWriteAccess: async () => link, deployment: async () => ({ mode: "domain", tunnel: true, address: "" }), healthTimeoutMs: 20, healthPollMs: 1 } as unknown as PromoteDeps;
  assert.equal((await runPromote(d, { confirm: "PROMOTE", actor: "admin" })).ok, false);
  up = true; broken = false;
  await assert.rejects(runPromote(d, { actor: "admin" }), /still answering.*cancel this promote/s);
  assert.equal(ss.role, "standby");
  assert.equal(knownLease(ss)!.holderNodeId, P);
  up = false;
  assert.equal((await runPromote(d, { actor: "admin" })).ok, true, "with the primary down again, Continue works");
});

test("promote: the copy named and leased is the one recovery put in place", async () => {
  const ss = standbyStore(copyOf("old", "2026-12-26T02:30:00.000Z"));
  const link = new DirectLink(ss, { request: async () => { throw new Error("down"); } });
  const box = new FakeAppliance({ apps: ["vibe-tb"], standbyMode: true });
  const d = { store: ss, link, appliance: box, recoverSync: async () => { ss.set("verifiedCopy", copyOf("new", "2026-12-27T02:30:00.000Z")); }, takeWriteAccess: async () => link, deployment: async () => ({ mode: "lan", tunnel: false, address: "" }), healthTimeoutMs: 20, healthPollMs: 1 } as unknown as PromoteDeps;
  const r = await runPromote(d, { confirm: "PROMOTE", actor: "a" });
  assert.equal(r.ok, true);
  assert.equal(r.dataAt, "2026-12-27T02:30:00.000Z");
  assert.equal(knownLease(ss)!.dataAt, "2026-12-27T02:30:00.000Z");
});

test("switchover cancel: no longer announced by the time the apps start", async () => {
  const ps = new Store(":memory:");
  ps.setRole("primary", "t", "t");
  ps.set("operation", "switchover");
  ps.set("switchover", { snapshotId: "final", at: "x" });
  const box = new FakeAppliance({ apps: ["vibe-tb"], running: false });
  const start = box.startApps.bind(box);
  let announced: unknown = "not started";
  box.startApps = async () => { announced = ps.get("switchover") ?? null; await start(); };
  const link = new DirectLink(ps, { request: async () => [] as never });
  await cancelSwitchover({ store: ps, appliance: box, capture: async () => "", announce: async () => {}, link }, "admin");
  assert.equal(announced, null);
});

test("status: a pair made minutes ago is waiting for its first report, not stale", () => {
  const ps = new Store(":memory:"), t = Date.UTC(2026, 11, 1);
  ps.setRole("primary", "t", "t");
  setPairing(ps, { mode: "direct", peerNodeId: S, repoPassword: "repo-password", pairedAt: new Date(t).toISOString() });
  assert.equal(computeStatus(ps, { staleAfterHours: 36 }, new Date(t + 60_000)).health, "healthy");
  assert.equal(computeStatus(ps, { staleAfterHours: 36 }, new Date(t + 37 * 3_600_000)).health, "stale");
});

/** A real Runtime on a standby whose primary is down (port 1 refuses at once). */
async function runtime(t: TestContext) {
  const root = mkdtempSync(join(tmpdir(), "vs-rt-")), tree = join(root, "vibe"), data = join(root, "sb");
  mkdirSync(join(tree, "env"), { recursive: true });
  writeFileSync(join(tree, "env/shared.env"), "POSTGRES_PASSWORD=not-a-real-password\n");
  writeFileSync(join(tree, "state.json"), "{}");
  const config = loadConfig({ VIBE_STANDBY_APPLIANCE_DIR: tree, VIBE_STANDBY_DATA_DIR: data, VIBE_STANDBY_LOCAL_DIR: join(data, "local") });
  const store = new Store(config.localDir);
  store.setRole("standby", "t", "t");
  setPairing(store, { mode: "direct", peerNodeId: P, repoPassword: "repo-password", pairedAt: new Date().toISOString(), peerFingerprint: "0".repeat(64), peerAddresses: ["127.0.0.1"], peerPort: 1 });
  store.set("verifiedCopy", copyOf("s1"));
  const box = new FakeAppliance({ apps: ["vibe-tb"], standbyMode: true }); // with no app at all, a promote waits 10 minutes for one
  const rt = new Runtime({ config, store, identity: await loadOrCreateIdentity(config.localDir, store.nodeId), appliance: box });
  rt.pg = async () => pgStub;
  t.after(() => rt.stop()); // a promoted box opens its listener
  return { rt, box };
}
const until = async (what: string, ok: () => boolean, ms = 10_000) => {
  for (const end = Date.now() + ms; !ok(); ) { if (Date.now() > end) assert.fail(`timed out waiting for ${what}`); await new Promise((r) => setTimeout(r, 20)); }
};

test("runtime: Promote stops a sync that is waiting on an image download, and runs on", async (t) => {
  const { rt, box } = await runtime(t);
  t.mock.method(ResticRepository.prototype, "listSnapshots", async () => [{ id: "s2", createdAt: "x", sourceNodeId: "n", stagePath: "/stage" }]);
  t.mock.method(ResticRepository.prototype, "readFile", async () => Buffer.from(JSON.stringify({ schemaVersion: 1, snapshotId: "s2", imageDigests: { a: "x@sha256:1" }, databases: [] })));
  let pulling = false;
  box.pullImages = (_d: Record<string, string>, signal?: AbortSignal) => new Promise<{ failed: string[] }>((_ok, no) => { pulling = true; signal!.addEventListener("abort", () => no(signal!.reason as Error)); });
  void rt.syncNow().catch(() => {});
  await until("the download to start", () => pulling);
  const t0 = Date.now();
  rt.promoteStart("PROMOTE", "admin");
  await until("the sync to stop", () => !rt.busy());
  assert.ok(Date.now() - t0 < 5_000, "in seconds, not when a two-hour download ends");
  if (rt.promoteRunning) await assert.rejects(rt.syncNow(), /promote is in progress/, "and no other sync gets in between");
  await until("the promote to end", () => !rt.promoteRunning);
});

test("runtime: a promote that is running cannot be cancelled underneath itself", async (t) => {
  const { rt } = await runtime(t);
  rt.promoteStart("PROMOTE", "admin");
  assert.equal(rt.promoteRunning, true);
  await assert.rejects(rt.promoteCancel("admin"), /running right now/);
  await until("the promote to end", () => !rt.promoteRunning);
});
