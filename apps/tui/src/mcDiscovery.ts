// @effect-diagnostics nodeBuiltinImport:off - the Bun entry reads the MC's files before any Effect runtime exists.
/**
 * How the terminal client finds a HAL-C2 MC.
 *
 * Local: the MC writes `<state>/server-runtime.json` while it serves
 * (`apps/server-ex/lib/hal_c2/runtime_record.ex`) and keeps its access token in
 * `<data>/access-token`. Anyone who can read that file already owns the MC, so
 * the client uses the token as its bearer.
 *
 * Remote: `--url <pairing link>` exchanges the link's one-time token for a
 * bearer session labelled "HAL-C2 TUI" and saves it under HAL-C2's data dir,
 * keyed by the environment's origin. An MC does not let a session revoke
 * itself and a link works once, so the session is kept for later launches
 * (`--url <origin>`) until the environment revokes it. The running client pairs
 * and comes back through the same functions (`environments.ts`).
 *
 * Every failure is a {@link LaunchError} whose message is shown as is.
 */
import * as NodeFS from "node:fs";
import * as NodePath from "node:path";

import {
  bootstrapRemoteBearerSession,
  fetchRemoteSessionState,
} from "@hal-c2/client-runtime/authorization";
import { orchestrationProtocolCompatibilityError } from "@hal-c2/client-runtime/connection";
import { fetchRemoteEnvironmentDescriptor } from "@hal-c2/client-runtime/environment";
import { remoteHttpClientLayer } from "@hal-c2/client-runtime/rpc";
import type {
  EnvironmentMachineKind,
  ExecutionEnvironmentDescriptor,
  ServerDirectEndpoint,
} from "@hal-c2/contracts";
import { resolveRemotePairingTarget } from "@hal-c2/shared/remote";
import {
  absoluteEnvPath,
  HAL_C2_DEV_APP_DIR,
  isLegacyHome,
  resolveHalC2Dirs,
  type HalC2DirsEnvironment,
} from "@hal-c2/shared/xdgDirs";
import * as Effect from "effect/Effect";
import type { HttpClient } from "effect/unstable/http";

import { type LearnedRoute, lentRoute, type McAddress, onTailnet, routeRank } from "./routes.ts";

/** The label a paired session carries in the environment's client list. */
export const TUI_CLIENT_LABEL = "HAL-C2 TUI";
const MC_DIR = "elixir";
const START_HINT = "Start one with `mise run mc` first.";

export class LaunchError extends Error {}

/**
 * Why an environment cannot be used. `unreachable`: nothing answered, or an MC that is
 * still starting did;
 * `untrusted`: something answered but its secure connection failed; `spent`: the
 * link or code was refused; `revoked`: it no longer accepts the saved session;
 * `unpaired`: there is no session for it; `mismatched`: it says it is an
 * environment other than the one the user is pairing with.
 */
export type EnvironmentProblem =
  | "notALink"
  | "unreachable"
  | "untrusted"
  | "notHalC2"
  | "incompatible"
  | "refused"
  | "spent"
  | "revoked"
  | "unpaired"
  | "mismatched";

/** A failure to reach or pair with an environment. Its message never holds what the user entered. */
export class EnvironmentError extends LaunchError {
  readonly problem: EnvironmentProblem;
  /** The environment that answered, when it is `incompatible`. */
  readonly environmentId: string | undefined;
  constructor(problem: EnvironmentProblem, message: string, environmentId?: string) {
    super(message);
    this.problem = problem;
    this.environmentId = environmentId;
  }
}

/** An MC the client can connect to: where it is and who the client is there. */
export interface McTarget extends McAddress {
  /** The paired address whose session this is, when `origin` is one its environment reported. */
  readonly lentBy?: string | undefined;
  readonly environmentId: string;
  readonly label: string;
  readonly orchestrationProtocolVersion: number | undefined;
  /** The hardware it runs on and that machine's id, when it says. */
  readonly machine: EnvironmentMachineKind | undefined;
  readonly machineId: string | undefined;
  /** Signed in with the access token in this machine's files, not a paired session. */
  readonly local: boolean;
}

export interface LaunchArgs {
  readonly url?: string;
  readonly baseDir?: string;
  /** The development profile, `hal-c2-dev`: where a main checkout's `mise run mc` lives. */
  readonly dev?: boolean;
}

