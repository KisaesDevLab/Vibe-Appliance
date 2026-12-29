// Bringing the old box back, and moving on purpose.
//
// Rejoin: a box that was replaced (or any box an admin wants to turn into a
//   standby) first sets its current data aside in a read-only archive, then
//   becomes unpaired and ready to be paired as a standby. Its data is then
//   overwritten by the first sync. Whole-box replacement, never a merge.
// Planned switchover: started on the primary. It stops its apps and tunnel,
//   takes a final copy and announces it. The admin then promotes the standby,
//   which is allowed because it holds that exact copy. No work is lost,
//   because nothing was written after the final copy.
import { readdir, readFile, rm } from "node:fs/promises";
import { join } from "node:path";
import type { ApplianceControl } from "../contracts/appliance.ts";
import { highest, type Lease } from "../link/lease.ts";
import type { Link } from "../link/link.ts";
import type { Store } from "../overlay/store.ts";
import type { RoleConflict } from "../status.ts";
import { clearPairing } from "../pairing/state.ts";

export const REJOIN_PHRASE = "REPLACE THIS BOX";
export const SKIP_ARCHIVE_PHRASE = "SKIP ARCHIVE";

export interface RejoinDeps { store: Store; appliance: ApplianceControl; onChange?: () => Promise<void>; now?: () => Date }

export async function prepareRejoin(d: RejoinDeps, opts: { confirm: string; skipArchive?: string; actor: string }): Promise<{ archived: boolean }> {
  if (opts.confirm !== REJOIN_PHRASE) throw new Error(`Type ${REJOIN_PHRASE} to confirm that this box's data will be replaced.`);
  const skip = opts.skipArchive === SKIP_ARCHIVE_PHRASE;
  if (opts.skipArchive && !skip) throw new Error(`To skip the archive, type ${SKIP_ARCHIVE_PHRASE}.`);
  // A planned switchover that the other box completed leaves this box
  // stopped with "switchover" still recorded; rejoining is its natural next
  // step, so that one operation does not block it.
  const op = d.store.get<string>("operation");
  if (op && op !== "switchover") throw new Error("Another operation is in progress on this box.");
  // Was this box serving the firm when the admin clicked Rejoin? If so and
  // the preparation fails, it must go back to serving.
  const wasLive = d.store.role === "primary" && op !== "switchover";
  d.store.set("operation", "rejoin");
  let roleChanged = false;
  try {
    // Stop first so the archive is of data that is no longer changing.
    await d.appliance.stopTunnel().catch(() => {});
    await d.appliance.stopApps();
    if (!skip) await d.appliance.archive(changedSince(d.store));
    await d.appliance.setStandbyMode(true);
    clearPairing(d.store);
    for (const k of ["leases", "verifiedCopy", "versionIssues", "peerReport", "roleConflict", "replacedBy", "switchover", "lastCapture"]) d.store.unset(k);
    d.store.setRole("unpaired", opts.actor, "rejoin as standby");
    roleChanged = true;
    d.store.set("rejoining", { at: (d.now ?? (() => new Date()))().toISOString(), archived: !skip });
    d.store.audit("rejoin-prepare", opts.actor, true, { archived: !skip });
    await d.onChange?.();
    return { archived: !skip };
  } catch (err) {
    // Nothing has been replaced yet. If this box was live, put the firm back
    // on it: the apps and tunnel were stopped only to take a settled archive.
    let restarted = false;
    if (wasLive && !roleChanged) {
      await d.appliance.setStandbyMode(false).catch(() => {});
      await d.appliance.startApps().then(() => { restarted = true; }, () => {});
      await d.appliance.startTunnel().catch(() => { /* no tunnel in this deployment mode */ });
    }
    d.store.audit("rejoin-prepare", opts.actor, false, { error: (err as Error).message, appsRestarted: restarted });
    const e = err as Error;
    if (wasLive && !roleChanged) e.message += restarted ? " This box's apps have been started again; nothing was changed." : " This box's apps could NOT be started again automatically. Start them from the console's Apps page, or run: sudo bash /opt/vibe/appliance/bootstrap.sh";
    throw e;
  } finally {
    // Leave a completed switchover's marker alone if we never got going.
    if (op === "switchover" && !roleChanged) d.store.set("operation", "switchover"); else { d.store.unset("operation"); d.store.unset("switchover"); }
  }
}

/**
 * Work entered here after this time is not on the live box. Best: the time
 * of the copy the other box went live with (in its role record). Else this
 * box's own last nightly copy: the other box may have gone live with an
 * older one, so the list can miss a little, and says so.
 */
function changedSince(store: Store): { changedSince?: string; source?: "copy" | "capture" } {
  const copyAt = store.get<Lease>("replacedBy")?.dataAt ?? store.get<RoleConflict>("roleConflict")?.dataAt;
  if (typeof copyAt === "string") return { changedSince: copyAt, source: "copy" };
  const last = store.get<{ at?: string; ok?: boolean }>("lastCapture");
  if (last?.ok && typeof last.at === "string") return { changedSince: last.at, source: "capture" };
  return {};
}

/** What an archive lists as entered on this box after the last copy (from the host's CHANGES.json). */
export interface ArchiveChanges {
  since: string;
  source: "copy" | "capture" | null;
  databases: { db: string; tables: { table: string; column: string; rows: number; newest: string | null }[] }[];
  files: { app: string; count: number; paths: string[] }[];
}

export interface ArchiveInfo { name: string; expiresAt: string; changes?: ArchiveChanges | null }

