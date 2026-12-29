// Nightly sync on the standby. Restores the latest snapshot beside the last
// verified copy, verifies it, and only then replaces that copy.
//
// What "the copy" is: (a) the mirror directory, holding the primary's files,
// and (b) the databases in this box's Postgres. Files are placed into
// /opt/vibe only at promote; nothing here writes outside the data directory.
//
// Crash safety (invariant 5). Until `swapPending` is recorded, a failure or
// crash rolls BACK: the mirror returns to its hard-link copy and incoming
// databases are dropped. Once `swapPending` is recorded every database has
// been verified, so recovery rolls FORWARD and finishes the swaps. There is
// no point at which files and databases can be left from different nights.
import { existsSync } from "node:fs";
import { rename, rm, stat } from "node:fs/promises";
import { join } from "node:path";
import type { ApplianceControl } from "../contracts/appliance.ts";
import { readManifest, type Repository, type SnapshotManifest } from "../contracts/repository.ts";
import type { Store } from "../overlay/store.ts";
import type { Paths } from "../paths.ts";
import type { Pg } from "../pg/pg.ts";
import { run } from "../util/run.ts";
import { checkSeal, sha256File, type SealMismatch } from "../capture/capture.ts";

export interface SyncDeps {
  store: Store;
  /** Read-only view of the repository. */
  repo: Repository;
  pg: Pg;
  appliance: ApplianceControl;
  paths: Paths;
  /** Direct mode only: prune the repository this box hosts, keeping the given snapshots. */
  pruneHosted?: (keepIds: string[]) => Promise<void>;
  /** Tell the primary how the sync went, if it can be reached. */
  report?: (outcome: SyncOutcome) => Promise<void>;
  /** Test hook: called when a step starts; may throw to simulate a crash. */
  onStep?: (step: SyncStep) => void | Promise<void>;
  /** Aborted when a promote starts: the sync stops at once instead of keeping the firm down. */
  signal?: AbortSignal;
  now?: () => Date;
}

export const SYNC_STEPS = ["recover", "select", "manifest", "restore-files", "verify-files", "restore-databases", "verify-databases", "swap", "commit", "mirror-version"] as const;
export type SyncStep = (typeof SYNC_STEPS)[number];

export interface VerifiedCopy {
  snapshotId: string;
  /** When the primary took it: the data age is measured from here. */
  createdAt: string;
  verifiedAt: string;
  applianceCommit: string;
  enabledApps: string[];
  databases: string[];
}

export type SyncOutcome =
  | { status: "ok"; snapshotId: string; changed: boolean; versionIssues: string[] }
  | { status: "failed"; step: SyncStep; error: string }
  | { status: "skipped"; reason: string };

interface SwapPending { snapshotId: string; databases: string[]; copy: VerifiedCopy }
/** What the "mirror-version" step still has to do for a snapshot whose data is already in place. */
/** Are the primary's exact images on this box, ready for a drill or a promote? */
export interface ImagesReady { at: string; total: number; failed: string[] }

/** Pull the primary's images by digest (present ones cost a registry check) and record the result. */
async function ensureImages(d: SyncDeps, digests: Record<string, string>): Promise<string[]> {
  const at = (d.now ?? (() => new Date()))().toISOString();
  try {
    const { failed } = await d.appliance.pullImages(digests, d.signal);
    d.store.set("imagesReady", { at, total: Object.keys(digests).length, failed } satisfies ImagesReady);
    return failed.map((ref) => `could not pull the image for ${ref}`);
  } catch (err) {
    if (d.signal?.aborted) throw err; // stopped on purpose: says nothing about the images
    d.store.set("imagesReady", { at, total: Object.keys(digests).length, failed: Object.keys(digests) } satisfies ImagesReady);
    return [`image pull failed: ${(err as Error).message}`];
  }
}

interface VersionPending { snapshotId: string; applianceCommit: string; enabledApps: string[]; imageDigests: Record<string, string>; cautions: string[] }

/** The hard-link copy while it is still being made. Only a finished copy is ever named `mirror.prev`. */
const partialPrev = (paths: Paths): string => `${paths.mirrorPrev}.partial`;

/** An operation that must not overlap with a sync (promote, failback, drill). */
export function activeOperation(store: Store): string | undefined { return store.get<string>("operation"); }