/** `[--url <pairing link or origin>] [--base-dir <root>] [--dev]`, `--flag=value` too. */
export function parseLaunchArgs(argv: ReadonlyArray<string>): LaunchArgs {
  const args: { url?: string; baseDir?: string; dev?: boolean } = {};
  for (let index = 0; index < argv.length; index++) {
    const arg = argv[index]!;
    if (arg === "--dev") {
      args.dev = true;
      continue;
    }
    const [flag, inline] = arg.startsWith("--") ? splitOnce(arg, "=") : [arg, undefined];
    if (flag !== "--url" && flag !== "--base-dir") {
      throw new LaunchError(
        `Unknown argument ${arg}. Usage: hal-c2-tui [--url <pairing link>] [--base-dir <dir>] [--dev]`,
      );
    }
    const value = inline ?? argv[++index];
    if (value === undefined || value.trim() === "") {
      throw new LaunchError(`${flag} needs a value.`);
    }
    if (flag === "--url") args.url = value.trim();
    else args.baseDir = NodePath.resolve(value.trim());
  }
  return args;
}

function splitOnce(value: string, separator: string): [string, string | undefined] {
  const at = value.indexOf(separator);
  return at < 0 ? [value, undefined] : [value.slice(0, at), value.slice(at + 1)];
}

export interface DirsInput {
  readonly baseDir?: string | undefined;
  readonly dev?: boolean | undefined;
  readonly env: HalC2DirsEnvironment & Readonly<Record<string, string | undefined>>;
  readonly homeDir: string;
  readonly platform: NodeJS.Platform;
}

/**
 * The MC's state and data dirs, as `HalC2.Paths` lays them out: a root
 * (`--base-dir`, `HAL_C2_HOME`) or the XDG dirs (the `hal-c2-dev` profile with
 * `--dev`) with an `elixir` level, or `HAL_C2_MC_HOME` holding `state` and
 * `data` directly.
 */
export function resolveMcDirs(input: DirsInput): { state: string; data: string } {
  const path = input.platform === "win32" ? NodePath.win32 : NodePath.posix;
  const mcHome = absoluteEnvPath(input.env.HAL_C2_MC_HOME, input.platform);
  if (input.baseDir === undefined && mcHome !== undefined && !isLegacyHome(mcHome, input)) {
    return { state: path.join(mcHome, "state"), data: path.join(mcHome, "data") };
  }
  const dirs = halC2Dirs(input);
  return { state: path.join(dirs.state, MC_DIR), data: path.join(dirs.data, MC_DIR) };
}

/** Where paired sessions are saved: HAL-C2's (not the MC's) data dir. */
export function credentialsPath(input: DirsInput): string {
  return NodePath.join(halC2Dirs(input).data, "tui", "credentials.json");
}

const halC2Dirs = (input: DirsInput) =>
  resolveHalC2Dirs({
    ...input,
    root: input.baseDir,
    profile: input.dev ? HAL_C2_DEV_APP_DIR : undefined,
  });

/** `kill(pid, 0)`: EPERM still means the process exists. */
export function isProcessAlive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return (error as NodeJS.ErrnoException).code === "EPERM";
  }
}

export interface Io {
  readonly fetch?: typeof globalThis.fetch;
  /** How long one address gets to answer. */
  readonly timeoutMs?: number;
}

const ANSWER_TIMEOUT_MS = 10_000;

/** Runs a client-runtime HTTP call; a failure rejects with the call's own error. */
const runHttp = <A, E>(effect: Effect.Effect<A, E, HttpClient.HttpClient>, io: Io): Promise<A> =>
  Effect.runPromise(
    effect.pipe(Effect.provide(remoteHttpClientLayer(io.fetch ?? globalThis.fetch))),
  );

const tagOf = (error: unknown) => (error as { _tag?: unknown } | null)?._tag;

/** The code Bun gave the failed connection (`ECONNREFUSED`), under the wrappers of the HTTP client. */
function connectionCode(error: unknown): string | null {
  let at = error as { code?: unknown; cause?: unknown; reason?: unknown } | null | undefined;
  for (let depth = 0; at && typeof at === "object" && depth < 8; depth++) {
    if (typeof at.code === "string") return at.code;
    at = (at.cause ?? at.reason) as typeof at;
  }
  return null;
}