/** Archives kept on this box, with the date each will be removed. */
export async function listArchives(archiveDir: string, keepDays: number): Promise<ArchiveInfo[]> {
  let names: string[];
  try { names = (await readdir(archiveDir, { withFileTypes: true })).filter((e) => e.isDirectory()).map((e) => e.name); } catch { return []; }
  const out: ArchiveInfo[] = [];
  for (const name of names.sort()) {
    const m = /^(\d{4})(\d{2})(\d{2})-(\d{2})(\d{2})(\d{2})$/.exec(name);
    if (!m) continue;
    const at = Date.UTC(+m[1]!, +m[2]! - 1, +m[3]!, +m[4]!, +m[5]!, +m[6]!);
    const changes = await readFile(join(archiveDir, name, "CHANGES.json"), "utf8").then((t) => JSON.parse(t) as ArchiveChanges, () => null);
    out.push({ name, expiresAt: new Date(at + keepDays * 86_400_000).toISOString(), changes });
  }
  return out;
}

/** Remove archives past their date. The archive is read-only on disk, so permissions are opened first. */
export async function expireArchives(archiveDir: string, keepDays: number, now: Date = new Date()): Promise<string[]> {
  const removed: string[] = [];
  for (const a of await listArchives(archiveDir, keepDays)) {
    if (Date.parse(a.expiresAt) > now.getTime()) continue;
    await removeArchive(archiveDir, a.name);
    removed.push(a.name);
  }
  return removed;
}

export async function removeArchive(archiveDir: string, name: string): Promise<void> {
  if (!/^\d{8}-\d{6}$/.test(name)) throw new Error("not an archive name");
  const { run } = await import("../util/run.ts");
  await run("chmod", ["-R", "u+w", join(archiveDir, name)]).catch(() => {});
  await rm(join(archiveDir, name), { recursive: true, force: true });
}

// ---- planned switchover (primary side) ------------------------------------

export const SWITCHOVER_PHRASE = "SWITCH OVER";

export interface SwitchoverDeps {
  store: Store;
  appliance: ApplianceControl;
  /** Take a capture now and return its snapshot ID. */
  capture: () => Promise<string>;
  /** Tell the standby which snapshot is the final one (peer notice or heartbeat object). */
  announce: (snapshotId: string | null) => Promise<void>;
  /** Where the role lease is read, to see whether the other box was promoted meanwhile. */
  link?: Link;
  now?: () => Date;
}

export class SwitchoverCancelError extends Error {
  code: string;
  constructor(code: string, message: string) { super(message); this.code = code; }
}

/** Primary: stop taking writes, take the final copy, announce it. The admin then promotes the standby. */
export async function startSwitchover(d: SwitchoverDeps, opts: { confirm: string; actor: string }): Promise<{ snapshotId: string }> {
  if (opts.confirm !== SWITCHOVER_PHRASE) throw new Error(`Type ${SWITCHOVER_PHRASE} to confirm. Your apps will be offline until the other box is promoted.`);
  if (d.store.role !== "primary") throw new Error("A planned switchover starts on the primary.");
  if (d.store.get<string>("operation")) throw new Error("Another operation is in progress on this box.");
  d.store.set("operation", "switchover");
  try {
    await d.appliance.stopTunnel().catch(() => {});
    await d.appliance.stopApps();
    const snapshotId = await d.capture();
    await d.announce(snapshotId);
    d.store.set("switchover", { snapshotId, at: (d.now ?? (() => new Date()))().toISOString() });
    d.store.audit("switchover-start", opts.actor, true, { snapshotId });
    return { snapshotId };
  } catch (err) {
    // Nothing has moved yet: put the firm back on this box and report.
    await d.appliance.startApps().catch(() => {});
    await d.appliance.startTunnel().catch(() => {});
    d.store.unset("operation");
    d.store.audit("switchover-start", opts.actor, false, { error: (err as Error).message });
    throw err;
  }
}

/** Primary: call the switchover off and bring the apps back here. Only before the standby is promoted. */
export async function cancelSwitchover(d: SwitchoverDeps, actor: string, opts: { force?: boolean } = {}): Promise<void> {
  if (d.store.get<string>("operation") !== "switchover") throw new Error("No planned switchover is in progress.");
  // Has the other box been promoted since? Then this box is no longer the
  // live one, and starting its apps would make two live copies.
  if (d.link) {
    const { leases, unreachable } = await d.link.readLeases();
    const top = highest(leases);
    if (top && top.holderNodeId !== d.store.nodeId) {
      throw new SwitchoverCancelError("promoted", "The other box has already been promoted and is the live one now. The apps cannot be brought back here. Choose “Rejoin as standby” on this box instead.");
    }
    if (unreachable.length && !opts.force) {
      throw new SwitchoverCancelError("cannot-check", `This box could not check whether the other box has been promoted (${unreachable.join(", ")} did not answer). Look at the other box's Standby page first. If it still says it is the standby, you can bring the apps back here.`);
    }
  }
  // Withdrawing the announcement is best effort when forced: the standby
  // may be the thing that is down.
  if (opts.force) await d.announce(null).catch(() => {}); else await d.announce(null);
  // Before the apps start, not after: starting them can take minutes, and the
  // standby reads this to decide that it may take over without a warning.
  d.store.unset("switchover");
  await d.appliance.startApps();
  await d.appliance.startTunnel().catch(() => {});
  d.store.unset("operation");
  d.store.audit("switchover-cancel", actor, true, { forced: !!opts.force });
}