async function rollbackMirror(paths: Paths): Promise<boolean> {
  // A copy that was interrupted is not a copy: it is removed, never put in
  // place of the verified mirror (invariant 5).
  await rm(partialPrev(paths), { recursive: true, force: true });
  if (!existsSync(paths.mirrorPrev)) return false;
  await rm(paths.mirror, { recursive: true, force: true });
  await rename(paths.mirrorPrev, paths.mirror);
  return true;
}

async function finishSwaps(d: SyncDeps, pending: SwapPending): Promise<void> {
  for (const db of pending.databases) {
    // Idempotent: a database already swapped has no incoming copy left.
    if (await d.pg.exists(`${db}__incoming`)) await d.pg.swap(db);
    else await d.pg.recoverSwap(db);
  }
  await rm(d.paths.mirrorPrev, { recursive: true, force: true });
  d.store.set("verifiedCopy", pending.copy);
  d.store.unset("swapPending");
}

/** Put the box back into a consistent state after a crash. Safe to call at every start. */
export async function recover(d: SyncDeps): Promise<"clean" | "rolled-back" | "rolled-forward"> {
  const pending = d.store.get<SwapPending>("swapPending");
  if (pending) { await finishSwaps(d, pending); return "rolled-forward"; }
  let acted = await rollbackMirror(d.paths);
  const known = new Set([...(d.store.get<VerifiedCopy>("verifiedCopy")?.databases ?? []), ...(await d.pg.listDatabases())]);
  for (const db of known) {
    if ((await d.pg.recoverSwap(db)) !== "none") acted = true;
    if (await d.pg.exists(`${db}__incoming`)) { await d.pg.dropIncoming(db); acted = true; }
  }
  return acted ? "rolled-back" : "clean";
}

/** What a second download of the files that failed their seal showed. */
export interface SealRecheck {
  /** Right the second time: damaged on this box after the first download. The sync may go on. */
  repaired: string[];
  /** The same wrong bytes again: the copy the primary sent is damaged. */
  copyDamaged: string[];
  /** Wrong again, and differently: this box's disk or memory is changing data. */
  unstable: string[];
}

/**
 * Download each file that failed its seal once more and compare. A wrong
 * hash alone cannot say whether the primary sent bad bytes or this box
 * damaged good ones; a second download can, and the fix differs (a fresh
 * copy from the primary, or this box's hardware).
 */
export async function recheckSeal(d: SyncDeps, snapshotId: string, stagePath: string, mismatched: SealMismatch[]): Promise<SealRecheck> {
  const out: SealRecheck = { repaired: [], copyDamaged: [], unstable: [] };
  for (const m of mismatched) {
    const local = join(d.paths.mirror, stagePath, m.rel);
    // Removed first so the download writes the file afresh instead of
    // patching the damaged one. The hard-link copy keeps its own link.
    await rm(local, { force: true });
    await d.repo.restore(snapshotId, d.paths.mirror, { include: [join(stagePath, m.rel)] });
    const again = await sha256File(local, d.signal).catch((e: Error) => { if (d.signal?.aborted) throw e; return ""; });
    if (again === m.want) out.repaired.push(m.rel);
    else if (again === m.got) out.copyDamaged.push(m.rel);
    else out.unstable.push(m.rel);
  }
  return out;
}

const DISK_CHECK = `sudo dmesg | grep -iE "i/o error|ext4|xfs|mce|ecc" and sudo smartctl -H <disk>`;

/** The failure message for a recheck that could not repair every file, or undefined. */
export function recheckFailure(r: SealRecheck, snapshotId: string): string | undefined {
  if (r.unstable.length) {
    return `${r.unstable.join(", ")} came back different on each of two downloads of the same copy, and neither matched its seal. ` +
      `This box's disk or memory is changing data. Check it: ${DISK_CHECK}. ` +
      `Repair or replace the hardware before relying on this box as a standby, then click "Sync now". The previous verified copy is still in place, but it sits on the same disk.`;
  }
  if (r.copyDamaged.length) {
    return `${r.copyDamaged.join(", ")} in the copy the primary sent (${snapshotId}) does not match the seal the primary wrote for it. ` +
      `A second download gave the same bytes, so the copy itself is damaged, not this box. ` +
      `Most likely the file changed on the primary after it was sealed, or the primary's disk or memory damaged it. ` +
      `Fix: on the primary, open Standby and click "Send a copy now", or wait for tonight's copy; this box picks it up on its own. ` +
      `If the next copy fails the same way, check the primary's disk: ${DISK_CHECK}. The previous verified copy stays in place until then.`;
  }
  return undefined;
}