// What a connection fails with when no MC is behind the address, and how that
// reads. EPROTO and ECONNRESET are what HTTPS meets at a server that only speaks
// HTTP; Bun 1.4 calls that UNKNOWN_CERTIFICATE_VERIFICATION_ERROR, though no
// certificate was ever read (one it reads and does not trust has a name of its own).
// Any other code (a certificate's, above all) means something did answer.
const NO_ANSWER: Readonly<Record<string, string>> = {
  ECONNREFUSED: "nothing is listening there",
  ConnectionRefused: "nothing is listening there",
  ECONNRESET: "it closed the connection",
  EPROTO: "it does not speak HTTPS",
  UNKNOWN_CERTIFICATE_VERIFICATION_ERROR: "it does not speak HTTPS",
  ENOTFOUND: "no machine has that name",
  EAI_AGAIN: "its name could not be looked up",
  ETIMEDOUT: "it did not answer in time",
  EHOSTUNREACH: "there is no route to it",
  ENETUNREACH: "there is no route to it",
};

/** An MC says 503 for as long as it prepares its data after an update. */
const isStarting = (error: unknown) =>
  tagOf(error) === "RemoteEnvironmentAuthUndeclaredStatusError" &&
  (error as { status?: unknown }).status === 503;

/** Turns a failed call into what the user is told; `answered` words a reply that is not the wanted one. */
function asEnvironmentError(
  origin: string,
  error: unknown,
  answered: () => EnvironmentError,
): EnvironmentError {
  if (error instanceof EnvironmentError) return error;
  const tag = tagOf(error);
  const unreachable = (why: string) =>
    new EnvironmentError("unreachable", `The HAL-C2 MC at ${origin} could not be reached: ${why}.`);
  if (tag === "RemoteEnvironmentAuthTimeoutError") return unreachable(NO_ANSWER.ETIMEDOUT!);
  if (isStarting(error)) return unreachable("it is still starting. Try again in a moment");
  if (tag === "RemoteEnvironmentAuthUndeclaredStatusError") {
    const { status } = error as { status: number };
    if (status >= 300 && status < 400) {
      return new EnvironmentError(
        "notHalC2",
        `${origin} redirects to another address, and pairing codes and sessions are not sent on. Pair with a link to the final address.`,
      );
    }
  }
  if (tag !== "RemoteEnvironmentAuthFetchError") return answered();
  const code = connectionCode(error);
  if (code !== null && code in NO_ANSWER) return unreachable(NO_ANSWER[code]!);
  return new EnvironmentError(
    "untrusted",
    `The connection to ${origin} failed${code === null ? "" : ` (${code})`}. If its certificate is not trusted here, use the address it was issued for.`,
  );
}

const mcTarget = (
  origin: string,
  bearerToken: string,
  descriptor: ExecutionEnvironmentDescriptor,
): McTarget => ({
  origin,
  bearerToken,
  environmentId: descriptor.environmentId,
  label: descriptor.label,
  orchestrationProtocolVersion: descriptor.orchestrationProtocolVersion,
  machine: descriptor.platform.machine,
  machineId: descriptor.platform.machineId,
  local: false,
});

/** What the MC at `origin` says of itself; rejects when it does not answer. */
export const describeMc = (origin: string, io: Io = {}) =>
  runHttp(
    fetchRemoteEnvironmentDescriptor({
      httpBaseUrl: origin,
      timeoutMs: io.timeoutMs ?? ANSWER_TIMEOUT_MS,
    }),
    io,
  );

/**
 * The MC among `origins`, by its descriptor, not signed in yet. Only an origin
 * that does not answer at all passes the question on to the next: an answer of
 * any kind stands, and so does a certificate this machine does not trust.
 */
export async function findMc(origins: ReadonlyArray<string>, io: Io): Promise<McTarget> {
  let failure: EnvironmentError | undefined;
  for (const origin of origins) {
    try {
      const descriptor = await describeMc(origin, io);
      const blocked = orchestrationProtocolCompatibilityError(descriptor);
      if (blocked) {
        throw new EnvironmentError("incompatible", blocked.detail, descriptor.environmentId);
      }
      return mcTarget(origin, "", descriptor);
    } catch (error) {
      failure = asEnvironmentError(
        origin,
        error,
        () => new EnvironmentError("notHalC2", `${origin} answered, but not as a HAL-C2 MC.`),
      );
      if (failure.problem !== "unreachable" || isStarting(error)) throw failure;
    }
  }
  throw failure!;
}

