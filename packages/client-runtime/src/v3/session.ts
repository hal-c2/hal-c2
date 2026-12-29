import {
  AcpRegistryOperationError,
  AssetAccessError,
  AssetWorkspaceResolutionError,
  AttachmentUploadSigningKeyError,
  PersistChatAttachmentsError,
  type AssetCreateUrlInput,
  AgentSessionImportProjectChangedError,
  AuthAccessStreamError,
  AuthAccessStreamEvent,
  AgentSessionImportProjectNotFoundError,
  AgentSessionScanError,
  ExternalLauncherError,
  ExternalLauncherUnknownEditorError,
  FilesLocalPathError,
  ForwardCompatibleArray,
  FilesystemBrowseError,
  GitCommandError,
  GitManagerError,
  GitManagerServiceError,
  KeybindingRule,
  KeybindingsConfigError,
  OrchestrationGetFullThreadDiffError,
  OrchestrationGetTurnDiffError,
  OrchestrationSearchThreadsError,
  OrchestrationV2SearchThreadError,
  ProjectListEntriesError,
  type ProjectListEntriesInput,
  ProjectMutationError,
  ProjectReadFileError,
  type ProjectReadFileInput,
  ProjectSearchContentsError,
  type ProjectSearchContentsInput,
  ProjectSearchEntriesError,
  type ProjectSearchEntriesInput,
  ProjectWriteFileError,
  type ProjectWriteFileInput,
  ProviderAuthState,
  ProviderInstallState,
  ProviderSetupError,
  PullRequestOperationError,
  PullRequestUnavailableError,
  ReviewDiffPreviewError,
  VcsError,
  OrchestrationV2DispatchCommandError,
  OrchestrationV2GetShellSnapshotError,
  OrchestrationV2GetThreadProjectionError,
  OrchestrationV2ThreadLaunchError,
  type OrchestrationV2ThreadStreamItem,
  ORCHESTRATION_V2_WS_METHODS,
  type ResolvedKeybindingsConfig,
  DeviceError,
  DeviceOperationError,
  DeviceServiceState,
  DiscoveredLocalServerList,
  PreviewError,
  ResourceTelemetrySnapshot,
  SavedKeybindingRule,
  SpacePresenceStreamEvent,
  PreviewEvent,
  PreviewInvalidUrlError,
  PreviewSessionLookupError,
  ProjectCloneListEvent,
  ScheduledTaskError,
  ClusterError,
  SourceControlRepositoryError,
  ScheduledTaskListResult,
  ServerConfig,
  ServerProviderUpdateError,
  ServerProviders,
  ServerSettings,
  ServerSettingsError,
  type ProviderInstanceMutation,
  type ServerConfigStreamEvent,
  type ServerSettingsPatch,
  TerminalError,
  TerminalSessionLookupError,
  ThreadId,
  UsageLimitSourceError,
  UsageLimitSourceSnapshots,
  UsageReadError,
  type ProviderConsumeResetCreditInput,
  WS_METHODS,
  WorktreeSetupStreamEvent,
  WsRpcGroup,
  PreviewAutomationStreamEvent,
  EnvironmentTheme,
  OrchestrationGetWorkflowScriptError,
  ExecutionEnvironmentDescriptor,
  ServerSelfUpdateError,
  ServerSelfUpdateOutcome,
  ServerSelfUpdateProgressEvent,
  ProviderUploadFeedbackError,
  type PreviewAutomationHost,
  type McSettingsDocument,
  type OrchestrationV2ShellSnapshot,
  type OrchestrationV2ShellStreamItem,
  type PluginEntry,
  type AwsStatus,
  type StoreSpaceStatus,
} from "@hal-c2/contracts";
import {
  compileResolvedKeybindingsConfig,
  mergeWithDefaultKeybindings,
} from "@hal-c2/shared/keybindings";
import { isPreviewUrlNormalizationError, normalizePreviewUrl } from "@hal-c2/shared/preview";
import { applyServerSettingsPatch } from "@hal-c2/shared/serverSettings";
import * as Cause from "effect/Cause";
import * as DateTime from "effect/DateTime";
import * as Deferred from "effect/Deferred";
import * as Effect from "effect/Effect";
import * as Option from "effect/Option";
import * as Queue from "effect/Queue";
import * as Schema from "effect/Schema";
import * as Stream from "effect/Stream";
import * as RpcClientError from "effect/unstable/rpc/RpcClientError";
import * as RpcSchema from "effect/unstable/rpc/RpcSchema";
import type * as Scope from "effect/Scope";

import {
  ConnectionTransientError,
  type ConnectionAttemptError,
  type PreparedConnection,
} from "../connection/model.ts";
import { refusalExplanation } from "../operations/refusalExplanation.ts";
import { EarlierTurnsUnavailableError, type RpcSession } from "../rpc/session.ts";
import type { EntityStreamFrame } from "../state/streamEntities.ts";
import type { WsRpcProtocolClient } from "../rpc/protocol.ts";
import {
  ClusterDisconnectedError,
  ClusterRpcError,
  ClusterSocket,
  type ClusterSocketOptions,
  type Shape,
  type ShapeFrame,
  type TerminalShape,
  type StreamResumePoint,
  type WindowCut,
  type WindowedSubscription,
} from "./clusterSocket.ts";
import { type SettledAsk, ShellRows, ShellShapeFold, type ShellRow } from "./shellShape.ts";
import { ThreadShapeFold, type ShapeEvent, type ShapeRow } from "./threadShape.ts";

const decodeServerConfig = Schema.decodeUnknownSync(Schema.toCodecJson(ServerConfig));
const decodeKeybindingRule = Schema.decodeUnknownOption(KeybindingRule);
const decodeSavedRules = Schema.decodeUnknownSync(ForwardCompatibleArray(SavedKeybindingRule));
const decodeLauncherError = Schema.decodeUnknownOption(ExternalLauncherError);

/** An MC's keybinding rules, merged with the defaults and compiled. */
function resolveKeybindings(rules: unknown): ResolvedKeybindingsConfig {
  const valid = Array.isArray(rules)
    ? rules.flatMap((rule) => Option.toArray(decodeKeybindingRule(rule)))
    : [];
  return mergeWithDefaultKeybindings(compileResolvedKeybindingsConfig(valid));
}

/** An MC sends its raw keybinding rules; clients compile them. */
const decodeDescriptor = Schema.decodeUnknownSync(
  Schema.toCodecJson(ExecutionEnvironmentDescriptor),
);
const decodeUpdateOutcome = Schema.decodeUnknownSync(Schema.toCodecJson(ServerSelfUpdateOutcome));
const decodeSelfUpdateProgress = Schema.decodeUnknownSync(
  Schema.toCodecJson(ServerSelfUpdateProgressEvent),
);
const decodeSelfUpdateError = Schema.decodeUnknownOption(ServerSelfUpdateError);

function decodeConfig(raw: unknown): ServerConfig {
  const config = decodeServerConfig(raw);
  const rules = (raw as { readonly keybindingRules?: unknown }).keybindingRules;
  return { ...config, keybindings: resolveKeybindings(rules) };
}
const decodeProviders = Schema.decodeUnknownSync(Schema.toCodecJson(ServerProviders));
const decodeEnvironmentThemes = Schema.decodeUnknownSync(
  Schema.toCodecJson(Schema.Array(EnvironmentTheme)),
);
const decodeUsageLimitSources = Schema.decodeUnknownSync(
  Schema.toCodecJson(UsageLimitSourceSnapshots),
);
const decodeUsageLimitSourceError = Schema.decodeUnknownOption(UsageLimitSourceError);
const decodeAuthState = Schema.decodeUnknownSync(Schema.toCodecJson(ProviderAuthState));
const decodeInstallState = Schema.decodeUnknownSync(Schema.toCodecJson(ProviderInstallState));
const decodeWorktreeSetup = Schema.decodeUnknownSync(Schema.toCodecJson(WorktreeSetupStreamEvent));
const decodeScheduledTasks = Schema.decodeUnknownSync(Schema.toCodecJson(ScheduledTaskListResult));
const decodeScheduledTaskError = Schema.decodeUnknownOption(ScheduledTaskError);
const decodeProjectClones = Schema.decodeUnknownSync(Schema.toCodecJson(ProjectCloneListEvent));
const decodeRepositoryError = Schema.decodeUnknownOption(SourceControlRepositoryError);
const decodeProviderUpdateError = Schema.decodeUnknownOption(ServerProviderUpdateError);
const decodeUsageReadError = Schema.decodeUnknownOption(UsageReadError);
const decodePreviewError = Schema.decodeUnknownOption(PreviewError);
const decodePreviewEvent = Schema.decodeUnknownSync(Schema.toCodecJson(PreviewEvent));
const decodePreviewAutomationEvent = Schema.decodeUnknownSync(
  Schema.toCodecJson(PreviewAutomationStreamEvent),
);
const decodeLocalServers = Schema.decodeUnknownSync(Schema.toCodecJson(DiscoveredLocalServerList));
const decodeDeviceState = Schema.decodeUnknownSync(Schema.toCodecJson(DeviceServiceState));
const decodeDeviceError = Schema.decodeUnknownOption(DeviceError);
const decodeClusterError = Schema.decodeUnknownOption(ClusterError);
const decodeTelemetry = Schema.decodeUnknownSync(Schema.toCodecJson(ResourceTelemetrySnapshot));
const decodeSpacePresence = Schema.decodeUnknownSync(Schema.toCodecJson(SpacePresenceStreamEvent));
const decodeAuthAccess = Schema.decodeUnknownSync(Schema.toCodecJson(AuthAccessStreamEvent));
const decodeSetupError = Schema.decodeUnknownOption(ProviderSetupError);
const decodeTerminalError = Schema.decodeUnknownOption(TerminalError);
const decodeWorkflowScriptError = Schema.decodeUnknownOption(OrchestrationGetWorkflowScriptError);
const settingsCodec = Schema.toCodecJson(ServerSettings);
const isServerSettingsError = Schema.is(ServerSettingsError);
const decodeSettings = Schema.decodeUnknownEffect(settingsCodec);
const decodeSettingsSync = Schema.decodeUnknownSync(settingsCodec);
const encodeSettings = Schema.encodeEffect(settingsCodec);

function settingsError(
  operation: "read-file" | "write-file" | "save-source-control-hosts",
  cause?: unknown,
) {
  return new ServerSettingsError({ settingsPath: "settings.json", operation, cause });
}

/**
 * What the MC's settings document holds that `ServerSettings` does not name: the keys of
 * the MC and of other clients (load balancing, for one), which a write leaves as they are.
 */