/** The caution kept with a sync that went on after a second download repaired its files. */
export function recheckCaution(r: SealRecheck): string | undefined {
  if (!r.repaired.length) return undefined;
  return `${r.repaired.join(", ")} was damaged on this box after it was downloaded; a second download matched the copy, so the sync went on. ` +
    `If this happens again, check this box's disk: ${DISK_CHECK}.`;
}

async function verifyFiles(d: SyncDeps, snapshotId: string): Promise<string[]> {
  const problems: string[] = [];
  let missing = 0, wrongSize = 0, files = 0;
  const checks: Promise<void>[] = [];
  await d.repo.walk(snapshotId, (e) => {
    if (e.type !== "file") return;
    files++;
    checks.push(stat(join(d.paths.mirror, e.path)).then(
      (st) => { if (st.size !== e.size) { wrongSize++; if (problems.length < 10) problems.push(`${e.path} is ${st.size} bytes, ${e.size} expected`); } },
      () => { missing++; if (problems.length < 10) problems.push(`${e.path} is missing`); },
    ));
  });
  await Promise.all(checks);
  if (files === 0) problems.push("the snapshot contains no files");
  if (missing + wrongSize > problems.length) problems.push(`…and ${missing + wrongSize - problems.length} more (${missing} missing, ${wrongSize} wrong size, of ${files} files)`);
  return problems;
}

/** The version this box last asked the host to move to. The host's answer never comes back here: the move restarts this service. */
interface VersionRequested { commit: string; at: string }
const VERSION_GRACE_MS = 2 * 60 * 60 * 1000;
const LAG = "This box could not move to the primary's appliance version";
const sameCommit = (a: string, b: string): boolean => !!a && !!b && (a.startsWith(b) || b.startsWith(a));

/** A caution when a requested version still is not the one running, long after it was asked for. */
function versionLag(d: SyncDeps, mine: string): string | undefined {
  const asked = d.store.get<VersionRequested>("versionRequested");
  if (!asked) return undefined;
  if (sameCommit(mine, asked.commit)) { d.store.unset("versionRequested"); return undefined; }
  if ((d.now ?? (() => new Date()))().getTime() - Date.parse(asked.at) < VERSION_GRACE_MS) return undefined;
  return `${LAG} (it needs ${asked.commit.slice(0, 7)} and runs ${mine.slice(0, 7) || "an unknown version"}). Practice drills wait until it does. ` +
    `See why: sudo tail -50 /opt/vibe/logs/standby-host.log and git -C /opt/vibe/appliance status. Then re-run: sudo bash /opt/vibe/appliance/bootstrap.sh`;
}

/** After the data is in place: prune the hosted repository and follow the primary's appliance version. Never fatal. */
async function followVersion(d: SyncDeps, owed: VersionPending): Promise<string[]> {
  const issues = [...owed.cautions];
  // A promote is waiting. Following the version rebuilds this very service;
  // it stays owed, and the next sync (if there is one) does it.
  if (d.signal?.aborted) return issues;
  try {
    if (d.pruneHosted) await d.pruneHosted([owed.snapshotId]);
  } catch (err) { issues.push(`could not prune the repository: ${(err as Error).message}`); }
  try {
    const mine = await d.appliance.version();
    const lag = versionLag(d, mine.applianceCommit);
    if (lag) issues.push(lag);
    if (mine.applianceCommit !== owed.applianceCommit) {
      // Keep the time of the FIRST request for this version: asking again
      // every night must not restart the clock versionLag() reads.
      const asked = d.store.get<VersionRequested>("versionRequested");
      if (asked?.commit !== owed.applianceCommit) d.store.set("versionRequested", { commit: owed.applianceCommit, at: (d.now ?? (() => new Date()))().toISOString() } satisfies VersionRequested);
    }
    if (mine.applianceCommit !== owed.applianceCommit || mine.enabledApps.join() !== owed.enabledApps.join()) {
      await d.appliance.mirrorVersion({ applianceCommit: owed.applianceCommit, enabledApps: owed.enabledApps, imageDigests: owed.imageDigests });
    }
  } catch (err) { issues.push(`could not follow the primary's version: ${(err as Error).message}`); }
  d.store.set("versionIssues", issues);
  d.store.unset("versionPending");
  return issues;
}