export interface RuntimeRecord {
  readonly pid: number;
  readonly origin: string;
}

const runtimeRecordPath = (dirs: { state: string }) =>
  NodePath.join(dirs.state, "server-runtime.json");

/** What the MC of these dirs wrote about itself while it serves; null for none. */
export function readRuntimeRecord(dirs: { state: string }): RuntimeRecord | null {
  let text: string;
  try {
    text = NodeFS.readFileSync(runtimeRecordPath(dirs), "utf8");
  } catch {
    return null;
  }
  try {
    const record = JSON.parse(text) as Partial<RuntimeRecord>;
    if (typeof record.pid === "number" && typeof record.origin === "string") {
      return { pid: record.pid, origin: record.origin.replace(/\/+$/, "") };
    }
  } catch {
    // A torn or foreign file reads as no record.
  }
  return null;
}

/** The MC running on this machine, signed in with its access token. */
export async function findLocalMc(
  input: {
    readonly dirs: { state: string; data: string };
    readonly isAlive?: (pid: number) => boolean;
  } & Io,
): Promise<McTarget> {
  const record = readRuntimeRecord(input.dirs);
  if (!record) {
    throw new EnvironmentError(
      "unreachable",
      `No running HAL-C2 MC was found. ${START_HINT}\n(looked for ${runtimeRecordPath(input.dirs)})`,
    );
  }
  if (!(input.isAlive ?? isProcessAlive)(record.pid)) {
    throw new EnvironmentError(
      "unreachable",
      `The recorded HAL-C2 MC (pid ${record.pid}) is no longer running. ${START_HINT}`,
    );
  }
  const mc = await findMc([record.origin], input);
  const tokenPath = NodePath.join(input.dirs.data, "access-token");
  let token = "";
  try {
    token = NodeFS.readFileSync(tokenPath, "utf8").trim();
  } catch {
    // Reported below.
  }
  if (!token) {
    throw new LaunchError(`The HAL-C2 MC at ${record.origin} has no access token at ${tokenPath}.`);
  }
  return { ...mc, bearerToken: token, local: true };
}

/** A paired session and what its environment last said about itself. */
export interface SavedSession {
  readonly bearerToken: string;
  readonly pairedAt: string;
  // Absent in sessions saved by a terminal client that did not keep them.
  readonly environmentId?: string | undefined;
  readonly label?: string | undefined;
  readonly machine?: EnvironmentMachineKind | undefined;
  readonly machineId?: string | undefined;
  /** Where else its environment said it is, of the addresses this session may be used at. */
  readonly learned?: ReadonlyArray<LearnedRoute> | undefined;
}

interface SavedSessions {
  readonly version: 1;
  readonly sessions: Readonly<Record<string, SavedSession>>;
}

/** The paired sessions by origin. */
export function readSavedSessions(path: string): SavedSessions["sessions"] {
  try {
    const saved = JSON.parse(NodeFS.readFileSync(path, "utf8")) as SavedSessions;
    if (saved.version === 1 && typeof saved.sessions === "object" && saved.sessions !== null) {
      return saved.sessions;
    }
  } catch {
    // Missing or unreadable: nothing saved.
  }
  return {};
}

const savedOrigins = (path: string) => (environmentId: string) =>
  Object.entries(readSavedSessions(path)).flatMap(([origin, session]) =>
    session.environmentId === environmentId ? [origin] : [],
  );

function writeSavedSessions(path: string, sessions: SavedSessions["sessions"]): void {
  const saved: SavedSessions = { version: 1, sessions };
  const temp = `${path}.${process.pid}.tmp`;
  NodeFS.writeFileSync(temp, `${JSON.stringify(saved, null, 2)}\n`, { mode: 0o600 });
  NodeFS.renameSync(temp, path);
}

const LOCK_WAIT_MS = 10;
const LOCK_DEAD_MS = 1_000;

/** Which lock stands there, as each client makes its own; null for none. */
function standingLock(lock: string): string | null {
  const stat = NodeFS.statSync(lock, { throwIfNoEntry: false });
  return stat ? `${stat.ino}:${stat.mtimeMs}` : null;
}