function unknownSettings(document: unknown): Record<string, unknown> {
  return Object.fromEntries(
    settingsEntries(document).filter(([key]) => !(key in ServerSettings.fields)),
  );
}

function settingsEntries(document: unknown): Array<[string, unknown]> {
  return typeof document === "object" && document !== null ? Object.entries(document) : [];
}

/**
 * `document` without the settings the MC's `saved` one does not hold and this write leaves as
 * they were `before`: they are defaults, which a write must not keep from following a later
 * version's.
 */
function withoutUnsavedDefaults(
  document: unknown,
  saved: unknown,
  before: unknown,
  patch: ServerSettingsPatch,
): Record<string, unknown> {
  const held = new Map(settingsEntries(saved));
  const unchanged = new Map(settingsEntries(before));
  return Object.fromEntries(
    settingsEntries(document).filter(
      ([key, value]) =>
        held.has(key) ||
        key in patch ||
        JSON.stringify(value) !== JSON.stringify(unchanged.get(key)),
    ),
  );
}

function isStaleSettings(cause: unknown): boolean {
  return (
    cause instanceof ClusterRpcError &&
    (cause.detail as { readonly _tag?: string } | undefined)?._tag === "StaleSettings"
  );
}

function withProviderInstance(
  settings: ServerSettings,
  mutation: ProviderInstanceMutation,
): ServerSettings {
  const providerInstances = { ...settings.providerInstances };
  if (mutation.operation === "remove") delete providerInstances[mutation.instanceId];
  else providerInstances[mutation.instanceId] = mutation.instance;
  return { ...settings, providerInstances };
}

// An MC's launch result leaves out the thread projection: nothing reads it, and the
// thread's stream shape already carries that state.
const UNDECODED_RESULTS: ReadonlySet<string> = new Set([ORCHESTRATION_V2_WS_METHODS.launchThread]);
const decodeReviewError = Schema.decodeUnknownOption(ReviewDiffPreviewError);
const decodeVcsError = Schema.decodeUnknownOption(Schema.Union([GitManagerServiceError, VcsError]));

/** An MC's git error, or a command error carrying its message. */
function vcsError(operation: string, cwd: string, detail: unknown, message: string) {
  return decodeVcsError(detail).pipe(
    Option.getOrElse(
      () => new GitCommandError({ operation, command: "git", cwd, detail: message }),
    ),
  );
}
const decodeAcpRegistryError = Schema.decodeUnknownOption(AcpRegistryOperationError);
const decodePullRequestError = Schema.decodeUnknownOption(
  Schema.Union([PullRequestUnavailableError, PullRequestOperationError]),
);

/** The pull request RPCs an MC serves through its `gh`, all failing the same way. */
const PULL_REQUEST_METHODS = [
  WS_METHODS.pullRequestsList,
  WS_METHODS.pullRequestsListStats,
  WS_METHODS.pullRequestsSummary,
  WS_METHODS.pullRequestsRouting,
  WS_METHODS.pullRequestsRoutingIdentity,
  WS_METHODS.pullRequestsStack,
  WS_METHODS.pullRequestsLinkedThreads,
  WS_METHODS.pullRequestsDetail,
  WS_METHODS.pullRequestsPreview,
  WS_METHODS.pullRequestsChecks,
  WS_METHODS.pullRequestsActivity,
  WS_METHODS.pullRequestsThreadComments,
  WS_METHODS.pullRequestsChangeBreakdown,
  WS_METHODS.pullRequestsDiffFileContents,
  WS_METHODS.pullRequestsFilesViewed,
  WS_METHODS.pullRequestsSetFilesViewed,
  WS_METHODS.pullRequestsRunAction,
  WS_METHODS.pullRequestsUpdate,
  WS_METHODS.pullRequestsComment,
  WS_METHODS.pullRequestsUpdateComment,
  WS_METHODS.pullRequestsSubmitReview,
  WS_METHODS.pullRequestsReplyToThread,
  WS_METHODS.pullRequestsSetThreadResolution,
  WS_METHODS.pullRequestsSetReaction,
  WS_METHODS.pullRequestsInvalidate,
  WS_METHODS.pullRequestsReportState,
  WS_METHODS.pullRequestsReviewerCandidates,
  WS_METHODS.pullRequestsRequestReviewers,
  WS_METHODS.pullRequestsLabelCandidates,
  WS_METHODS.pullRequestsReferenceCandidates,
  WS_METHODS.pullRequestsSetLabels,
] as const;

const decodeAgentSessionError = Schema.decodeUnknownOption(
  Schema.Union([
    AgentSessionImportProjectChangedError,
    AgentSessionImportProjectNotFoundError,
    AgentSessionScanError,
  ]),
);

// A thread opens as its newest turn items, about this many of them, with the message
// that started them; each page adds as many.
const THREAD_WINDOW_ITEMS = 150;

/**
 * Where the thread streams of replaced sessions stopped, so the session that replaces
 * one (a reconnect) asks the MC only for what the thread state lacks. Outlives the
 * sessions of one client; holds the threads closed last.
 */
export class ThreadResumes {
  private readonly held = new Map<
    string,
    { readonly fold: ThreadShapeFold; readonly point: StreamResumePoint }
  >();

  private readonly capacity: number;

  constructor(capacity = 32) {
    this.capacity = capacity;
  }

  /** Keeps where a thread stream stopped. */
  put(key: string, fold: ThreadShapeFold, point: StreamResumePoint): void {
    this.held.delete(key);
    this.held.set(key, { fold, point });
    for (const oldest of this.held.keys()) {
      if (this.held.size <= this.capacity) break;
      this.held.delete(oldest);
    }
  }

  /** Takes where a thread stream stopped, when a thread state at `sequence` holds all of it. */
  take(
    key: string,
    sequence: number | undefined,
  ): { readonly fold: ThreadShapeFold; readonly point: StreamResumePoint } | undefined {
    const entry = this.held.get(key);
    this.held.delete(key);
    return entry?.fold.resumes(sequence) === true ? entry : undefined;
  }
}

/** A thread stream's frame as the stream items the thread state consumes. */
function foldThreadFrame(
  fold: ThreadShapeFold,
  frame: ShapeFrame,
): ReadonlyArray<OrchestrationV2ThreadStreamItem> {
  switch (frame.t) {
    case "snapshot":
      return fold.snapshot({
        rows: frame.rows as ReadonlyArray<ShapeRow>,
        part: Number(frame.part),
        done: frame.done === true,
        offset: Number(frame.offset),
        at: typeof frame.at === "number" ? frame.at : null,
        ...(typeof frame.floor === "number" || frame.floor === null ? { floor: frame.floor } : {}),
        cut: frame.cut as WindowCut | undefined,
      });
    case "page":
      return fold.page({
        rows: frame.rows as ReadonlyArray<ShapeRow>,
        done: frame.done === true,
        offset: Number(frame.offset),
        floor: typeof frame.floor === "number" ? frame.floor : null,
        cut: frame.cut as WindowCut | undefined,
      });
    case "events":
      return fold.events(frame.events as ReadonlyArray<ShapeEvent>);
    case "live":
      return [{ kind: "synchronized" as const }];
    default:
      return [];
  }
}

/** A stream shape's frame as an entity stream frame; frames it does not fold are dropped. */
function entityStreamFrame(frame: ShapeFrame): ReadonlyArray<EntityStreamFrame> {
  switch (frame.t) {
    case "snapshot":
      return [
        {
          type: "snapshot",
          part: Number(frame.part ?? 0),
          done: frame.done === true,
          offset: Number(frame.offset ?? 0),
          rows: frame.rows as ReadonlyArray<ShapeRow>,
        },
      ];
    case "events":
      return [{ type: "events", events: frame.events as ReadonlyArray<ShapeEvent> }];
    case "live":
      return [{ type: "live" }];
    default:
      return [];
  }
}

/**
 * Streams one shape's frames, folded into items, for as long as it is consumed. An
 * `error` frame fails the stream when `toError` is given.
 */
function shapeStream<A, E = never>(
  socket: Pick<ClusterSocket, "subscribe">,
  shape: Shape,
  fold: (frame: ShapeFrame) => ReadonlyArray<A>,
  toError?: (frame: ShapeFrame) => E,
): Stream.Stream<A, E> {
  return Stream.callback<A, E>((queue) =>
    Effect.acquireRelease(
      Effect.sync(() =>
        socket.subscribe(shape, (frame) => {
          if (frame.t === "error" && toError !== undefined) {
            Queue.failCauseUnsafe(queue, Cause.fail(toError(frame)));
            return;
          }
          Queue.offerAllUnsafe(queue, fold(frame));
        }),
      ),
      (unsubscribe) => Effect.sync(unsubscribe),
    ),
  );
}

/** An MC's terminal error, or a lookup error when it sent none that decodes. */
function terminalError(
  request: { readonly threadId: string; readonly terminalId?: string | undefined },
  detail: unknown,
): TerminalError {
  return decodeTerminalError(detail).pipe(
    Option.getOrElse(
      () =>
        new TerminalSessionLookupError({
          threadId: request.threadId,
          terminalId: request.terminalId ?? "",
        }),
    ),
  );
}

function unsupported(tag: string): RpcClientError.RpcClientError {
  return new RpcClientError.RpcClientError({
    reason: new RpcClientError.RpcClientDefect({
      message: `${tag} is not served by protocol-3 environments yet`,
      cause: null,
    }),
  });
}

/** How many settled threads of each project the shell starts with. */
const SETTLED_LIMIT = 25;
/** How many threads one `hal-c2.settledThreads` answers for (`HalC2.Shell.settled/1`). */
const SETTLED_MOST = 100;

/**
 * An `RpcSession` for one MC of a protocol-3 cluster, carried over a shared
 * `ClusterSocket`. The shell and thread subscriptions and the server config are
 * served from shapes, so the environment state code runs unchanged; every other
 * RPC goes to the MC, but a stream fails as unsupported until it has a shape here.
 */