let running = false;

export async function runSync(d: SyncDeps): Promise<SyncOutcome> {
  const now = d.now ?? (() => new Date());
  if (d.store.role !== "standby") return { status: "skipped", reason: `this box is "${d.store.role}", not a standby` };
  const op = activeOperation(d.store);
  if (op) return { status: "skipped", reason: `a ${op} is in progress` };
  if (running) return { status: "skipped", reason: "a sync is already running" };
  running = true;

  const runId = d.store.startSyncRun();
  let step: SyncStep = "recover";
  let committed = false;
  const enter = async (s: SyncStep) => {
    if (!committed) d.signal?.throwIfAborted(); // past the swap decision it finishes
    step = s; d.store.setSyncStep(runId, s); await d.onStep?.(s);
  };
  let outcome: SyncOutcome;

  try {
    await enter("recover");
    await recover(d);

    await enter("select");
    const have = d.store.get<VerifiedCopy>("verifiedCopy");
    // Nothing sent yet is the normal state after pairing (the first upload
    // can take hours), not a failed sync. In direct mode the repository this
    // box hosts does not even exist until the primary's first copy starts.
    let latest: Awaited<ReturnType<Repository["listSnapshots"]>>[number] | undefined;
    try { latest = (await d.repo.listSnapshots())[0]; }
    catch (err) { if (have) throw err; d.store.set("waitingNote", (err as Error).message.split("\n")[0]); }
    if (!latest && have) throw new Error("the repository no longer holds any copy from the primary, although this box received one before. The previous verified copy is still in place here");
    if (!latest) {
      d.store.finishSyncRun(runId, { ok: true, snapshotId: "" });
      outcome = { status: "skipped", reason: "the primary has not sent a copy yet" };
      return outcome;
    }
    d.store.unset("waitingNote");
    if (have?.snapshotId === latest.id) {
      // The data is in place. The primary's images must stay here too, ready
      // for a drill or a promote: something on this box (an image clean-up)
      // may have removed them since. Checked twice a day, or sooner after a failure.
      const ready = d.store.get<ImagesReady>("imagesReady");
      if (!ready || ready.failed.length || (d.now ?? (() => new Date()))().getTime() - Date.parse(ready.at) > 12 * 3600e3) {
        await ensureImages(d, (await readManifest(d.repo, latest)).imageDigests);
      }
      // If an earlier run was cut short after the swap,
      // it still owes this snapshot the version step.
      const owed = d.store.get<VersionPending>("versionPending");
      let versionIssues: string[];
      if (owed?.snapshotId === latest.id) versionIssues = await followVersion(d, owed);
      else {
        versionIssues = (d.store.get<string[]>("versionIssues") ?? []).filter((x) => !x.startsWith(LAG));
        const lag = await d.appliance.version().then((v) => versionLag(d, v.applianceCommit), () => undefined);
        if (lag) versionIssues.push(lag);
        d.store.set("versionIssues", versionIssues);
      }
      d.store.finishSyncRun(runId, { ok: true, snapshotId: latest.id });
      outcome = { status: "ok", snapshotId: latest.id, changed: false, versionIssues };
      return outcome;
    }

    await enter("manifest");
    const manifest: SnapshotManifest = await readManifest(d.repo, latest);

    // Images first: slow, harmless, and a registry problem must not block the data.
    const versionIssues: string[] = [...(await ensureImages(d, manifest.imageDigests))];

    await enter("restore-files");
    if (existsSync(d.paths.mirror)) {
      // Made under another name and renamed when complete, so that recovery
      // can trust `mirror.prev` whenever it exists.
      await rm(partialPrev(d.paths), { recursive: true, force: true });
      await run("cp", ["-al", d.paths.mirror, partialPrev(d.paths)]);
      await rename(partialPrev(d.paths), d.paths.mirrorPrev);
    }
    await d.repo.restore(latest.id, d.paths.mirror);

    await enter("verify-files");
    const stage = join(d.paths.mirror, latest.stagePath);
    let seal = await checkSeal(stage, d.signal);
    if (seal.mismatched.length) {
      const recheck = await recheckSeal(d, latest.id, latest.stagePath, seal.mismatched);
      const failure = recheckFailure(recheck, latest.id);
      if (failure) {
        d.store.recordVerification(runId, { kind: "files", subject: "mirror", expected: "matches snapshot", actual: failure, ok: false });
        throw new Error(failure);
      }
      const caution = recheckCaution(recheck);
      if (caution) versionIssues.push(caution);
      seal = await checkSeal(stage, d.signal);
    }
    const fileProblems = [...seal.problems, ...(await verifyFiles(d, latest.id))];
    d.store.recordVerification(runId, { kind: "files", subject: "mirror", expected: "matches snapshot", actual: fileProblems.length ? fileProblems[0]! : "matches snapshot", ok: fileProblems.length === 0 });
    if (fileProblems.length) throw new Error(`restored files do not match the snapshot: ${fileProblems.join("; ")}`);

    await enter("restore-databases");
    // Problems the restore tools skipped past. Verification below covers
    // tables, rows, indexes and extensions; it does not cover roles, grants,
    // views, functions or triggers, so these are kept and shown, not dropped.
    const globalsNote = await d.pg.applyGlobals(join(stage, "globals.sql"));
    if (globalsNote) versionIssues.push(`roles and permissions were applied with errors: ${globalsNote}`);
    for (const db of manifest.databases) {
      const warn = await d.pg.restoreIncoming(db.name, join(stage, "db", `${db.name}.dump`), db.owner);
      if (warn) versionIssues.push(`the database ${db.name} was restored with warnings: ${warn.split("\n").filter((l) => /error/i.test(l))[0] ?? warn.split("\n")[0]}`);
    }

    await enter("verify-databases");
    const dbProblems: string[] = [];
    for (const db of manifest.databases) {
      const diffs = await d.pg.verifyIncoming(db.name, db);
      d.store.recordVerification(runId, { kind: "database", subject: db.name, expected: `${db.tables} tables`, actual: diffs.length ? diffs[0]! : `${db.tables} tables, rows match`, ok: diffs.length === 0 });
      dbProblems.push(...diffs);
    }
    if (dbProblems.length) throw new Error(`restored databases do not match the snapshot: ${dbProblems.slice(0, 10).join("; ")}`);

    await enter("swap");
    const copy: VerifiedCopy = {
      snapshotId: latest.id, createdAt: manifest.createdAt, verifiedAt: now().toISOString(),
      applianceCommit: manifest.applianceCommit, enabledApps: manifest.enabledApps, databases: manifest.databases.map((x) => x.name),
    };
    const pending: SwapPending = { snapshotId: latest.id, databases: copy.databases, copy };
    // Recorded with the swap decision: if this run stops after the swap, the
    // next one still follows the primary's version for this snapshot.
    const owed: VersionPending = { snapshotId: latest.id, applianceCommit: manifest.applianceCommit, enabledApps: manifest.enabledApps, imageDigests: manifest.imageDigests, cautions: versionIssues };
    d.store.set("versionPending", owed);
    d.store.set("swapPending", pending);
    committed = true; // from here a crash rolls forward, never back

    await enter("commit");
    await finishSwaps(d, pending);
    d.store.finishSyncRun(runId, { ok: true, snapshotId: latest.id });

    await enter("mirror-version");
    outcome = { status: "ok", snapshotId: latest.id, changed: true, versionIssues: await followVersion(d, owed) };
    return outcome;
  } catch (err) {
    const error = (err as Error).message;
    // Before the swap decision this rolls back to the previous good copy; after
    // it, it rolls forward and finishes the swaps. Either way the box ends on
    // one night's data. If recovery itself fails (database down), the next
    // start, the next sync and Promote all run it again before anything else.
    await recover(d).catch(() => { /* retried at next start */ });
    d.store.finishSyncRun(runId, { ok: false, error });
    outcome = { status: "failed", step, error };
    return outcome;
  } finally {
    running = false;
    d.store.audit("sync", "schedule", outcome!.status !== "failed", outcome!);
    if (d.report) await d.report(outcome!).catch(() => { /* primary unreachable; it will notice the silence */ });
  }
}