/** Takes the lock, once it is free or the client that holds it has died with it. */
function takeLock(lock: string): void {
  let standing: string | null = null;
  let since = 0;
  for (;;) {
    try {
      NodeFS.closeSync(NodeFS.openSync(lock, "wx", 0o600));
      return;
    } catch (error) {
      if ((error as NodeJS.ErrnoException).code !== "EEXIST") throw error;
    }
    const now = standingLock(lock);
    if (now !== standing) {
      standing = now;
      since = performance.now();
    } else if (now !== null && performance.now() - since >= LOCK_DEAD_MS) {
      NodeFS.rmSync(lock, { force: true });
      continue;
    }
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, LOCK_WAIT_MS);
  }
}

/**
 * Changes the saved sessions while no other terminal client does: each writes the whole file,
 * so one that read it before the other wrote would undo that. A client that died holding the
 * lock holds the next one up for a second; `change` returning what it was given writes nothing.
 */
function updateSessions(
  path: string,
  change: (sessions: SavedSessions["sessions"]) => SavedSessions["sessions"],
): void {
  const before = readSavedSessions(path);
  if (change(before) === before) return;
  NodeFS.mkdirSync(NodePath.dirname(path), { recursive: true, mode: 0o700 });
  const lock = `${path}.lock`;
  takeLock(lock);
  try {
    const sessions = readSavedSessions(path);
    const changed = change(sessions);
    if (changed !== sessions) writeSavedSessions(path, changed);
  } finally {
    NodeFS.rmSync(lock, { force: true });
  }
}

/** Forget the sessions saved for these origins, and the addresses learned over them. */
export function forgetSessions(path: string, origins: ReadonlyArray<string>): void {
  updateSessions(path, (sessions) =>
    Object.fromEntries(Object.entries(sessions).filter(([at]) => !origins.includes(at))),
  );
}

/**
 * Saves a session just paired, or brings a `resumed` one's name and machine up to date
 * unless another terminal client forgot or replaced it meanwhile.
 */
function saveSession(path: string, mc: McTarget, resumed: boolean): void {
  const { bearerToken, environmentId, label, machine, machineId } = mc;
  const facts = { bearerToken, environmentId, label, machine, machineId };
  const at = mc.lentBy ?? mc.origin;
  updateSessions(path, (sessions) => {
    const known = sessions[at];
    const same = known?.bearerToken === bearerToken;
    if (resumed && !same) return sessions;
    if (
      (Object.keys(facts) as Array<keyof typeof facts>).every((key) => known?.[key] === facts[key])
    )
      return sessions;
    const pairedAt = same ? known.pairedAt : new Date().toISOString();
    const learned = known?.environmentId === environmentId ? known.learned : undefined;
    return { ...sessions, [at]: { ...facts, pairedAt, ...(learned ? { learned } : {}) } };
  });
}

/** An address a paired environment is reached at. */
export interface SavedRoute extends McAddress {
  /** The paired address whose session this is: its own, or the one it was learned over. */
  readonly paired: string;
  /** What its environment reported it as; absent for one the user paired. */
  readonly kind?: LearnedRoute["kind"];
  readonly rank: number;
}

/** Where an environment is reached, the nearest first, and a paired address before a learned one. */
export function savedRoutes(
  path: string,
  environmentId: string,
  tailnet: () => boolean = onTailnet,
): SavedRoute[] {
  const sessions = Object.entries(readSavedSessions(path))
    .filter(([, session]) => session.environmentId === environmentId)
    .sort(([, a], [, b]) => b.pairedAt.localeCompare(a.pairedAt));
  const paired = sessions.map(([origin, { bearerToken }]): SavedRoute => ({
    origin,
    bearerToken,
    paired: origin,
    rank: routeRank(origin),
  }));
  const learned = sessions.flatMap(([lender, { bearerToken, learned }]) =>
    (learned ?? []).flatMap(({ origin, kind }): SavedRoute[] =>
      lentRoute(lender, { httpBaseUrl: origin, kind }) && (kind === "lan" || tailnet())
        ? [{ origin, bearerToken, paired: lender, kind, rank: routeRank(origin, kind) }]
        : [],
    ),
  );
  const routes = new Map<string, SavedRoute>();
  for (const route of [...paired, ...learned]) {
    if (!routes.has(route.origin)) routes.set(route.origin, route);
  }
  return [...routes.values()].sort((a, b) => a.rank - b.rank);
}

/** The most addresses kept of what one environment reports. */
const MOST_LEARNED = 8;