export function makeV3Session(input: {
  readonly socket: ClusterSocket;
  readonly environmentId: string;
  readonly resumes?: ThreadResumes;
  /** The shell rows the client holds across sockets; a session of its own holds them otherwise. */
  readonly shellRows?: ShellRows;
}): Effect.Effect<RpcSession, ConnectionTransientError> {
  return Effect.gen(function* () {
    const { socket } = input;
    const shellRows = input.shellRows ?? new ShellRows();
    // The environment may live on another MC of the cluster; its config reply
    // names the MC that this session's shapes are addressed to.
    const reply = yield* Deferred.make<
      { readonly mc: string; readonly config: ServerConfig },
      ConnectionTransientError
    >();
    const unsubscribeConfig = socket.subscribe(
      { type: "config", environment: input.environmentId },
      (frame) => {
        if (frame.t === "config")
          Deferred.doneUnsafe(
            reply,
            Effect.succeed({ mc: String(frame.mc), config: decodeConfig(frame.config) }),
          );
        if (frame.t === "error")
          Deferred.doneUnsafe(
            reply,
            Effect.fail(
              new ConnectionTransientError({
                reason: "remote-unavailable",
                detail: String(frame.reason),
              }),
            ),
          );
      },
    );
    const { mc, config } = yield* Deferred.await(reply).pipe(
      Effect.ensuring(Effect.sync(unsubscribeConfig)),
    );
    // Protocol 3 ends every catch-up of a thread with `live`, which its config does not say.
    const initialConfig = Effect.succeed({ ...config, threadResumeCompletionMarker: true });

    // The MC says on the shell subscription when a machine of its cluster comes, goes
    // or changes; what follows the cluster (`mcMembers`) is told from there.
    const memberListeners = new Set<() => void>();
    const mcMembers = Stream.callback<void>((queue) =>
      Effect.acquireRelease(
        Effect.sync(() => {
          const listener = () => Queue.offerAllUnsafe(queue, [undefined]);
          memberListeners.add(listener);
          return listener;
        }),
        (listener) => Effect.sync(() => memberListeners.delete(listener)),
      ),
    );

    // What this MC last heard of another machine's shell, which it has while that machine
    // is away too. It is read out of the rows held only while someone asks for it.
    const peerListeners = new Set<(mc: string | null) => void>();
    const peerShell = (environmentId: string) =>
      Stream.callback<OrchestrationV2ShellSnapshot>((queue) =>
        Effect.acquireRelease(
          Effect.sync(() => {
            const tell = (changed: string | null) => {
              const peer = shellRows.peer(environmentId);
              if (peer === null || (changed !== null && changed !== peer.mc)) return;
              const [item] = new ShellShapeFold(peer.mc).shell(peer.rows);
              if (item?.kind === "snapshot") Queue.offerAllUnsafe(queue, [item.snapshot]);
            };
            peerListeners.add(tell);
            tell(null);
            return tell;
          }),
          (tell) => Effect.sync(() => peerListeners.delete(tell)),
        ),
      );

    // Asks an MC that can read them out to leave the older settled threads out of the
    // shell. What it left out is asked for one request at a time, each going on from the
    // last, and the threads read reach every open shell as if the MC had sent them.
    const limited = config.environment.capabilities.settledThreads === true;
    type SettledRows = ReturnType<ShellRows["read"]>;
    const shellReaders = new Set<(rows: SettledRows) => void>();
    let lastRead: Promise<unknown> = Promise.resolve();
    const readSettled = (ask: SettledAsk): Promise<ReadonlyArray<string>> => {
      const read = async (): Promise<ReadonlyArray<string>> => {
        const { generation } = shellRows;
        const payload = limited ? shellRows.request(mc, ask) : null;
        if (payload === null) return [];
        const answer = await socket.call(input.environmentId, "hal-c2.settledThreads", payload);
        // The rows were sent whole meanwhile, and what they left out is counted anew.
        if (generation !== shellRows.generation) return read();
        const rows = shellRows.read(mc, ask, answer as Record<string, unknown>);
        for (const tell of shellReaders) tell(rows);
        // Those held already too: the MC has them all the same.
        return (answer as { rows: ReadonlyArray<ShellRow> }).rows.map(([, id]) => id);
      };
      const reading = lastRead.then(read);
      lastRead = reading.catch(() => {});
      return reading;
    };
    // Threads held that the MC's rows, sent whole again, left out.
    let checking = false;
    const checkUnsure = async () => {
      if (checking || !limited) return;
      checking = true;
      try {
        for (let ids; (ids = [...shellRows.unsure(mc)].slice(0, SETTLED_MOST)).length > 0;)
          await readSettled({ threadIds: ids });
      } catch {
        // The connection dropped: the next one's first answer checks them.
      } finally {
        checking = false;
      }
    };

    // The shell says which rows the client holds (`shellRows`), so a new socket's
    // answer carries only what changed; each answer still reaches the fold whole.
    const shell = () => {
      const fold = new ShellShapeFold(mc);
      const onFrame = (frame: ShapeFrame): ReadonlyArray<OrchestrationV2ShellStreamItem> => {
        if (frame.t === "shell.mc" || frame.t === "shell.environment") {
          if (frame.t === "shell.mc" && frame.removed === true) shellRows.forget(String(frame.mc));
          if (frame.t === "shell.environment")
            shellRows.serves(String(frame.mc), frame.environment);
          for (const listener of memberListeners) listener();
          return [];
        }
        if (frame.t === "shell") {
          const rows = shellRows.answer(
            (frame.mcs ?? []) as ReadonlyArray<Record<string, unknown>>,
            frame.rows as ReadonlyArray<ShellRow>,
          );
          return [...fold.shell(rows), ...fold.leftOut(shellRows.leftOut(mc))];
        }
        if (frame.t === "shell.rows") {
          const rows = frame.rows as ReadonlyArray<
            readonly [string, string, Record<string, unknown>]
          >;
          shellRows.changed(String(frame.mc), rows, frame.reset === true, frame);
          return [
            ...fold.rows(String(frame.mc), rows, frame.reset === true, shellRows.unsure(mc)),
            ...fold.leftOut(shellRows.leftOut(mc)),
          ];
        }
        return [];
      };
      return Stream.callback<OrchestrationV2ShellStreamItem>((queue) =>
        Effect.acquireRelease(
          Effect.sync(() => {
            const tell = (rows: SettledRows) =>
              Queue.offerAllUnsafe(queue, [
                ...fold.rows(mc, rows),
                ...fold.leftOut(shellRows.leftOut(mc)),
              ]);
            shellReaders.add(tell);
            const unsubscribe = socket.subscribeShell(
              (frame) => {
                Queue.offerAllUnsafe(queue, onFrame(frame));
                for (const tell of peerListeners)
                  tell(frame.t === "shell" ? null : String(frame.mc));
                if (shellRows.unsure(mc).size > 0) void checkUnsure();
              },
              () => shellRows.have(),
              limited ? SETTLED_LIMIT : undefined,
            );
            return () => {
              shellReaders.delete(tell);
              unsubscribe();
            };
          }),
          (unsubscribe) => Effect.sync(unsubscribe),
        ),
      );
    };

    // A thread opens as its newest turns, as the Qt clients' does; `loadEarlier` adds
    // the ones before, through the thread's open subscription.
    const earlier = new Map<string, WindowedSubscription["more"]>();
    const thread = (request: {
      readonly threadId: string;
      readonly historyCursor?: string | null | undefined;
      readonly afterSequence?: number | undefined;
    }) => {
      // The window the client held before this session replaced the last one.
      const floor =
        request.historyCursor === undefined
          ? undefined
          : request.historyCursor === null
            ? null
            : Number(request.historyCursor);
      const key = `${input.environmentId}\u0000${request.threadId}`;
      // A thread state that holds what a replaced session's stream gave it carries on
      // from that stream's offset instead of loading the thread again.
      const resumed = input.resumes?.take(key, request.afterSequence);
      const fold = resumed?.fold ?? new ThreadShapeFold(ThreadId.make(request.threadId));
      return Stream.callback<OrchestrationV2ThreadStreamItem, ClusterRpcError>((queue) => {
        // The fold stopped partway through a frame: the thread loads again from nothing.
        let unreadable = false;
        const fail = (message: string, detail: unknown) =>
          Queue.failCauseUnsafe(queue, Cause.fail(new ClusterRpcError(message, detail)));
        return Effect.acquireRelease(
          Effect.sync(() => {
            const subscription = socket.subscribeWindow(
              { type: "stream", mc, stream: request.threadId },
              THREAD_WINDOW_ITEMS,
              (frame) => {
                if (unreadable) return;
                if (frame.t === "error") {
                  fail(String(frame.reason ?? "The thread is unavailable."), frame);
                  return;
                }
                try {
                  Queue.offerAllUnsafe(queue, foldThreadFrame(fold, frame));
                } catch (cause) {
                  unreadable = true;
                  fail("The MC sent something this client cannot read.", cause);
                }
              },
              Number.isInteger(floor) || floor === null ? floor : undefined,
              resumed?.point,
            );
            earlier.set(request.threadId, subscription.more);
            return subscription;
          }),
          (subscription) =>
            Effect.sync(() => {
              if (earlier.get(request.threadId) === subscription.more) {
                earlier.delete(request.threadId);
              }
              const point = subscription.resumePoint();
              if (point !== null && !unreadable) input.resumes?.put(key, fold, point);
              subscription.unsubscribe();
            }),
        );
      });
    };

    // One of the MC's entity streams (a Space, the Spaces index) as its frames.
    const subscribeStream = (stream: string) =>
      shapeStream(
        socket,
        { type: "stream", mc, stream },
        entityStreamFrame,
        (frame) => new ClusterRpcError(String(frame.reason ?? "The stream is unavailable."), frame),
      );

    // The MC's store size and the space it could reclaim (Settings → Storage).
    const subscribeStoreSpace = () =>
      shapeStream(socket, { type: "storeSpace", mc }, (frame) =>
        frame.t === "storeSpace" ? [(frame.status ?? null) as StoreSpaceStatus | null] : [],
      );

    // The MC's AWS connections (Settings → Integrations → AWS).
    const subscribeAws = () =>
      shapeStream(socket, { type: "aws", mc }, (frame) =>
        frame.t === "aws" ? [frame.status as AwsStatus] : [],
      );

    // The MC's plugins, and what one publishes on a topic (a plugin's UI parts).
    const subscribePlugins = () =>
      shapeStream(socket, { type: "plugins", mc }, (frame) =>
        frame.t === "plugins" ? [(frame.plugins ?? []) as ReadonlyArray<PluginEntry>] : [],
      );
    const subscribePluginTopic = (id: string, topic: string) =>
      shapeStream(socket, { type: "plugin", mc, id, topic }, (frame) =>
        frame.t === "plugin" ? [frame.value ?? null] : [],
      );

    // Asks the MC for the turns before the open thread's window. They arrive as
    // a snapshot of the longer thread on the thread's stream.
    const loadEarlierThread = (threadId: string) =>
      Effect.suspend(() =>
        earlier.get(threadId)?.(THREAD_WINDOW_ITEMS) === true
          ? Effect.void
          : Effect.fail(
              new EarlierTurnsUnavailableError({ message: "Environment is not connected." }),
            ),
      );

    // The MC's config, then its settings and providers whenever they change.
    const serverConfig = (request: {
      readonly environmentThemes?: boolean | undefined;
      readonly usageLimitSources?: boolean | undefined;
      readonly usageLimitsCommand?: boolean | undefined;
    }) =>
      shapeStream(
        socket,
        {
          type: "config",
          mc,
          ...(request.usageLimitsCommand === true ? { usageLimitsCommand: true } : {}),
        },
        (frame): ReadonlyArray<ServerConfigStreamEvent> => {
          if (frame.t === "config")
            return [
              {
                version: 1 as const,
                type: "snapshot" as const,
                config: decodeConfig(frame.config),
              },
            ];
          if (frame.t === "config.settings")
            return [
              {
                version: 1 as const,
                type: "settingsUpdated" as const,
                payload: { settings: decodeSettingsSync(frame.settings) },
              },
            ];
          if (frame.t === "config.keybindings")
            return [
              {
                version: 1 as const,
                type: "keybindingsUpdated" as const,
                payload: {
                  keybindings: resolveKeybindings(frame.rules),
                  keybindingRules: decodeSavedRules(frame.rules),
                  issues: [],
                },
              },
            ];
          if (frame.t === "config.providers")
            return [
              {
                version: 1 as const,
                type: "providerStatuses" as const,
                payload: { providers: decodeProviders(frame.providers) },
              },
            ];
          // Only subscribers that ask for the event get it.
          if (frame.t === "config.themes" && request.environmentThemes === true)
            return [
              {
                version: 1 as const,
                type: "environmentThemesUpdated" as const,
                payload: { themes: decodeEnvironmentThemes(frame.themes) },
              },
            ];
          if (frame.t === "config.usageLimitSources" && request.usageLimitSources === true)
            return [
              {
                version: 1 as const,
                type: "usageLimitSourcesUpdated" as const,
                payload: { sources: decodeUsageLimitSources(frame.sources) },
              },
            ];
          return [];
        },
      );

    // An MC never bootstraps a project from its cwd, so its welcome is complete at
    // once; the stream then stays open.
    // A welcome and ready for each (re)connection, and a ready again whenever the MC
    // moves to another version in place; readies carry how its last update went.
    // Only the subscription's first `config` is the (re)connection: the MC sends the
    // config again when it finds the host's editors or SSH names later.
    const serverLifecycle = () => {
      let sequence = 0;
      let welcomed = false;
      const ready = (environment: ServerConfig["environment"], outcome: unknown) => ({
        version: 1 as const,
        sequence: sequence++,
        type: "ready" as const,
        payload: {
          at: DateTime.formatIso(DateTime.nowUnsafe()),
          environment,
          ...(outcome === undefined || outcome === null
            ? {}
            : { updateOutcome: decodeUpdateOutcome(outcome) }),
        },
      });
      return shapeStream(socket, { type: "config", mc }, (frame) => {
        if (frame.t === "config") {
          if (welcomed) return [];
          welcomed = true;
          const current = decodeConfig(frame.config);
          return [
            {
              version: 1 as const,
              sequence: sequence++,
              type: "welcome" as const,
              payload: {
                environment: current.environment,
                cwd: current.cwd,
                projectName:
                  current.cwd.split(/[\\/]/).findLast((part) => part.length > 0) ?? current.cwd,
                bootstrapStatus: "complete" as const,
              },
            },
            ready(current.environment, frame.updateOutcome),
          ];
        }
        if (frame.t === "config.ready")
          return [ready(decodeDescriptor(frame.environment), frame.updateOutcome)];
        return [];
      });
    };

    // RPCs run on the environment's MC; a failure surfaces as the method's contract error.
    const forward =
      <R extends object, E>(
        tag: string,
        toError: (request: R, message: string, cause: unknown) => E,
      ) =>
      (request: R) => {
        // Results arrive as JSON; decode them as the Node RPC client would.
        const rpc = UNDECODED_RESULTS.has(tag) ? undefined : WsRpcGroup.requests.get(tag);
        const decode = (value: unknown): Effect.Effect<unknown, Schema.SchemaError> =>
          rpc === undefined
            ? Effect.succeed(value)
            : Schema.decodeUnknownEffect(
                Schema.toCodecJson(rpc.successSchema as Schema.Codec<unknown, unknown>),
              )(value);
        return Effect.tryPromise({
          try: () => socket.call(input.environmentId, tag, request),
          catch: (cause) =>
            toError(request, cause instanceof Error ? cause.message : String(cause), cause),
        }).pipe(
          Effect.flatMap((value) =>
            decode(value).pipe(
              Effect.mapError((cause) =>
                toError(request, `The mc sent an invalid ${tag} result.`, cause),
              ),
            ),
          ),
        );
      };

    const dispatchCommand = forward(
      ORCHESTRATION_V2_WS_METHODS.dispatchCommand,
      // The cause keeps the MC's detail, such as a selection-stale refusal's current selection.
      (command: { readonly commandId: string; readonly type: string }, message, cause) =>
        new OrchestrationV2DispatchCommandError({
          commandId: command.commandId as never,
          commandType: command.type as never,
          message,
          cause,
        }),
    );

    const launchThread = forward(
      ORCHESTRATION_V2_WS_METHODS.launchThread,
      (request: { readonly commandId: string; readonly projectId: string }, message, cause) => {
        const explanation = refusalExplanation(cause)?.explanation;
        return new OrchestrationV2ThreadLaunchError({
          commandId: request.commandId as never,
          projectId: request.projectId as never,
          message,
          ...(explanation === undefined ? {} : { explanation }),
        });
      },
    );

    const mutateProject = forward(
      WS_METHODS.projectsMutate,
      // The cause keeps the MC's detail, such as the project a folder already belongs to.
      (mutation: { readonly commandId: string }, message, cause) =>
        new ProjectMutationError({ commandId: mutation.commandId as never, message, cause }),
    );

    const browse = forward(
      WS_METHODS.filesystemBrowse,
      (request: { readonly partialPath: string }, _message, cause) =>
        new FilesystemBrowseError({
          partialPath: request.partialPath as never,
          failure: "read_directory_failed",
          cause,
        }),
    );

    // Answered by this session's MC, whichever member the path is on.
    const localPath = forward(
      WS_METHODS.filesLocalPath,
      (request: { readonly path: string }, message) =>
        new FilesLocalPathError({
          path: request.path,
          message: (message.trim() || "The mc could not place the file.") as never,
        }),
    );

    const getTurnDiff = forward(
      ORCHESTRATION_V2_WS_METHODS.getTurnDiff,
      (_request: object, message) => new OrchestrationGetTurnDiffError({ message }),
    );

    const searchThread = forward(
      ORCHESTRATION_V2_WS_METHODS.searchThread,
      (_request: object, message) => new OrchestrationV2SearchThreadError({ cause: message }),
    );

    const searchThreads = forward(
      ORCHESTRATION_V2_WS_METHODS.searchThreads,
      (_request: object, message) => new OrchestrationSearchThreadsError({ message }),
    );

    // An MC moves to another version in place, or restarts into it (`HalC2.Upgrade`).
    const updateError = (_request: object, message: string, cause: unknown) =>
      decodeSelfUpdateError(cause instanceof ClusterRpcError ? cause.detail : undefined).pipe(
        Option.getOrElse(() => new ServerSelfUpdateError({ reason: message })),
      );
    const updateServer = forward(WS_METHODS.serverUpdateServer, updateError);
    const updateServerWithProgress = (request: { readonly targetVersion: string }) =>
      shapeStream(
        socket,
        { type: "serverUpdate", mc, input: request },
        (frame) => (frame.t === "serverUpdate" ? [decodeSelfUpdateProgress(frame.event)] : []),
        (frame) =>
          decodeSelfUpdateError(frame.detail).pipe(
            Option.getOrElse(() => new ServerSelfUpdateError({ reason: String(frame.reason) })),
          ),
      );

    const workflowScript = forward(
      ORCHESTRATION_V2_WS_METHODS.getWorkflowScript,
      (request: { readonly scriptPath: string }, _message, cause) =>
        decodeWorkflowScriptError(cause instanceof ClusterRpcError ? cause.detail : undefined).pipe(
          Option.getOrElse(
            () =>
              new OrchestrationGetWorkflowScriptError({
                reason: "read-failed",
                scriptPath: request.scriptPath,
              }),
          ),
        ),
    );

    const uploadFeedback = forward(
      WS_METHODS.providerUploadFeedback,
      (request: { readonly threadId: string }, message) =>
        new ProviderUploadFeedbackError({
          threadId: ThreadId.make(request.threadId),
          cause: message,
        }),
    );

    const archivedShell = forward(
      ORCHESTRATION_V2_WS_METHODS.getArchivedShellSnapshot,
      (_request: object, message) => new OrchestrationV2GetShellSnapshotError({ message }),
    );

    // Terminals live on the thread's MC; attach and metadata are shapes there.
    type TerminalRequest = { readonly threadId: string; readonly terminalId?: string };
    const terminalCommand = (tag: string) =>
      forward(tag, (request: TerminalRequest, _message, cause) =>
        terminalError(request, cause instanceof ClusterRpcError ? cause.detail : undefined),
      );

    // What acknowledges each terminal attached with `acks`. A second attach of a terminal
    // takes over; the first's acks then stop, and its window is what the MC holds back.
    const terminalAcks = new Map<string, (sequence: number) => void>();
    const acknowledgedTerminal = (request: TerminalRequest): Pick<ClusterSocket, "subscribe"> => ({
      subscribe: (shape, onFrame) => {
        const key = `${request.threadId}:${request.terminalId}`;
        const { unsubscribe, ack } = socket.subscribeAcknowledged(shape as TerminalShape, onFrame);
        terminalAcks.set(key, ack);
        return () => {
          if (terminalAcks.get(key) === ack) terminalAcks.delete(key);
          unsubscribe();
        };
      },
    });

    const terminalAttach = ({
      acks,
      ...request
    }: TerminalRequest & { readonly acks?: boolean | undefined }) =>
      shapeStream(
        acks ? acknowledgedTerminal(request) : socket,
        { type: "terminal", mc, input: request },
        (frame) => (frame.t === "terminal" ? [frame.event] : []),
        (frame) => terminalError(request, frame.detail),
      );

    const terminalMetadata = () =>
      shapeStream(socket, { type: "terminals", mc }, (frame) =>
        frame.t === "terminals" ? [frame.event] : [],
      );

    const reviewCommand = (tag: string) =>
      forward(tag, (request: { readonly cwd: string }, message, cause) =>
        decodeReviewError(cause instanceof ClusterRpcError ? cause.detail : undefined).pipe(
          Option.getOrElse(
            () =>
              new GitCommandError({
                operation: tag,
                command: "git",
                cwd: request.cwd,
                detail: message,
              }),
          ),
        ),
      );

    // Attachments upload to, and files are served from, the thread's MC.
    const decodeAssetError = Schema.decodeUnknownOption(AssetAccessError);
    const createAssetUrl = forward(
      WS_METHODS.assetsCreateUrl,
      (request: AssetCreateUrlInput, message, cause) =>
        decodeAssetError(cause instanceof ClusterRpcError ? cause.detail : undefined).pipe(
          Option.getOrElse(
            () => new AssetWorkspaceResolutionError({ resource: request.resource, cause: message }),
          ),
        ),
    );
    const createUploadUrl = forward(
      WS_METHODS.attachmentsCreateUploadUrl,
      (_request: object, message) => new AttachmentUploadSigningKeyError({ cause: message }),
    );
    const persistAttachments = forward(
      WS_METHODS.assetsPersistChatAttachments,
      (_request: object, message, cause) =>
        Schema.decodeUnknownOption(PersistChatAttachmentsError)(
          cause instanceof ClusterRpcError ? cause.detail : undefined,
        ).pipe(Option.getOrElse(() => new PersistChatAttachmentsError({ message, cause }))),
    );
    const deleteAttachment = forward(
      WS_METHODS.attachmentsDelete,
      (_request: object, _message, cause) => cause,
    );

    // A project's files are read and searched on its MC.
    const projectFiles = <R extends { readonly cwd: string }, E>(
      tag: string,
      decodeError: (detail: unknown) => Option.Option<E>,
      fallback: (request: R, message: string, cause: unknown) => E,
    ) =>
      forward(tag, (request: R, message, cause) =>
        decodeError(cause instanceof ClusterRpcError ? cause.detail : undefined).pipe(
          Option.getOrElse(() => fallback(request, message, cause)),
        ),
      );

    // Keybinding rules are stored on the MC and compiled here.
    const keybindingCommand = (method: string) => (request: object) =>
      mcCall(method, request).pipe(
        Effect.map((result) => ({
          keybindings: resolveKeybindings((result as { readonly rules?: unknown }).rules),
          issues: [],
        })),
        Effect.mapError(
          (cause) =>
            new KeybindingsConfigError({
              configPath: "keybindings.json",
              detail: cause.message,
              cause,
            }),
        ),
      );

    const openInEditor = forward(
      WS_METHODS.shellOpenInEditor,
      (request: { readonly editor: string }, _message, cause) =>
        decodeLauncherError(cause instanceof ClusterRpcError ? cause.detail : undefined).pipe(
          Option.getOrElse(
            () => new ExternalLauncherUnknownEditorError({ editor: request.editor }),
          ),
        ),
    );

    // Scheduled tasks run on their MC; the list streams whole on every change.
    const scheduledTasks = () =>
      shapeStream(socket, { type: "scheduledTasks", mc }, (frame) =>
        frame.t === "scheduledTasks" ? [decodeScheduledTasks({ tasks: frame.tasks })] : [],
      );
    const scheduledTaskCommand = (tag: string) =>
      forward(tag, (_request: object, message, cause) =>
        decodeScheduledTaskError(cause instanceof ClusterRpcError ? cause.detail : undefined).pipe(
          Option.getOrElse(() => new ScheduledTaskError({ message })),
        ),
      );

    // Repositories are looked up, cloned, and published by the MC's host CLIs.
    const repositoryCommand = (tag: string, operation: string) =>
      forward(tag, (request: { readonly provider?: string }, message, cause) =>
        decodeRepositoryError(cause instanceof ClusterRpcError ? cause.detail : undefined).pipe(
          Option.getOrElse(
            () =>
              new SourceControlRepositoryError({
                provider: (request.provider ??
                  "unknown") as SourceControlRepositoryError["provider"],
                operation,
                detail: message,
              }),
          ),
        ),
      );
    const projectClones = () =>
      shapeStream(socket, { type: "projectClones", mc }, (frame) =>
        frame.t === "projectClones" ? [decodeProjectClones(frame.clones)] : [],
      );

    // Preview tabs are tracked on the MC; URLs are normalized here, as Node does.
    type PreviewRequest = {
      readonly threadId: string;
      readonly tabId?: string;
      readonly url?: string;
    };
    const previewCommand = (tag: string) =>
      forward(tag, (request: PreviewRequest, _message, cause) =>
        decodePreviewError(cause instanceof ClusterRpcError ? cause.detail : undefined).pipe(
          Option.getOrElse(
            () =>
              new PreviewSessionLookupError({
                threadId: request.threadId,
                tabId: request.tabId ?? "",
              }),
          ),
        ),
      );
    const withPreviewUrl =
      (tag: string) =>
      (request: PreviewRequest): Effect.Effect<unknown, unknown> => {
        if (request.url === undefined) return previewCommand(tag)(request);
        const rawUrl = request.url;
        return Effect.try({
          try: () => normalizePreviewUrl(rawUrl),
          catch: (cause) =>
            new PreviewInvalidUrlError({
              inputLength: rawUrl.length,
              reason: isPreviewUrlNormalizationError(cause) ? cause.reason : "unexpected",
              ...(isPreviewUrlNormalizationError(cause) && cause.protocol !== undefined
                ? { protocol: cause.protocol }
                : {}),
              cause,
            }),
        }).pipe(Effect.flatMap((url) => previewCommand(tag)({ ...request, url })));
      };
    const previewEvents = () =>
      shapeStream(socket, { type: "preview", mc }, (frame) =>
        frame.t === "preview" ? [decodePreviewEvent(frame.event)] : [],
      );
    // The stream ends when the MC drops this host; the caller registers again.
    // An MC that cannot host automation just never sends requests.
    const previewAutomation = (host: PreviewAutomationHost) =>
      shapeStream(socket, { type: "previewAutomation", mc, host }, (frame) =>
        frame.t === "previewAutomation" ? [decodePreviewAutomationEvent(frame.event)] : [],
      );
    const localServers = () =>
      shapeStream(socket, { type: "localServers", mc }, (frame) =>
        frame.t === "localServers" ? [decodeLocalServers(frame.list)] : [],
      );

    // Devices live on the MC's own machine; clients reach its hub through the
    // connected MC at the state's `hubBasePath`.
    const deviceState = () =>
      shapeStream(socket, { type: "devices", mc }, (frame) =>
        frame.t === "devices" ? [decodeDeviceState(frame.state)] : [],
      );
    const deviceCommand = (tag: string) =>
      forward(tag, (_request: object, message, cause) =>
        decodeDeviceError(cause instanceof ClusterRpcError ? cause.detail : undefined).pipe(
          Option.getOrElse(
            () =>
              new DeviceOperationError({
                operation: tag.replace(/^device\./, ""),
                reason: "request_failed",
                cause: message,
              }),
          ),
        ),
      );

    const clusterCommand = (tag: string) =>
      forward(tag, (_request: object, message, cause) =>
        decodeClusterError(cause instanceof ClusterRpcError ? cause.detail : undefined).pipe(
          Option.getOrElse(() => new ClusterError({ reason: "request_failed", message })),
        ),
      );

    // A client manages the connections of the MC it is paired with; other
    // MCs are reached through it without a session of their own.
    const authAccess = () =>
      socket.connectedMc() === mc
        ? shapeStream(
            socket,
            { type: "authAccess" },
            (frame) => (frame.t === "authAccess" ? [decodeAuthAccess(frame.event)] : []),
            (frame) => new AuthAccessStreamError({ message: String(frame.reason) }),
          )
        : Stream.fail(
            new AuthAccessStreamError({
              message: "Manage this MC's connections from a client paired with it directly.",
            }),
          );

    // The MC samples its processes faster while this is subscribed.
    const resourceTelemetry = () =>
      shapeStream(socket, { type: "resourceTelemetry", mc }, (frame) =>
        frame.t === "resourceTelemetry" ? [decodeTelemetry(frame.snapshot)] : [],
      );
    const backgroundPolicy = forward(
      WS_METHODS.serverGetBackgroundPolicy,
      (_request: object, message) => new ClusterRpcError(message, undefined),
    );

    const spacePresence = (request: { readonly spaceId: string; readonly pageId: string }) =>
      shapeStream(
        socket,
        { type: "spacePresence", mc, spaceId: request.spaceId, pageId: request.pageId },
        (frame) =>
          frame.t === "spacePresence" ? [decodeSpacePresence({ viewers: frame.viewers })] : [],
        (frame) => new ClusterRpcError(String(frame.reason ?? "Presence is unavailable."), frame),
      );

    // A new thread's worktree is prepared on its MC.
    const worktreeSetup = (request: { readonly threadId: string }) =>
      shapeStream(socket, { type: "worktreeSetup", mc, threadId: request.threadId }, (frame) =>
        frame.t === "worktreeSetup" ? [decodeWorktreeSetup(frame.event)] : [],
      );
    const cancelWorktreeSetup = forward(
      WS_METHODS.worktreeSetupCancel,
      (_request: object, _message, cause) => cause,
    );

    // Signing a provider in happens on the MC that runs it.
    const setupError = (instanceId: string, operation: string, message: string, detail: unknown) =>
      decodeSetupError(detail).pipe(
        Option.getOrElse(
          () =>
            new ProviderSetupError({
              instanceId: instanceId as ProviderSetupError["instanceId"],
              operation,
              detail: message,
            }),
        ),
      );

    const refreshProviders = forward(
      WS_METHODS.serverRefreshProviders,
      (request: { readonly instanceId?: string }, message, cause) =>
        setupError(
          request.instanceId ?? "codex",
          "refresh",
          message,
          cause instanceof ClusterRpcError ? cause.detail : undefined,
        ),
    );

    // A Codex credit redeems on the MC that runs Codex; a hub account's on the MC
    // whose settings name the hub.
    const consumeResetCredit = forward(
      WS_METHODS.providerConsumeResetCredit,
      (request: ProviderConsumeResetCreditInput, message, cause) => {
        const detail = cause instanceof ClusterRpcError ? cause.detail : undefined;
        return "sourceId" in request
          ? decodeUsageLimitSourceError(detail).pipe(
              Option.getOrElse(() => new UsageLimitSourceError({ detail: message })),
            )
          : setupError(request.instanceId, "consume-reset-credit", message, detail);
      },
    );

    const providerAuthCommand = (tag: string, operation: string) =>
      forward(tag, (request: { readonly instanceId: string }, message, cause) =>
        setupError(
          request.instanceId,
          operation,
          message,
          cause instanceof ClusterRpcError ? cause.detail : undefined,
        ),
      );

    const providerAuthSubscribe = (request: { readonly instanceId: string }) =>
      shapeStream(
        socket,
        { type: "providerAuth", mc, instanceId: request.instanceId },
        (frame) => (frame.t === "providerAuth" ? [decodeAuthState(frame.state)] : []),
        (frame) => setupError(request.instanceId, "subscribe", String(frame.reason), frame.detail),
      );

    const providerInstallSubscribe = (request: { readonly instanceId: string }) =>
      shapeStream(
        socket,
        { type: "providerInstall", mc, instanceId: request.instanceId },
        (frame) => (frame.t === "providerInstall" ? [decodeInstallState(frame.state)] : []),
        (frame) => setupError(request.instanceId, "subscribe", String(frame.reason), frame.detail),
      );

    // ACP Registry search and installs run on the MC that will run the agent.
    const acpRegistryCommand = (tag: string) =>
      forward(tag, (_request: object, message, cause) =>
        decodeAcpRegistryError(cause instanceof ClusterRpcError ? cause.detail : undefined).pipe(
          Option.getOrElse(
            () => new AcpRegistryOperationError({ reason: "registry_unavailable", message }),
          ),
        ),
      );

    const agentSessionCommand = (tag: string) =>
      forward(tag, (_request: object, message, cause) =>
        decodeAgentSessionError(cause instanceof ClusterRpcError ? cause.detail : undefined).pipe(
          Option.getOrElse(
            () => new AgentSessionScanError({ operation: "read-projects", cause: message }),
          ),
        ),
      );

    // A checkout's git status streams from its MC; git actions are forwarded.
    const vcsStatus = (request: { readonly cwd: string }) =>
      shapeStream(
        socket,
        { type: "vcs", mc, cwd: request.cwd },
        (frame) => (frame.t === "vcs" ? [frame.event] : []),
        (frame) =>
          vcsError(WS_METHODS.subscribeVcsStatus, request.cwd, frame.detail, String(frame.reason)),
      );

    // Runs once on the checkout's MC. The stream ends with the action, failing
    // after action_failed.
    const runStackedAction = (request: { readonly cwd: string; readonly actionId: string }) =>
      Stream.callback<unknown, unknown>((queue) =>
        Effect.acquireRelease(
          Effect.sync(() =>
            socket.subscribe({ type: "gitAction", mc, input: request }, (frame) => {
              if (frame.t === "error") {
                Queue.failCauseUnsafe(
                  queue,
                  Cause.fail(
                    vcsError(
                      WS_METHODS.gitRunStackedAction,
                      request.cwd,
                      frame.detail,
                      String(frame.reason),
                    ),
                  ),
                );
                return;
              }
              if (frame.t !== "gitAction") return;
              const event = frame.event as { readonly kind: string; readonly message?: string };
              Queue.offerAllUnsafe(queue, [event]);
              if (event.kind === "action_finished") Queue.endUnsafe(queue);
              if (event.kind === "action_failed") {
                Queue.failCauseUnsafe(
                  queue,
                  Cause.fail(
                    new GitManagerError({
                      operation: WS_METHODS.gitRunStackedAction,
                      cwd: request.cwd,
                      detail: event.message ?? "The git action failed.",
                    }),
                  ),
                );
              }
            }),
          ),
          (unsubscribe) => Effect.sync(unsubscribe),
        ),
      );

    const vcsCommand = (tag: string) =>
      forward(tag, (request: { readonly cwd: string }, message, cause) =>
        vcsError(
          tag,
          request.cwd,
          cause instanceof ClusterRpcError ? cause.detail : undefined,
          message,
        ),
      );

    // Pull requests are read and changed through the MC's `gh`; an MC bumps its
    // refresh revision after every change so other readers fetch again.
    const pullRequestCommand = (tag: string) =>
      forward(tag, (_request: object, message, cause) =>
        decodePullRequestError(cause instanceof ClusterRpcError ? cause.detail : undefined).pipe(
          Option.getOrElse(
            () => new PullRequestOperationError({ operation: tag, detail: message }),
          ),
        ),
      );
    const pullRequestRefreshes = () =>
      shapeStream(socket, { type: "pullRequestRefreshes", mc }, (frame) =>
        frame.t === "pullRequestRefreshes" &&
        typeof frame.revision === "number" &&
        frame.revision > 0
          ? [frame.revision]
          : [],
      );

    const getFullThreadDiff = forward(
      ORCHESTRATION_V2_WS_METHODS.getFullThreadDiff,
      (_request: object, message) => new OrchestrationGetFullThreadDiffError({ message }),
    );

    // An MC stores settings; the patch is applied here with the shared rules, to
    // the version the MC has. A concurrent write sends it round again.
    const mcCall = (method: string, payload: unknown) =>
      Effect.tryPromise({
        try: () => socket.call(input.environmentId, method, payload),
        catch: (cause) =>
          cause instanceof ClusterRpcError ? cause : new ClusterRpcError(String(cause), undefined),
      });

    const getSettings = forward(WS_METHODS.serverGetSettings, (_request: object, _message, cause) =>
      settingsError("read-file", cause),
    );

    // Whether the MC keeps a source control host's token out of its settings file. Asked of
    // the MC as it runs now: it may have changed version since the session began.
    const sealsHostTokens = shapeStream(
      socket,
      { type: "config", mc },
      (frame) =>
        frame.t === "config"
          ? [decodeConfig(frame.config).environment.capabilities.sourceControlHostTokens === true]
          : [],
      (frame) => settingsError("write-file", frame.reason),
    ).pipe(
      Stream.runHead,
      Effect.map((sealed) => Option.getOrElse(sealed, () => false)),
    );

    const updateSettings = (request: {
      readonly patch: ServerSettingsPatch;
      readonly providerInstanceMutation?: ProviderInstanceMutation;
    }) =>
      Effect.gen(function* () {
        const current = (yield* mcCall("hal-c2.readSettings", {})) as McSettingsDocument;
        const settings = yield* decodeSettings(current.settings);
        const mutation = request.providerInstanceMutation;
        if (
          mutation?.operation === "create" &&
          settings.providerInstances[mutation.instanceId] !== undefined
        ) {
          return yield* new ServerSettingsError({
            settingsPath: "settings.json",
            operation: "create-provider-instance",
            providerInstanceId: mutation.instanceId,
          });
        }
        const hosts = request.patch.sourceControlHosts;
        if (hosts !== undefined && !(yield* sealsHostTokens)) {
          return yield* settingsError("save-source-control-hosts");
        }
        const patched = applyServerSettingsPatch(settings, request.patch);
        const next = mutation === undefined ? patched : withProviderInstance(patched, mutation);
        const document = Object.assign(
          unknownSettings(current.settings),
          withoutUnsavedDefaults(
            yield* encodeSettings(next),
            current.settings,
            yield* encodeSettings(settings),
            request.patch,
          ),
        );
        // The MC applies a change of these itself, and one it is not sent leaves them as they
        // are: `next` says only that a token is saved.
        delete document.sourceControlHosts;
        if (hosts !== undefined) document.sourceControlHosts = hosts;
        yield* mcCall("hal-c2.writeSettings", {
          settings: document,
          version: current.version,
        });
        return next;
      }).pipe(
        Effect.retry({ times: 3, while: isStaleSettings }),
        Effect.mapError((cause) =>
          isServerSettingsError(cause) ? cause : settingsError("write-file", cause),
        ),
      );

    // A thread's projection, from its entities fetched a page at a time: a socket holds
    // one subscription per stream, and the open thread view usually has it. Each page is
    // read as of its own offset, so a thread that changes during the walk folds rows of
    // different moments: the projection is as of the first page's offset or later, for
    // a one-shot read, never to resume a subscription from.
    const threadProjection = (request: { readonly threadId: ThreadId }) => {
      const failure = (message: string, cause?: unknown) =>
        new OrchestrationV2GetThreadProjectionError({ threadId: request.threadId, message, cause });
      type Page = {
        readonly rows: ReadonlyArray<ShapeRow>;
        readonly next: unknown;
        readonly offset: number;
        readonly at: number | null;
      };
      const pages = (
        rows: ShapeRow[],
        after: unknown,
        first?: Page,
      ): Effect.Effect<Page, ClusterRpcError> =>
        mcCall("hal-c2.threadRows", { threadId: request.threadId, after }).pipe(
          Effect.flatMap((result) => {
            const page = result as Page;
            rows.push(...page.rows);
            return page.next == null
              ? Effect.succeed({ ...(first ?? page), rows, next: null })
              : pages(rows, page.next, first ?? page);
          }),
        );
      return Effect.suspend(() => pages([], null)).pipe(
        Effect.mapError((cause) => failure(cause.message, cause)),
        Effect.flatMap(({ rows, offset, at }) => {
          const [item] = new ThreadShapeFold(request.threadId).snapshot({
            rows,
            part: 0,
            done: true,
            offset,
            at,
          });
          return item?.kind === "snapshot"
            ? Effect.succeed(item.projection)
            : Effect.fail(failure(`Thread ${request.threadId} was not found.`));
        }),
      );
    };

    const served: Record<string, (request: never) => unknown> = {
      [WS_METHODS.projectsMutate]: mutateProject,
      [WS_METHODS.filesystemBrowse]: browse,
      [WS_METHODS.filesLocalPath]: localPath,
      [ORCHESTRATION_V2_WS_METHODS.dispatchCommand]: dispatchCommand,
      [ORCHESTRATION_V2_WS_METHODS.launchThread]: launchThread,
      [ORCHESTRATION_V2_WS_METHODS.getTurnDiff]: getTurnDiff,
      [ORCHESTRATION_V2_WS_METHODS.getFullThreadDiff]: getFullThreadDiff,
      [ORCHESTRATION_V2_WS_METHODS.subscribeShell]: shell,
      [ORCHESTRATION_V2_WS_METHODS.subscribeThread]: thread,
      [ORCHESTRATION_V2_WS_METHODS.getThreadProjection]: threadProjection,
      [ORCHESTRATION_V2_WS_METHODS.searchThread]: searchThread,
      [ORCHESTRATION_V2_WS_METHODS.searchThreads]: searchThreads,
      [ORCHESTRATION_V2_WS_METHODS.getWorkflowScript]: workflowScript,
      [WS_METHODS.providerUploadFeedback]: uploadFeedback,
      [WS_METHODS.serverUpdateServer]: updateServer,
      [WS_METHODS.serverUpdateServerWithProgress]: updateServerWithProgress,
      [WS_METHODS.serverUpsertKeybinding]: keybindingCommand("hal-c2.upsertKeybinding"),
      [WS_METHODS.serverRemoveKeybinding]: keybindingCommand("hal-c2.removeKeybinding"),
      [WS_METHODS.shellOpenInEditor]: openInEditor,
      [WS_METHODS.scheduledTasksSubscribe]: scheduledTasks,
      [WS_METHODS.serverDiscoverSourceControl]: forward(
        WS_METHODS.serverDiscoverSourceControl,
        (_request: object, _message, cause) => cause,
      ),
      [WS_METHODS.sourceControlLookupRepository]: repositoryCommand(
        WS_METHODS.sourceControlLookupRepository,
        "lookupRepository",
      ),
      [WS_METHODS.sourceControlCloneRepository]: repositoryCommand(
        WS_METHODS.sourceControlCloneRepository,
        "cloneRepository",
      ),
      [WS_METHODS.sourceControlPublishRepository]: repositoryCommand(
        WS_METHODS.sourceControlPublishRepository,
        "publishRepository",
      ),
      [WS_METHODS.projectCloneStart]: repositoryCommand(
        WS_METHODS.projectCloneStart,
        "cloneRepository",
      ),
      [WS_METHODS.projectCloneRetry]: repositoryCommand(
        WS_METHODS.projectCloneRetry,
        "cloneRepository",
      ),
      [WS_METHODS.projectCloneCancel]: forward(
        WS_METHODS.projectCloneCancel,
        (_request: object, _message, cause) => cause,
      ),
      [WS_METHODS.subscribeProjectClones]: projectClones,
      [WS_METHODS.serverSubscribeOpenShellOperation]: () =>
        shapeStream(
          socket,
          { type: "openShell", mc },
          (frame) => (frame.t === "openShell" ? [frame.operation] : []),
          (frame) =>
            new ClusterRpcError(
              String(frame.reason ?? "OpenShell's operations are unavailable."),
              frame,
            ),
        ),
      ...Object.fromEntries(
        [
          WS_METHODS.serverGetProcessDiagnostics,
          WS_METHODS.serverGetOpenShellStatus,
          WS_METHODS.serverRunOpenShellOperation,
          WS_METHODS.serverSignalProcess,
          WS_METHODS.serverGetTraceDiagnostics,
          WS_METHODS.serverGetHostResources,
          WS_METHODS.serverGetProcessResourceHistory,
          WS_METHODS.serverGetResourceTelemetryHistory,
          WS_METHODS.serverRetryResourceTelemetry,
        ].map((tag) => [tag, forward(tag, (_request: object, _message, cause) => cause)]),
      ),
      [WS_METHODS.subscribeResourceTelemetry]: resourceTelemetry,
      [WS_METHODS.subscribeSpacePresence]: spacePresence,
      [WS_METHODS.subscribeAuthAccess]: authAccess,
      [WS_METHODS.serverGetBackgroundPolicy]: backgroundPolicy,
      // MCs have no client-driven policy, so it never changes after the first read.
      [WS_METHODS.subscribeBackgroundPolicy]: (request: object) =>
        Stream.concat(Stream.fromEffect(backgroundPolicy(request)), Stream.never),
      [WS_METHODS.previewOpen]: withPreviewUrl(WS_METHODS.previewOpen),
      [WS_METHODS.previewNavigate]: withPreviewUrl(WS_METHODS.previewNavigate),
      [WS_METHODS.previewReportStatus]: previewCommand(WS_METHODS.previewReportStatus),
      [WS_METHODS.previewResize]: previewCommand(WS_METHODS.previewResize),
      [WS_METHODS.previewRefresh]: previewCommand(WS_METHODS.previewRefresh),
      [WS_METHODS.previewClose]: previewCommand(WS_METHODS.previewClose),
      [WS_METHODS.previewList]: previewCommand(WS_METHODS.previewList),
      [WS_METHODS.subscribePreviewEvents]: previewEvents,
      [WS_METHODS.previewAutomationConnect]: previewAutomation,
      [WS_METHODS.previewAutomationRespond]: forward(
        WS_METHODS.previewAutomationRespond,
        (_request: object, _message, cause) => cause,
      ),
      [WS_METHODS.previewAutomationFocusHost]: forward(
        WS_METHODS.previewAutomationFocusHost,
        (_request: object, _message, cause) => cause,
      ),
      [WS_METHODS.subscribeDiscoveredLocalServers]: localServers,
      [WS_METHODS.subscribeDeviceState]: deviceState,
      ...Object.fromEntries(
        [
          WS_METHODS.deviceList,
          WS_METHODS.deviceConfigure,
          WS_METHODS.deviceTestHost,
          WS_METHODS.deviceEasAccount,
          WS_METHODS.deviceSimlockIdentity,
          WS_METHODS.deviceOpen,
          WS_METHODS.deviceClose,
          WS_METHODS.deviceShutdown,
          WS_METHODS.deviceDetail,
          WS_METHODS.deviceAction,
        ].map((tag) => [tag, deviceCommand(tag)]),
      ),
      ...Object.fromEntries(
        [
          WS_METHODS.clusterStatus,
          WS_METHODS.clusterInvite,
          WS_METHODS.clusterJoin,
          WS_METHODS.clusterRemove,
          WS_METHODS.clusterUpdate,
        ].map((tag) => [tag, clusterCommand(tag)]),
      ),
      [WS_METHODS.scheduledTasksList]: scheduledTaskCommand(WS_METHODS.scheduledTasksList),
      [WS_METHODS.scheduledTasksUpsert]: scheduledTaskCommand(WS_METHODS.scheduledTasksUpsert),
      [WS_METHODS.scheduledTasksDelete]: scheduledTaskCommand(WS_METHODS.scheduledTasksDelete),
      [WS_METHODS.scheduledTasksSetEnabled]: scheduledTaskCommand(
        WS_METHODS.scheduledTasksSetEnabled,
      ),
      [WS_METHODS.scheduledTasksRunNow]: scheduledTaskCommand(WS_METHODS.scheduledTasksRunNow),
      ...Object.fromEntries(
        [
          WS_METHODS.scheduledTasksListWebhookDeliveries,
          WS_METHODS.scheduledTasksWebhookUrl,
          WS_METHODS.scheduledTasksRotateWebhookToken,
        ].map((tag) => [tag, scheduledTaskCommand(tag)]),
      ),
      [WS_METHODS.serverRefreshProviders]: refreshProviders,
      [WS_METHODS.providerConsumeResetCredit]: consumeResetCredit,
      [WS_METHODS.serverUpdateProvider]: forward(
        WS_METHODS.serverUpdateProvider,
        (request: { readonly provider: string }, message, cause) =>
          decodeProviderUpdateError(
            cause instanceof ClusterRpcError ? cause.detail : undefined,
          ).pipe(
            Option.getOrElse(
              () =>
                new ServerProviderUpdateError({
                  provider: request.provider as ServerProviderUpdateError["provider"],
                  reason: message,
                }),
            ),
          ),
      ),
      // Usage is read from the MC's own provider transcripts.
      [WS_METHODS.serverGetUsageSummary]: forward(
        WS_METHODS.serverGetUsageSummary,
        (_request: object, message, cause) =>
          decodeUsageReadError(cause instanceof ClusterRpcError ? cause.detail : undefined).pipe(
            Option.getOrElse(() => new UsageReadError({ reason: "scanFailed", detail: message })),
          ),
      ),
      [WS_METHODS.serverRefreshUsageRates]: forward(
        WS_METHODS.serverRefreshUsageRates,
        (_request: object, _message, cause) => cause,
      ),
      // The MC pauses background work nobody in front is looking at.
      [WS_METHODS.serverReportClientActivity]: forward(
        WS_METHODS.serverReportClientActivity,
        (_request: object, _message, cause) => cause,
      ),
      [WS_METHODS.serverReportHostPowerState]: forward(
        WS_METHODS.serverReportHostPowerState,
        (_request: object, _message, cause) => cause,
      ),
      [ORCHESTRATION_V2_WS_METHODS.getArchivedShellSnapshot]: archivedShell,
      [WS_METHODS.serverSearchAcpRegistry]: acpRegistryCommand(WS_METHODS.serverSearchAcpRegistry),
      [WS_METHODS.serverPrepareAcpRegistryAgent]: acpRegistryCommand(
        WS_METHODS.serverPrepareAcpRegistryAgent,
      ),
      [WS_METHODS.serverAcceptAcpRegistryUrlAuth]: acpRegistryCommand(
        WS_METHODS.serverAcceptAcpRegistryUrlAuth,
      ),
      [WS_METHODS.serverUninstallAcpRegistryManagedBinary]: acpRegistryCommand(
        WS_METHODS.serverUninstallAcpRegistryManagedBinary,
      ),
      [WS_METHODS.serverListAcpRegistrySessions]: acpRegistryCommand(
        WS_METHODS.serverListAcpRegistrySessions,
      ),
      [WS_METHODS.serverImportAcpRegistrySession]: acpRegistryCommand(
        WS_METHODS.serverImportAcpRegistrySession,
      ),
      [WS_METHODS.serverDeleteAcpRegistrySession]: acpRegistryCommand(
        WS_METHODS.serverDeleteAcpRegistrySession,
      ),
      [WS_METHODS.serverListAcpRegistryProviders]: acpRegistryCommand(
        WS_METHODS.serverListAcpRegistryProviders,
      ),
      [WS_METHODS.serverSetAcpRegistryProvider]: acpRegistryCommand(
        WS_METHODS.serverSetAcpRegistryProvider,
      ),
      [WS_METHODS.serverDisableAcpRegistryProvider]: acpRegistryCommand(
        WS_METHODS.serverDisableAcpRegistryProvider,
      ),
      [WS_METHODS.serverLogoutAcpRegistry]: acpRegistryCommand(WS_METHODS.serverLogoutAcpRegistry),
      [WS_METHODS.assetsCreateUrl]: createAssetUrl,
      [WS_METHODS.attachmentsCreateUploadUrl]: createUploadUrl,
      [WS_METHODS.attachmentsDelete]: deleteAttachment,
      [WS_METHODS.assetsPersistChatAttachments]: persistAttachments,
      [WS_METHODS.projectsSearchEntries]: projectFiles(
        WS_METHODS.projectsSearchEntries,
        Schema.decodeUnknownOption(ProjectSearchEntriesError),
        (request: ProjectSearchEntriesInput, detail) =>
          new ProjectSearchEntriesError({
            cwd: request.cwd,
            queryLength: request.query.length,
            limit: request.limit,
            failure: "search_index_search_failed",
            detail,
          }),
      ),
      [WS_METHODS.projectsListEntries]: projectFiles(
        WS_METHODS.projectsListEntries,
        Schema.decodeUnknownOption(ProjectListEntriesError),
        (request: ProjectListEntriesInput, detail) =>
          new ProjectListEntriesError({
            cwd: request.cwd,
            failure: "directory_list_failed",
            detail,
          }),
      ),
      [WS_METHODS.projectsSearchContents]: projectFiles(
        WS_METHODS.projectsSearchContents,
        Schema.decodeUnknownOption(ProjectSearchContentsError),
        (request: ProjectSearchContentsInput, detail) =>
          new ProjectSearchContentsError({
            cwd: request.cwd,
            queryLength: request.query.length,
            limit: request.limit,
            failure: "search_index_search_failed",
            detail,
          }),
      ),
      [WS_METHODS.projectsReadFile]: projectFiles(
        WS_METHODS.projectsReadFile,
        Schema.decodeUnknownOption(ProjectReadFileError),
        (request: ProjectReadFileInput) =>
          new ProjectReadFileError({ ...request, failure: "operation_failed" }),
      ),
      [WS_METHODS.projectsWriteFile]: projectFiles(
        WS_METHODS.projectsWriteFile,
        Schema.decodeUnknownOption(ProjectWriteFileError),
        // The refusal stays in `cause`: a session without terminal access may not
        // write by full path (EnvironmentScopeRequiredError), and a client says so.
        (request: ProjectWriteFileInput, _message, cause) =>
          new ProjectWriteFileError({
            cwd: request.cwd,
            relativePath: request.relativePath,
            failure: "operation_failed",
            cause,
          }),
      ),
      [WS_METHODS.subscribeWorktreeSetup]: worktreeSetup,
      [WS_METHODS.worktreeSetupCancel]: cancelWorktreeSetup,
      [WS_METHODS.providerInstallSubscribe]: providerInstallSubscribe,
      [WS_METHODS.providerAuthSubscribe]: providerAuthSubscribe,
      [WS_METHODS.providerAuthStart]: providerAuthCommand(WS_METHODS.providerAuthStart, "start"),
      [WS_METHODS.providerAuthRespond]: providerAuthCommand(
        WS_METHODS.providerAuthRespond,
        "respond",
      ),
      [WS_METHODS.providerAuthCancel]: providerAuthCommand(WS_METHODS.providerAuthCancel, "cancel"),
      [WS_METHODS.providerAuthLogout]: providerAuthCommand(WS_METHODS.providerAuthLogout, "logout"),
      [WS_METHODS.providerAuthComplete]: providerAuthCommand(
        WS_METHODS.providerAuthComplete,
        "complete",
      ),
      [WS_METHODS.agentSessionsScan]: agentSessionCommand(WS_METHODS.agentSessionsScan),
      [WS_METHODS.agentSessionsImport]: agentSessionCommand(WS_METHODS.agentSessionsImport),
      [WS_METHODS.subscribeVcsStatus]: vcsStatus,
      [WS_METHODS.gitRunStackedAction]: runStackedAction,
      [WS_METHODS.vcsRefreshStatus]: vcsCommand(WS_METHODS.vcsRefreshStatus),
      [WS_METHODS.vcsListRefs]: vcsCommand(WS_METHODS.vcsListRefs),
      [WS_METHODS.vcsSwitchRef]: vcsCommand(WS_METHODS.vcsSwitchRef),
      [WS_METHODS.vcsCreateRef]: vcsCommand(WS_METHODS.vcsCreateRef),
      [WS_METHODS.vcsInit]: vcsCommand(WS_METHODS.vcsInit),
      [WS_METHODS.vcsPull]: vcsCommand(WS_METHODS.vcsPull),
      [WS_METHODS.vcsCreateWorktree]: vcsCommand(WS_METHODS.vcsCreateWorktree),
      [WS_METHODS.vcsRemoveWorktree]: vcsCommand(WS_METHODS.vcsRemoveWorktree),
      [WS_METHODS.gitResolvePullRequest]: vcsCommand(WS_METHODS.gitResolvePullRequest),
      [WS_METHODS.gitPreparePullRequestThread]: vcsCommand(WS_METHODS.gitPreparePullRequestThread),
      ...Object.fromEntries(PULL_REQUEST_METHODS.map((tag) => [tag, pullRequestCommand(tag)])),
      [WS_METHODS.pullRequestsSubscribeRefreshes]: pullRequestRefreshes,
      [WS_METHODS.reviewGetDiffPreview]: reviewCommand(WS_METHODS.reviewGetDiffPreview),
      [WS_METHODS.reviewGetDiffFileContents]: reviewCommand(WS_METHODS.reviewGetDiffFileContents),
      [WS_METHODS.terminalAttach]: terminalAttach,
      [WS_METHODS.subscribeTerminalMetadata]: terminalMetadata,
      [WS_METHODS.terminalOpen]: terminalCommand(WS_METHODS.terminalOpen),
      [WS_METHODS.terminalWrite]: terminalCommand(WS_METHODS.terminalWrite),
      [WS_METHODS.terminalResize]: terminalCommand(WS_METHODS.terminalResize),
      [WS_METHODS.terminalClear]: terminalCommand(WS_METHODS.terminalClear),
      [WS_METHODS.terminalRestart]: terminalCommand(WS_METHODS.terminalRestart),
      [WS_METHODS.terminalClose]: terminalCommand(WS_METHODS.terminalClose),
      // Its contract error is authorization only; a failure passes through as it came.
      [WS_METHODS.terminalList]: forward(
        WS_METHODS.terminalList,
        (_request: TerminalRequest, _message, cause) => cause,
      ),
      [WS_METHODS.serverGetSettings]: getSettings,
      [WS_METHODS.serverUpdateSettings]: updateSettings,
      [WS_METHODS.serverGetConfig]: () => initialConfig,
      [WS_METHODS.serverProbe]: () => Effect.void,
      [WS_METHODS.subscribeServerConfig]: serverConfig,
      [WS_METHODS.subscribeServerLifecycle]: serverLifecycle,
    };

    // A method with nothing of its own to do here is the MC's to answer, or to refuse: with the
    // contract's error, else in its own words. What streams needs a shape of its own.
    const asked = (tag: string, rpc: { readonly errorSchema: Schema.Top }) => {
      const decode = Schema.decodeUnknownOption(
        Schema.toCodecJson(rpc.errorSchema as Schema.Codec<unknown, unknown>),
      );
      return forward(tag, (_request: object, message, cause) =>
        decode(cause instanceof ClusterRpcError ? cause.detail : undefined).pipe(
          Option.getOrElse(() =>
            cause instanceof ClusterRpcError || cause instanceof ClusterDisconnectedError
              ? cause
              : new ClusterRpcError(message, undefined, { cause }),
          ),
        ),
      );
    };
    // Every method not served above.
    const client = new Proxy(served, {
      get(target, tag) {
        if (typeof tag !== "string") return undefined;
        const handler = target[tag];
        if (handler !== undefined) return handler;
        const rpc = WsRpcGroup.requests.get(tag);
        if (rpc !== undefined && RpcSchema.isStreamSchema(rpc.successSchema))
          return () => Stream.fail(unsupported(tag));
        return rpc === undefined ? () => Effect.fail(unsupported(tag)) : asked(tag, rpc);
      },
    }) as unknown as WsRpcProtocolClient;

    return {
      client,
      initialConfig,
      subscribeServerConfig: serverConfig,
      ready: Effect.void,
      probe: Effect.void,
      closed: Effect.never,
      mcCall,
      readSettled: (ask) =>
        Effect.tryPromise({
          try: () => readSettled(ask),
          catch: (cause) =>
            cause instanceof ClusterRpcError
              ? cause
              : new ClusterRpcError(String(cause), undefined, { cause }),
        }),
      loadEarlierThread,
      ackTerminal: (threadId, terminalId, sequence) =>
        terminalAcks.get(`${threadId}:${terminalId}`)?.(sequence),
      callEnvironment: (environmentId, method, payload) =>
        Effect.tryPromise({
          try: () => socket.call(environmentId, method, payload),
          // The cause tells a caller a lost connection from the MC's own answer.
          catch: (cause) =>
            cause instanceof ClusterRpcError
              ? cause
              : new ClusterRpcError(String(cause), undefined, { cause }),
        }),
      mcMembers,
      peerShell,
      subscribeStream,
      subscribeStoreSpace,
      subscribeAws,
      subscribePlugins,
      subscribePluginTopic,
    } satisfies RpcSession;
  });
}

