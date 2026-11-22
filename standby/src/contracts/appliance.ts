// The appliance-control contract. Vibe-Appliance has no host agent; the real
// implementation (later phases) calls new token-authenticated console routes
// and queues new host-runner actions. vibe-standby never holds a Docker socket.

export interface ServiceState {
  /** Compose service / app slug, e.g. "vibe-tb". */
  name: string;
  kind: "app" | "tunnel" | "redis" | "core";
  running: boolean;
  /** Image digest currently in use, if known. */
  digest: string | null;
}

export interface AppHealth {
  name: string;
  healthy: boolean;
  detail: string;
}

export interface ApplianceVersion {
  /** Commit the appliance tree was built from (RELEASE.commit, or git HEAD on a developer box). */
  applianceCommit: string;
  /**
   * Release version (e.g. "0.5.0") when the tree was installed from the
   * release channel. Absent on a git checkout and on boxes older than the
   * release channel, so a mixed pair still follows by commit.
   */
  applianceVersion?: string;
  enabledApps: string[];
  imageDigests: Record<string, string>;
}

export interface ApplianceControl {
  /** Standby mode blocks app, Redis and tunnel autostart at boot (invariant 1). */
  getStandbyMode(): Promise<boolean>;
  setStandbyMode(on: boolean): Promise<void>;

  listServices(): Promise<ServiceState[]>;
  version(): Promise<ApplianceVersion>;

  stopApps(): Promise<void>;
  /** Refused while standby mode is on. */
  startApps(): Promise<void>;
  appHealth(): Promise<AppHealth[]>;

  stopTunnel(): Promise<void>;
  /** Refused while standby mode is on. Uses the tunnel token in the placed settings. */
  startTunnel(): Promise<void>;

  /** Pull every image by digest. Returns the references that could not be pulled. */
  pullImages(digests: Record<string, string>): Promise<{ failed: string[] }>;
  /** Move to the given appliance release (by version) or commit, rebuild the console, set the enabled apps. */
  mirrorVersion(v: ApplianceVersion): Promise<void>;
  /**
   * Promote: put the verified mirror into /opt/vibe and bring the box up as
   * a primary (apps re-enabled, env re-rendered for this host, Redis empty).
   * `snapshotId` is recorded as the copy being placed.
   */
  place(snapshotId: string): Promise<PlaceReport>;
  /**
   * Rejoin: set this box's current data aside, read-only, before it is
   * overwritten. With `changedSince`, the archive also lists what was
   * entered here after that time (CHANGES.json / CHANGES.txt).
   */
  archive(opts?: ArchiveRequest): Promise<void>;
  /** A new standby: remove this box's OWN Cloudflare tunnel and its DNS records. Refused unless the box is in standby mode. */
  removeOwnTunnel(): Promise<void>;
  /** After a reboot: start the app, Redis and tunnel containers the host held back until the role record was read. */
  releaseBootHold(): Promise<void>;

  /**
   * Practice drill: start the primary's apps from the verified copy in an
   * isolated, throwaway project (no way out, no tunnel), check them, and
   * remove it all. The verified copy is not written to. Resolves with the
   * host's report, also when the drill itself failed.
   */
  runDrill(req: DrillRequest, signal?: AbortSignal): Promise<DrillReport>;
  /** Remove every trace of a drill. Safe at any time. */
  cleanDrill(): Promise<void>;
  /** Ask a running drill to stop at its next check (a promote is starting). */
  cancelDrill(): Promise<void>;
}

export interface ArchiveRequest {
  /** When the copy the other box went live with was taken. */
  changedSince?: string;
  /** copy: exactly that copy (from the role record); capture: this box's last nightly copy (the other box may have used an older one). */
  source?: "copy" | "capture";
}

/** Single sign-on after a promote: moved to this box's address, or not. */
export interface SignInMove {
  /** unchanged: same address (the firm's own web addresses); rebased: moved; failed: still names the old box. */
  status: "unchanged" | "rebased" | "failed";
  from: string;
  to: string;
  error?: string;
}

export interface PlaceReport {
  /** null: Vibe Auth is not used. */
  signIn: SignInMove | null;
}

export interface DrillRequest {
  snapshotId: string;
  /** Where the copy's database dumps are, as captured (same absolute path on both boxes). */
  stagePath: string;
  /**
   * Hands-on drill: after the checks, leave the drill running for this long,
   * open at drill names (hod-<name>) through a Cloudflare tunnel of its own;
   * drill-clean removes the tunnel and the names.
   */
  handsOn?: { minutes: number };
  /**
   * Test only these apps (plus the enabled apps they need, such as the sign-in
   * app), with only their databases restored. Absent: every enabled app.
   */
  apps?: string[];
}

export interface HandsOnOpen {
  until: string;
  /** The drill names it answers (hod-<name>), on the internet until it ends. */
  hosts: string[];
  /** Open to anyone with the link (only the apps' own sign-in protects it). */
  public?: boolean;
  /** The primary's names that got no drill name, each with the reason. */
  skipped?: { host: string; reason: string }[];
  /** Live names still in the drill's settings after renaming. */
  leftovers?: string[];
  /** A problem moving sign-in through Vibe Auth to the drill names, or null. */
  signIn?: string | null;
  /** Older hands-on drills (hosts file): who was let in, and this box's address. */
  allow?: string[];
  address?: string;
}

export interface DrillAppResult {
  slug: string;
  ok: boolean;
  secondsToReady: number | null;
  /** HTTP status of the health check and of the sign-in page, as the probe saw them. */
  health: string | null;
  signIn: string | null;
  /**
   * Single sign-on, for an app registered with Vibe Auth: ok (the app handed
   * a sign-in to Vibe Auth's copy and it was accepted), failed, or not
   * checked (switched off for the app, or the answer could not be read).
   * null/absent: the app does not use Vibe Auth.
   */
  sso?: "ok" | "failed" | "not checked" | null;
  detail: string;
}

export interface DrillReport {
  snapshotId: string;
  startedAt: string | null;
  finishedAt: string;
  ok: boolean;
  apps: DrillAppResult[];
  /** Apps the drill would not start, and why (for example a host mount it could not isolate). */
  skipped: { slug: string; reason: string }[];
  databasesRestored?: number;
  restoreWarnings?: string[];
  isolation?: { outsideReachable: Record<string, boolean>; tunnelRunning: boolean; ok: boolean };
  /** Present when a hands-on drill was opened: it is still running. */
  handsOn?: HandsOnOpen;
  error: string | null;
  fix?: string;
}

export class StandbyModeError extends Error {
  constructor(op: string) { super(`"${op}" refused: this box is in standby mode`); }
}