/**
 * Keeps the addresses an environment reports over the session paired at `paired` as that
 * session's, in place of those it reported before. No paired address changes.
 */
export function learnRoutes(
  path: string,
  { paired, bearerToken }: Pick<SavedRoute, "paired" | "bearerToken">,
  endpoints: ReadonlyArray<ServerDirectEndpoint>,
): void {
  const learned = endpoints
    .flatMap((endpoint) => lentRoute(paired, endpoint) ?? [])
    .filter(({ origin }) => origin !== paired)
    .slice(0, MOST_LEARNED);
  updateSessions(path, (sessions) => {
    const session = sessions[paired];
    if (session?.bearerToken !== bearerToken) return sessions;
    if (JSON.stringify(learned) === JSON.stringify(session.learned ?? [])) return sessions;
    return { ...sessions, [paired]: { ...session, learned } };
  });
}

/** Whether the environment still accepts a session; throws when it could not be asked. */
async function sessionHolds(origin: string, bearerToken: string, io: Io): Promise<boolean> {
  try {
    const state = await runHttp(
      fetchRemoteSessionState({
        httpBaseUrl: origin,
        bearerToken,
        timeoutMs: io.timeoutMs ?? ANSWER_TIMEOUT_MS,
      }),
      io,
    );
    return state.authenticated;
  } catch (error) {
    if (refusesCredential(error)) return false;
    throw asEnvironmentError(
      origin,
      error,
      () =>
        new EnvironmentError("refused", `${origin} could not check this terminal client's access.`),
    );
  }
}

/** The environment turned the credential down, as opposed to failing to answer about it. */
function refusesCredential(error: unknown): boolean {
  const tag = tagOf(error);
  if (tag === "RemoteEnvironmentAuthUndeclaredStatusError") {
    const { status } = error as { status: number };
    return status >= 400 && status < 500 && status !== 408 && status !== 429;
  }
  return (
    tag === "EnvironmentAuthInvalidError" ||
    tag === "EnvironmentRequestInvalidError" ||
    tag === "EnvironmentHttpBadRequestError" ||
    tag === "EnvironmentHttpUnauthorizedError"
  );
}

/** Comes back to a paired environment with its saved session, and nothing else. */
export const resumeSession = async (
  input: { readonly origin: string; readonly credentialsPath: string } & Io,
): Promise<McTarget> => signIn(await findMc([input.origin], input), input.origin, input);

/**
 * Signs in to `mc`, as `findMc` found it, with the session paired at `paired`. That is only
 * sent once the MC named the environment the session is of.
 */
export async function signIn(
  mc: McTarget,
  paired: string,
  input: { readonly credentialsPath: string } & Io,
): Promise<McTarget> {
  const { origin } = mc;
  const known = readSavedSessions(input.credentialsPath)[paired];
  // Another environment can answer at an address that changed hands: the session is not for it.
  const other = known?.environmentId !== undefined && known.environmentId !== mc.environmentId;
  if (known === undefined || other) {
    throw new EnvironmentError(
      "unpaired",
      other
        ? `Another environment, ${mc.label}, now answers at ${origin}. Pair with a new pairing link.`
        : `This terminal client is not paired with ${origin}. Pair with a link from that environment.`,
    );
  }
  if (!(await sessionHolds(origin, known.bearerToken, input))) {
    throw new EnvironmentError(
      "revoked",
      `${origin} revoked this terminal client's access. Pair again with a new pairing link.`,
    );
  }
  const lent = paired === origin ? {} : { lentBy: paired };
  const signedIn = { ...mc, ...lent, bearerToken: known.bearerToken };
  saveSession(input.credentialsPath, signedIn, true);
  return signedIn;
}

/** What the user can pair with: a pairing link, or a host and the code its environment shows. */
export type PairingInput =
  | { readonly pairingUrl: string }
  | { readonly host: string; readonly pairingCode: string };

/**
 * Pairs with an environment and saves the session. The link or code is only
 * sent to an MC this client can speak to, so any other outcome leaves it unspent.
 * A host typed without a scheme is asked over HTTPS, then over HTTP.
 *
 * An environment names its own id, so any server can claim a known one's and be
 * used in its place. A link therefore pairs a known environment only at an address
 * it is known at; another one joins it when the user pairs from that environment (`addTo`).
 */