/**
 * How long a new socket waits for the MC's `hello`, its only deadline: the shell
 * and threads load over it with none, however long the MC takes to build them.
 */
export const HELLO_TIMEOUT_MS = 15_000;

/**
 * Opens a protocol-3 session for a prepared connection. The socket URL carries a
 * single-use ticket, so the socket does not reconnect by itself: a drop fails
 * `closed`, and the environment supervisor reconnects with a fresh ticket.
 */
export const connectV3Session = (
  connection: PreparedConnection,
  resumes?: ThreadResumes,
  shellRows?: ShellRows,
  keepalive: Pick<ClusterSocketOptions, "pingIntervalMs" | "silentPings"> = {},
): Effect.Effect<RpcSession, ConnectionAttemptError, Scope.Scope> =>
  Effect.gen(function* () {
    const hello = yield* Deferred.make<string, ConnectionTransientError>();
    const closed = yield* Deferred.make<never, ConnectionTransientError>();
    const socket = yield* Effect.acquireRelease(
      Effect.sync(
        () =>
          new ClusterSocket({
            url: connection.socketUrl,
            reconnect: false,
            ...keepalive,
            onStatus: (status) => {
              if (status.connected && status.mc !== null) {
                Deferred.doneUnsafe(hello, Effect.succeed(status.mc));
                return;
              }
              const error = status.silent
                ? new ConnectionTransientError({
                    reason: "timeout",
                    detail: `${connection.label} stopped responding.`,
                  })
                : new ConnectionTransientError({
                    reason: "transport",
                    detail: `${connection.label} disconnected.`,
                  });
              Deferred.doneUnsafe(hello, Effect.fail(error));
              Deferred.doneUnsafe(closed, Effect.fail(error));
            },
          }),
      ),
      (socket) => Effect.sync(() => socket.close()),
    );
    yield* Deferred.await(hello).pipe(
      Effect.timeoutOrElse({
        duration: HELLO_TIMEOUT_MS,
        orElse: () =>
          Effect.fail(
            new ConnectionTransientError({
              reason: "transport",
              detail: `${connection.label} did not answer.`,
            }),
          ),
      }),
    );
    // Every environment of the cluster is reached over this one socket.
    const forEnvironment = (
      environmentId: string,
    ): Effect.Effect<RpcSession, ConnectionTransientError> =>
      makeV3Session({
        socket,
        environmentId,
        ...(resumes === undefined ? {} : { resumes }),
        ...(shellRows === undefined ? {} : { shellRows }),
      }).pipe(
        Effect.map((session): RpcSession => ({
          ...session,
          closed: Deferred.await(closed),
          busy: () => socket.busy(),
          forEnvironment,
        })),
      );
    return yield* forEnvironment(connection.environmentId);
  });