export async function pairWithEnvironment(
  input: {
    readonly pair: PairingInput;
    readonly credentialsPath: string;
    /** The id of the environment the user is adding an address to. */
    readonly addTo?: string;
    /**
     * Where the client knows an environment to be, and whether Settings offers to add an
     * address to it; the saved sessions by default, which all take one.
     */
    readonly knownAt?: (environmentId: string) => {
      readonly origins: ReadonlyArray<string>;
      readonly extendable: boolean;
    };
  } & Io,
): Promise<McTarget> {
  const what = "pairingUrl" in input.pair ? "link" : "code";
  let pairing: ReturnType<typeof resolveRemotePairingTarget>;
  try {
    pairing = resolveRemotePairingTarget(input.pair);
  } catch {
    throw new EnvironmentError(
      "notALink",
      what === "link"
        ? "That is not a pairing link. Paste the whole link the environment gave you."
        : "Enter the environment's address, like 192.168.1.20:3780, and its pairing code.",
    );
  }
  const mc = await findMc(
    [pairing.httpBaseUrl, ...(pairing.httpFallback ? [pairing.httpFallback.httpBaseUrl] : [])].map(
      (url) => new URL(url).origin,
    ),
    input,
  );
  if (input.addTo === undefined) {
    const { origins, extendable } = input.knownAt?.(mc.environmentId) ?? {
      origins: savedOrigins(input.credentialsPath)(mc.environmentId),
      extendable: true,
    };
    if (origins.length > 0 && !origins.includes(mc.origin)) {
      throw new EnvironmentError(
        "mismatched",
        `${mc.origin} says it is an environment this terminal client already knows at ${origins.join(" and ")}, so it was not paired. If it is the same one, ${extendable ? "add this address to it" : "choose it in the list"} in Settings → Environments.`,
      );
    }
  } else if (mc.environmentId !== input.addTo) {
    throw new EnvironmentError(
      "mismatched",
      `${mc.origin} is another environment, ${mc.label}. Pair with it as an environment of its own.`,
    );
  }
  const issued = await runHttp(
    bootstrapRemoteBearerSession({
      httpBaseUrl: mc.origin,
      credential: pairing.credential,
      clientMetadata: { label: TUI_CLIENT_LABEL },
      timeoutMs: input.timeoutMs ?? ANSWER_TIMEOUT_MS,
    }),
    input,
  ).catch((error: unknown) => {
    throw asEnvironmentError(mc.origin, error, () =>
      refusesCredential(error)
        ? new EnvironmentError(
            "spent",
            `The pairing ${what} for ${mc.origin} is invalid, was already used or has expired. Ask that environment for a new one.`,
          )
        : new EnvironmentError(
            "refused",
            `${mc.origin} is not pairing right now. Wait a moment and try again.`,
          ),
    );
  });
  const paired = { ...mc, bearerToken: issued.access_token };
  saveSession(input.credentialsPath, paired, false);
  return paired;
}

/** Pair with (or come back to) a remote environment from a pairing link or its origin, at launch. */
export async function connectRemoteMc(
  input: { readonly url: string; readonly credentialsPath: string } & Io,
): Promise<McTarget> {
  let url: URL;
  let linked = true;
  try {
    url = new URL(resolveRemotePairingTarget({ pairingUrl: input.url }).httpBaseUrl);
  } catch (error) {
    if (tagOf(error) !== "RemotePairingTokenMissingError") {
      throw new LaunchError(`${input.url} is not a HAL-C2 pairing link.`);
    }
    url = new URL(input.url);
    linked = false;
  }
  const { origin } = url;
  // A session that still holds leaves the link unspent.
  if (!linked || readSavedSessions(input.credentialsPath)[origin] !== undefined) {
    try {
      return await resumeSession({ ...input, origin });
    } catch (error) {
      const problem = error instanceof EnvironmentError ? error.problem : null;
      if (problem !== "revoked" && problem !== "unpaired") throw error;
      if (problem === "revoked") forgetSessions(input.credentialsPath, [origin]);
      if (!linked) {
        throw new LaunchError(
          problem === "revoked"
            ? `${origin} revoked this terminal client's access. Start it again with a new pairing link: --url <pairing link>.`
            : `This terminal client is not paired with ${origin}. Start it with a pairing link from that environment: --url <pairing link>.`,
        );
      }
    }
  }
  return pairWithEnvironment({ ...input, pair: { pairingUrl: input.url } });
}
