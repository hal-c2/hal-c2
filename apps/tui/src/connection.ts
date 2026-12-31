// @effect-diagnostics anyUnknownInErrorContext:off
// @effect-diagnostics unknownInEffectCatch:off
// @effect-diagnostics globalErrorInEffectFailure:off
// @effect-diagnostics globalFetch:off
import * as NodeFS from "node:fs";

import {
  AttachmentUploadSigningKeyError,
  type ChatAttachment,
  type ClusterInvite,
  type ClusterInviteInput,
  type ClusterStatus,
  type ClusterUpdateResult,
  CommandId,
  EnvironmentId,
  type ExecutionEnvironmentDescriptor,
  type MessageId,
  MessageId as MessageIdSchema,
  type ModelSelection,
  NonNegativeInt,
  ORCHESTRATION_V2_WS_METHODS,
  type OrchestrationThread,
  type OrchestrationV2SearchThreadInput,
  type OrchestrationV2SearchThreadResult,
  type OrchestrationV2ShellSnapshot,
  type OrchestrationV2ThreadDetailSnapshot,
  PlanId,
  type ProjectId,
  ProjectId as ProjectIdSchema,
  type ProjectCloneSnapshot,
  type ProjectCreateNewResult,
  type ProjectEntry,
  type ProjectReadFileResult,
  type ProviderApprovalDecision,
  PositiveInt,
  ProviderInstanceId,
  type ProviderInteractionMode,
  type RuntimeMode,
  RuntimeRequestId,
  type GitActionProgressEvent,
  type OrchestrationMessageContext,
  type GitRunStackedActionResult,
  type GitStackedAction,
  type FilesystemBrowseResult,
  type SourceControlCloneRepositoryResult,
  type SourceControlDiscoveryResult,
  type SourceControlProviderKind,
  type SourceControlRepositoryInfo,
  type TerminalAttachStreamEvent,
  type TerminalMetadataStreamEvent,
  type TerminalRestartInput,
  type ThreadId,
  ThreadId as ThreadIdSchema,
  ThreadMoveDestination,
  type ThreadMoveInput,
  ThreadMoveResult,
  ThreadPlacement,
  type ThreadPlacementInput,
  FolderPath,
  TrimmedNonEmptyString,
  type UploadChatImageAttachment,
  type UserInputAttachments,
  type ServerConfig,
  type ServerDirectEndpoint,
  TEMPLATE_METHODS,
  type TemplateCreateAppInput,
  type TemplateCreateAppResult,
  type TemplateListResult,
  type VcsListRefsResult,
  type VcsStatusResult,
  type VcsSwitchRefResult,
  McSettingsDocument,
  NodeId,
  RunId,
  type OrchestrationV2LimitRecoveryUpdate,
  type OrchestrationV2ThreadProjection,
  TurnItemId,
  type WorktreeSetupSnapshot,
  WS_METHODS,
} from "@hal-c2/contracts";
import {
  type ConnectionAttemptError,
  ConnectionBlockedError,
  ConnectionTransientError,
  EnvironmentSupervisor,
  orchestrationProtocolCompatibilityError,
  type PreparedConnection,
  PrimaryConnectionTarget,
  retryDelay,
  retryWithBackoff,
  type SupervisorConnectionState,
} from "@hal-c2/client-runtime/connection";
import {
  archiveThread as archiveThreadOp,
  cancelQueuedRun,
  editQueuedRun,
  promoteQueuedRun,
  startQueuedRun,
  createProject as createProjectOp,
  deleteThread as deleteThreadOp,
  forceStopThreadRun,
  interruptThreadTurn,
  interruptibleThreadRun,
  markThreadUnread as markThreadUnreadOp,
  mergeThreadBack as mergeThreadBackOp,
  respondToThreadApproval,
  pinThread,
  reorderActiveThread,
  respondToThreadUserInput,
  allowSandboxHost,
  resumeThreadQueue,
  resumeThreadRun,
  setThreadAutoSettle as setThreadAutoSettleOp,
  setThreadInteractionMode,
  setThreadRuntimeMode,
  settleThread as settleThreadOp,
  snoozeThread as snoozeThreadOp,
  unsnoozeThread as unsnoozeThreadOp,
  startSideChat as startSideChatOp,
  startThreadTurn,
  revertThreadCheckpoint,
  stopThreadSession,
  stopSubagent,
  stopThreadWithoutRun,
  unarchiveThread as unarchiveThreadOp,
  unsettleThread as unsettleThreadOp,
  updateThreadMetadata,
  visitThread as visitThreadOp,
} from "@hal-c2/client-runtime/operations";
import { inferProjectTitleFromPath } from "@hal-c2/client-runtime/state/projects";
import {
  mcMembers,
  mcRequest,
  peerShell,
  readSettledThreads,
  type SettledAsk,
  remoteHttpClientLayer,
  request,
  resendOnDrop,
  layerWithOptions,
  RpcSessionFactory,
  runStream,
  subscribe,
  subscribeDynamicWithSession,
} from "@hal-c2/client-runtime/rpc";
import { ShellSnapshotLoader } from "@hal-c2/client-runtime/state/shell";
import type { RpcSession } from "@hal-c2/client-runtime/rpc";
import { buildTemporaryWorktreeBranchName } from "@hal-c2/shared/git";

import { makeFeatureClient, type TuiFeatureClient } from "./featureClient.ts";
import { GitActionFailure, vcsStatusFold } from "./gitActions.logic.ts";

import { flattenModelOptions, type ModelOption } from "./models.ts";
import { EnvironmentCacheStore } from "@hal-c2/client-runtime/platform";
import {
  type EnvironmentShellState,
  makeEnvironmentShellState,
} from "@hal-c2/client-runtime/state/shell";
import {
  type EnvironmentThreadState,
  makeEnvironmentThreadState,
  ThreadHistoryController,
  threadHistoryControllerLayer,
  ThreadSnapshotLoader,
} from "@hal-c2/client-runtime/state/threads";
import type { ThreadHistoryGoal, ThreadHistoryMeta } from "@hal-c2/client-runtime/state/threads";
import * as Clock from "effect/Clock";
import * as Crypto from "effect/Crypto";
import * as DateTime from "effect/DateTime";
import * as Deferred from "effect/Deferred";
import * as Duration from "effect/Duration";
import * as Cause from "effect/Cause";
import * as Effect from "effect/Effect";
import * as Exit from "effect/Exit";
import * as Fiber from "effect/Fiber";
import * as Layer from "effect/Layer";
import * as Logger from "effect/Logger";
import * as ManagedRuntime from "effect/ManagedRuntime";
import * as Option from "effect/Option";
import * as References from "effect/References";
import * as Schema from "effect/Schema";
import * as Scope from "effect/Scope";
import * as Stream from "effect/Stream";
import * as SubscriptionRef from "effect/SubscriptionRef";
import * as NodeServices from "@effect/platform-node/NodeServices";
import type { HttpClient } from "effect/unstable/http";
import * as Socket from "effect/unstable/socket/Socket";

import { createAttachmentImageCache } from "./attachmentImages.ts";
import { makeTuiSettingsClient, type TuiSettingsClient, uploadToMc } from "./settingsClient.ts";
import { FILES_ELSEWHERE, hostedHere, type LocalPath, thisMachineId } from "./thisMachine.ts";
import { type McAddress, routeRank, type WalkFailure, walkRoutes } from "./routes.ts";
import type { ImagePreview } from "@hal-c2/opentui-image";
import {
  presentTuiShell,
  presentTuiThread,
  type TuiShellSnapshot as OrchestrationShellSnapshot,
} from "./orchestrationV2Adapter.ts";
import type { PartialTurn } from "./timeline.ts";

/** Paging state for a live thread's older history, as the chat view renders it. */
export interface TuiThreadPage {
  readonly hasMore: boolean;
  readonly loadingOlder: boolean;
  /** The turn the loaded history starts inside; the rest of it loads when it is asked for. */
  readonly partialTurn?: PartialTurn | null;
  /** Why the last request for earlier turns failed, until the next one starts. */
  readonly error?: string | null;
  /** Why the thread's MC cannot be reached (it left the cluster); the cluster client says so. */
  readonly unreachable?: string | null;
  /** The MC still sends what the thread missed while this client was away. */
  readonly catchingUp?: boolean;
}

export function historyToPage(
  history: ThreadHistoryMeta,
  runs: OrchestrationV2ThreadProjection["runs"],
): TuiThreadPage {
  const partial = history.partialRun;
  // A rolled back run is not shown, however much of it is loaded.
  const run =
    partial && runs.find((held) => held.id === partial.runId && held.status !== "rolled_back");
  return {
    hasMore: history.hasMoreHistory,
    loadingOlder: history.loading,
    partialTurn: run
      ? {
          turnId: run.id,
          missing: partial.missingItems,
          startedAt: run.startedAt === null ? null : DateTime.formatIso(run.startedAt),
        }
      : null,
    error: history.error,
  };
}

/**
 * Connection inputs the entry provides from `mcDiscovery.ts`: the MC's access
 * token or a paired session, and `mintSocketUrl`, which returns a
 * freshly-ticketed `ws(s)://…/ws?wsTicket=…` URL on every (re)connect.
 */
export interface TuiOptions {
  /** Origin of the MC, e.g. `http://127.0.0.1:5733`. */
  readonly origin: string;
  /** Long-lived bearer token used for HTTP authorization on the connection. */
  readonly bearerToken: string;
  /** Mint a fresh, fully-formed websocket URL (with a short-lived ticket) at an address. */
  readonly mintSocketUrl: (at: McAddress) => Promise<string>;
  /** File the Effect runtime logs to (Ink owns stdout, so never log there). */
  readonly logPath: string;
  /** Longest pause before the first retry after a drop (1 second); later ones back off from it. */
  readonly reconnectDelay?: Duration.Input;
  /**
   * What the MC at an address says of itself, read before every retry and before another
   * address is used: one on a protocol this client does not speak is not connected to until
   * that changes, and one of another environment is not sent the session.
   */
  readonly describe?: (at: McAddress) => Promise<ExecutionEnvironmentDescriptor>;
  /**
   * Every address of the environment, the nearest first, as they are now. A retry tries them
   * all, and a connection over one moves to a nearer one that answers. Only `origin` without.
   */
  readonly routes?: () => ReadonlyArray<McRoute>;
  /** Called with the address of each connection before anything uses it. */
  readonly onRoute?: (at: McRoute) => void;
  /** Called with the addresses the MC reports over a connection. */
  readonly onEndpoints?: (at: McRoute, endpoints: ReadonlyArray<ServerDirectEndpoint>) => void;
  /** The MC's environment id from its descriptor; a protocol-3 session addresses it. */
  readonly environmentId: string;
  /** The MC's wire protocol from its descriptor. */
  readonly orchestrationProtocolVersion?: number | undefined;
  /** How often the socket pings the MC (25 seconds); tests shorten it. */
  readonly pingIntervalMs?: number | undefined;
  /** Pings in a row the MC may leave unanswered before the socket is given up (2). */
  readonly silentPings?: number | undefined;
  /**
   * The runtime of the MC this one is reached through: a cluster member's runtime
   * follows that runtime's connection, over its socket, instead of opening its own.
   */
  readonly via?: TuiRuntime | undefined;
}

const TUI_LABEL = "HAL-C2";
const RECONNECT_DELAY = Duration.seconds(1);
/** A connection that held this long was a good one: the waits start over after it. */
const STEADY_AFTER_MS = 30_000;
/** How often a connection looks for a nearer address. */
const NEARER_EVERY_MS = 60_000;
/** The longest a nearer address that keeps silent goes unasked, up from two minutes. */
const NEARER_AT_MOST_MS = 30 * 60_000;
/** How long the connection left for a nearer one stays, and how often it is looked at after that. */
const HANDOVER_MS = 60_000;
/** The longest it stays for a command that is still running, such as a push with a long hook. */
const HANDOVER_AT_MOST_MS = 60 * 60_000;

/** Trim a free-text field, returning a branded value or null when empty. */
const toNullableTrimmed = (value: string | null) => {
  const trimmed = value?.trim() ?? "";
  return trimmed.length > 0 ? TrimmedNonEmptyString.make(trimmed) : null;
};

/** A message's own ids: sent again under them, the MC answers as it did the first time. */
export interface TuiSendIds {
  readonly messageId: string;
  readonly commandId: string;
}

/** Whether a request failed because the connection went away, so the MC may have acted on it. */
export function connectionWasLost(error: unknown): boolean {
  for (let cause = error; cause instanceof Error; cause = cause.cause) {
    if (cause.name === "EnvironmentRpcUnavailableError") return true;
    if (saysLost(cause.message)) return true;
    // The request for an upload address keeps only the text of what went wrong.
    if (isUploadAddressError(cause) && saysLost(cause.cause)) return true;
  }
  return false;
}

const isUploadAddressError = Schema.is(AttachmentUploadSigningKeyError);
const saysLost = (said: unknown) => said === "disconnected" || said === "not connected";

/**
 * Why the MC gave no address for an upload, in its own words: the error itself always
 * talks of a signing key, whatever the MC said (`cause`).
 */
function uploadAddressError(error: unknown): unknown {
  if (!isUploadAddressError(error)) return error;
  const said = error.cause instanceof Error ? error.cause.message : error.cause;
  return typeof said === "string" && said ? new Error(said, { cause: error }) : error;
}

export interface TuiCreateThreadInput {
  /** The id a pull request was checked out for, so the MC links it to the thread; else a new one. */
  readonly threadId?: ThreadId | undefined;
  readonly projectId: ProjectId;
  readonly projectCwd: string;
  readonly title: string;
  readonly modelSelection: ModelSelection;
  readonly firstMessage: string;
  readonly context?: OrchestrationMessageContext | undefined;
  readonly attachments: ReadonlyArray<ChatAttachment | UploadChatImageAttachment>;
  /** Set (with `threadId`) by a caller that asks again after a lost connection. */
  readonly ids?: TuiSendIds | undefined;
  readonly runtimeMode: RuntimeMode;
  readonly interactionMode: ProviderInteractionMode;
  readonly branch: string | null;
  readonly worktreePath: string | null;
  readonly createWorktree: boolean;
  readonly startFromOrigin: boolean;
  /** The plan this thread implements; the MC marks it implemented there. */
  readonly sourceProposedPlan?: { readonly threadId: ThreadId; readonly planId: string };
}

export function buildThreadReplyTurn(input: {
  readonly thread: Pick<OrchestrationThread, "id" | "runtimeMode" | "interactionMode">;
  readonly messageId: MessageId;
  readonly text: string;
  readonly attachments: ReadonlyArray<ChatAttachment | UploadChatImageAttachment>;
  readonly modelSelection?: ModelSelection;
  readonly selectionBase?: number;
  readonly context?: OrchestrationMessageContext;
  /**
   * "queue" waits for the running turn, as the desktop's "Queue after this turn" does;
   * "steer" joins it whatever the MC's follow-up setting says.
   */
  readonly dispatchMode?: "queue" | "steer";
  /** Start a new provider conversation with this message (the MC reports `threadFreshSessions`). */
  readonly freshSession?: boolean;
  readonly compactFirst?: boolean;
}) {
  return {
    threadId: input.thread.id,
    message: {
      messageId: input.messageId,
      role: "user" as const,
      text: input.text,
      attachments: [...input.attachments],
      ...(input.context ? { context: input.context } : {}),
    },
    runtimeMode: input.thread.runtimeMode,
    interactionMode: input.thread.interactionMode,
    ...(input.dispatchMode ? { dispatchMode: input.dispatchMode } : {}),
    ...(input.freshSession ? { freshSession: true } : {}),
    ...(input.compactFirst ? { compactFirst: true } : {}),
    ...(input.modelSelection ? { modelSelection: input.modelSelection } : {}),
    ...(input.modelSelection && input.selectionBase !== undefined
      ? { selectionBase: input.selectionBase }
      : {}),
  };
}

/** Build the web-compatible, server-cleaned-up bootstrap for a thread's first turn. */
export function buildThreadCreationBootstrap(
  input: TuiCreateThreadInput,
  createdAt: string,
  worktreeBranch: string | null,
) {
  if (input.createWorktree && (!input.branch?.trim() || !worktreeBranch?.trim())) {
    throw new Error("A base branch is required to create a worktree");
  }
  return {
    createThread: {
      projectId: input.projectId,
      title: TrimmedNonEmptyString.make(input.title),
      modelSelection: input.modelSelection,
      runtimeMode: input.runtimeMode,
      interactionMode: input.interactionMode,
      branch: toNullableTrimmed(input.branch),
      worktreePath: input.worktreePath?.trim() ? FolderPath.make(input.worktreePath) : null,
      createdAt,
    },
    ...(input.createWorktree && input.branch && worktreeBranch
      ? {
          prepareWorktree: {
            projectCwd: FolderPath.make(input.projectCwd),
            baseBranch: TrimmedNonEmptyString.make(input.branch),
            branch: TrimmedNonEmptyString.make(worktreeBranch),
            ...(input.startFromOrigin ? { startFromOrigin: true } : {}),
          },
          runSetupScript: true,
        }
      : {}),
  };
}

const CONNECTING_STATE: SupervisorConnectionState = {
  desired: true,
  network: "online",
  phase: "connecting",
  stage: "opening",
  attempt: 1,
  generation: 0,
  lastFailure: null,
  retryAt: null,
};

/** Whether the MC turned this client's session down, which asking again does not change. */
const refusesSession = (error: unknown): boolean => {
  const { _tag, status } = (error ?? {}) as { _tag?: unknown; status?: unknown };
  return (
    _tag === "EnvironmentAuthInvalidError" ||
    _tag === "EnvironmentHttpUnauthorizedError" ||
    (_tag === "RemoteEnvironmentAuthUndeclaredStatusError" && (status === 401 || status === 403))
  );
};

const isAttemptError = Schema.is(Schema.Union([ConnectionBlockedError, ConnectionTransientError]));

/** Why an attempt failed, as the connection state holds it. */
const attemptError = (error: unknown): ConnectionAttemptError => {
  if (isAttemptError(error)) return error;
  if (refusesSession(error)) {
    return new ConnectionBlockedError({
      reason: "authentication",
      detail: `${TUI_LABEL} no longer accepts this client. Pair it again.`,
    });
  }
  return new ConnectionTransientError({
    reason: "endpoint-unavailable",
    detail: error instanceof Error && error.message ? error.message : String(error),
  });
};

/** An address of the environment; a lower `rank` is nearer. */
export interface McRoute extends McAddress {
  readonly rank: number;
}

/** A session with what it was opened over: an address, or the home MC's session. */
interface Opened {
  readonly session: RpcSession;
  readonly prepared: Option.Option<PreparedConnection>;
  readonly scope: Scope.Closeable;
  readonly at?: McRoute;
  readonly over?: RpcSession;
}

/**
 * Why no address could be used. A session the MC turned down waits for the user, unless an
 * address that signs in with another one may still answer.
 */
const walkError = (failures: WalkFailure<McRoute, ConnectionAttemptError>) => {
  const passing = failures.filter(({ error }) => error._tag === "ConnectionTransientError");
  const blocked = failures.find(
    ({ route, error }) =>
      error._tag === "ConnectionBlockedError" &&
      !passing.some((other) => other.route.bearerToken !== route.bearerToken),
  );
  return (blocked ?? passing[0] ?? failures[0]!).error;
};

/**
 * A minimal {@link EnvironmentSupervisor} for the TUI. It maintains a single
 * connection to the MC, re-minting a fresh websocket URL on every (re)connect
 * attempt via the host-provided `mintSocketUrl`, and drives the
 * `client-runtime` RPC client and reducers. Given the `home` MC's supervisor, it
 * opens no connection of its own: each of home's sessions reaches this environment.
 *
 * Failed attempts back off (`retryDelay`). One the MC turned down is "blocked": a protocol
 * this client does not speak is only looked at again, and a refused session waits for the
 * user (`retryNow`, or pairing again).
 *
 * The MC is only sent the session after it named its environment: at the first attempt the
 * caller has just asked it, and every later one asks again (`describe`).
 */
export const makeTuiSupervisor = (
  options: Omit<TuiOptions, "logPath" | "via">,
  home?: EnvironmentSupervisor["Service"],
) =>
  Effect.gen(function* () {
    const factory = yield* RpcSessionFactory;
    const { origin, bearerToken } = options;
    const start: McRoute = { origin, bearerToken, rank: routeRank(origin) };
    const environmentId = EnvironmentId.make(options.environmentId);

    const target = new PrimaryConnectionTarget({
      environmentId,
      label: TUI_LABEL,
      httpBaseUrl: origin,
      wsBaseUrl: origin,
    });

    const sessionRef = yield* SubscriptionRef.make<Option.Option<RpcSession>>(Option.none());
    const stateRef = yield* SubscriptionRef.make<SupervisorConnectionState>(CONNECTING_STATE);
    const preparedRef = yield* SubscriptionRef.make<Option.Option<PreparedConnection>>(
      Option.none(),
    );

    let attempt = 1;
    let generation = 0;
    let connectedAt: number | null = null;
    /** Set while a failed connection waits for its next attempt; completing it ends the wait. */
    let waiting: Deferred.Deferred<void> | null = null;

    const connected = ({ session, prepared }: Opened) =>
      Effect.gen(function* () {
        connectedAt = yield* Clock.currentTimeMillis;
        generation += 1;
        yield* SubscriptionRef.set(preparedRef, prepared);
        yield* SubscriptionRef.set(sessionRef, Option.some(session));
        yield* SubscriptionRef.set(stateRef, {
          ...CONNECTING_STATE,
          phase: "connected",
          stage: null,
          attempt,
          generation,
        });
      });

    /** Opens a session in a scope of its own, which ends with the attempt's at the latest. */
    const opening = <R>(open: Effect.Effect<Omit<Opened, "scope">, unknown, R>) =>
      Effect.gen(function* () {
        const scope = yield* Scope.fork(yield* Effect.scope);
        const opened = yield* open.pipe(
          Scope.provide(scope),
          Effect.onError(() => Scope.close(scope, Exit.void)),
        );
        return { ...opened, scope };
      });

    /** Closes a connection that was left, once what was asked over it is answered. */
    const leaving = ({ session, scope }: Opened) =>
      Effect.gen(function* () {
        for (let waited = 0; waited < HANDOVER_AT_MOST_MS; waited += HANDOVER_MS) {
          yield* Effect.sleep(HANDOVER_MS);
          if (!session.busy?.()) break;
        }
        yield* Scope.close(scope, Exit.void);
      });

    /**
     * Holds a connection until it closes. One `successor` opens takes its place without a
     * gap: consumers move to the new session, and the old one closes behind them.
     */
    const holding = <R>(
      first: Opened,
      successor: (held: Opened) => Effect.Effect<Opened, never, R>,
    ) =>
      Effect.gen(function* () {
        for (let held = first; ;) {
          yield* connected(held);
          // `closed` fails when the socket drops; that unwinds the attempt's scope.
          const next = yield* Effect.raceFirst(held.session.closed, successor(held));
          yield* Effect.forkScoped(leaving(held));
          held = next;
        }
      });

    const routes = () => {
      const known = options.routes?.() ?? [];
      return known.length > 0 ? known : [start];
    };

    /** The protocol of the MC at an address, once it said it is this environment's. */
    const check = (at: McRoute) =>
      Effect.gen(function* () {
        const { describe } = options;
        if (describe === undefined) return options.orchestrationProtocolVersion;
        const said = yield* Effect.tryPromise({ try: () => describe(at), catch: attemptError });
        if (said.environmentId !== environmentId) {
          return yield* new ConnectionTransientError({
            reason: "endpoint-unavailable",
            detail: `Another environment now answers at ${at.origin}.`,
          });
        }
        const blocked = orchestrationProtocolCompatibilityError(said);
        if (blocked !== null) return yield* blocked;
        return said.orchestrationProtocolVersion;
      });

    /** When a nearer address that was silent is asked again, by origin, and the wait after that. */
    const quiet = new Map<string, { readonly until: number; readonly wait: number }>();

    const openAt = (at: McRoute, protocol: number | undefined) =>
      opening(
        Effect.gen(function* () {
          const socketUrl = yield* Effect.tryPromise({
            try: () => options.mintSocketUrl(at),
            catch: (cause) => cause,
          });
          const prepared: PreparedConnection = {
            environmentId,
            label: TUI_LABEL,
            httpBaseUrl: at.origin,
            socketUrl,
            httpAuthorization: { _tag: "Bearer", token: at.bearerToken },
            target,
            ...(protocol === undefined ? {} : { orchestrationProtocolVersion: protocol }),
          };
          const session = yield* factory.connect(prepared);
          yield* session.ready;
          quiet.delete(at.origin);
          options.onRoute?.(at);
          const { onEndpoints } = options;
          if (onEndpoints !== undefined) {
            // Each whole config the MC sends says its addresses as they are then.
            yield* session.subscribeServerConfig({}).pipe(
              Stream.runForEach((event) =>
                Effect.sync(() => {
                  const reported = event.type === "snapshot" && event.config.directEndpoints;
                  if (reported) onEndpoints(at, reported);
                }),
              ),
              Effect.ignoreCause,
              Effect.forkScoped,
            );
          }
          return { session, prepared: Option.some(prepared), at };
        }),
      ).pipe(Effect.mapError(attemptError));

    /** A connection over a nearer address than the one in use, whenever one answers. */
    const nearer = ({ at }: Opened) =>
      Effect.gen(function* () {
        if (options.routes === undefined) return yield* Effect.never;
        for (;;) {
          yield* Effect.sleep(NEARER_EVERY_MS);
          const now = yield* Clock.currentTimeMillis;
          const due = routes().filter(
            ({ origin, rank }) =>
              rank < at!.rank && origin !== at!.origin && now >= (quiet.get(origin)?.until ?? 0),
          );
          const walked = yield* Effect.result(walkRoutes(due, { probe: check, use: openAt }));
          if (walked._tag === "Success") return walked.success;
          for (const { route } of walked.failure) {
            const wait = Math.min(
              (quiet.get(route.origin)?.wait ?? NEARER_EVERY_MS) * 2,
              NEARER_AT_MOST_MS,
            );
            quiet.set(route.origin, { until: now + wait, wait });
          }
        }
      });

    /** The last walk left silent addresses out: this one waits for them, as one may only be slow. */
    let leftSilent = false;
    const runConnection = Effect.gen(function* () {
      const known = routes();
      const waits = leftSilent;
      leftSilent = false;
      const first =
        generation === 0 && attempt === 1
          ? yield* openAt(start, options.orchestrationProtocolVersion)
          : yield* walkRoutes(known, {
              probe: check,
              use: openAt,
              ends: (error) =>
                error._tag === "ConnectionBlockedError" && error.reason === "unsupported",
              soonAgain: (error) => !waits && error._tag === "ConnectionTransientError",
            }).pipe(
              Effect.mapError((failures) => {
                leftSilent = !waits && failures.length < known.length;
                return walkError(failures);
              }),
            );
      return yield* holding(first, nearer);
    });

    // A cluster member: a session for this environment over each of the home MC's.
    const followConnection = (via: EnvironmentSupervisor["Service"]) => {
      const homeSessions = SubscriptionRef.changes(via.session).pipe(
        Stream.filter(Option.isSome),
        Stream.map((value) => value.value),
      );
      const nextHome = (last?: RpcSession) =>
        homeSessions.pipe(
          Stream.filter((session) => session !== last),
          Stream.runHead,
          Effect.map(Option.getOrThrow),
        );
      const openOver = (homeSession: RpcSession) =>
        opening(
          Effect.gen(function* () {
            const homePrepared = yield* SubscriptionRef.get(via.prepared);
            const prepared = Option.map(homePrepared, (home) => ({
              ...home,
              environmentId,
              target,
            }));
            if (homeSession.forEnvironment === undefined) {
              return yield* Effect.fail(new Error("the MC does not reach other environments"));
            }
            const session = yield* homeSession
              .forEnvironment(environmentId)
              .pipe(Effect.raceFirst(homeSession.closed));
            yield* session.ready;
            return { session, prepared, over: homeSession };
          }),
        );
      return Effect.gen(function* () {
        const first = yield* openOver(yield* nextHome());
        // Home moved to a nearer address: so does this. One that cannot waits for the old to close.
        return yield* holding(first, ({ over }) =>
          nextHome(over).pipe(
            Effect.flatMap(openOver),
            Effect.catchCause(() => Effect.never),
          ),
        );
      });
    };

    // What a member cannot wait out: home reconnecting, or a machine of the cluster coming back.
    const homeNews =
      home === undefined
        ? Effect.never
        : Stream.merge(
            SubscriptionRef.changes(home.session).pipe(Stream.drop(1)),
            mcMembers.pipe(Stream.provideService(EnvironmentSupervisor, home)),
          ).pipe(Stream.runHead, Effect.asVoid);

    const loop = Effect.gen(function* () {
      let logged = "";
      for (;;) {
        const error = yield* Effect.scoped(
          home === undefined ? runConnection : followConnection(home),
        ).pipe(Effect.catchDefect(Effect.fail), Effect.flip, Effect.map(attemptError));
        const now = yield* Clock.currentTimeMillis;
        const dropped = connectedAt !== null;
        if (connectedAt !== null && now - connectedAt >= STEADY_AFTER_MS) attempt = 1;
        connectedAt = null;
        if (dropped || error.detail !== logged) yield* Effect.logWarning(error.detail);
        logged = error.detail;

        const refused = error._tag === "ConnectionBlockedError" && error.reason !== "unsupported";
        const delay = yield* retryDelay(options.reconnectDelay ?? RECONNECT_DELAY, attempt - 1);
        attempt += 1;
        waiting = yield* Deferred.make<void>();
        yield* SubscriptionRef.set(sessionRef, Option.none());
        yield* SubscriptionRef.set(stateRef, {
          ...CONNECTING_STATE,
          phase: error._tag === "ConnectionBlockedError" ? "blocked" : "backoff",
          stage: null,
          attempt,
          generation,
          lastFailure: error,
          retryAt: refused ? null : now + Duration.toMillis(delay),
        });
        yield* (refused ? Effect.never : Effect.sleep(delay)).pipe(
          Effect.raceFirst(Deferred.await(waiting)),
          Effect.raceFirst(homeNews),
        );
        waiting = null;
        yield* SubscriptionRef.set(stateRef, {
          ...CONNECTING_STATE,
          attempt,
          generation,
          lastFailure: error,
        });
      }
    });

    yield* Effect.forkScoped(loop);

    return EnvironmentSupervisor.of({
      target,
      state: stateRef,
      session: sessionRef,
      prepared: preparedRef,
      connect: Effect.void,
      disconnect: Effect.void,
      retryNow: Effect.suspend(() =>
        waiting === null
          ? (home?.retryNow ?? Effect.void)
          : Effect.asVoid(Deferred.succeed(waiting, undefined)),
      ),
    });
  });

/** Why the MC does not take this client, while that stands; null when it is only out of reach. */
const refusalOf = (state: SupervisorConnectionState): string | null =>
  state.lastFailure?._tag === "ConnectionBlockedError" ? state.lastFailure.detail : null;

/**
 * Maps supervisor states to the phase the UI shows: "connecting" until the first
 * connection, "reconnecting" whenever it is lost after that.
 */
export function connectionPhases(): (state: SupervisorConnectionState) => TuiConnectionPhase {
  let connectedOnce = false;
  return (state) => {
    if (state.phase === "connected") {
      connectedOnce = true;
      return "connected";
    }
    return connectedOnce ? "reconnecting" : "connecting";
  };
}

/** Effect-side logger that never touches stdout (Ink owns the screen). */
const fileLoggerLayer = (logPath: string) =>
  Logger.layer([
    Logger.formatJson.pipe(
      Logger.map((line: string) => {
        try {
          NodeFS.appendFileSync(logPath, `${line}\n`);
        } catch {
          // Logging must never crash the UI.
        }
      }),
    ),
  ]);

export type TuiRuntime = ManagedRuntime.ManagedRuntime<
  | EnvironmentSupervisor
  | Crypto.Crypto
  | EnvironmentCacheStore
  | ThreadSnapshotLoader
  | ShellSnapshotLoader
  | ThreadHistoryController
  | HttpClient.HttpClient,
  never
>;

/**
 * An in-memory {@link EnvironmentCacheStore}. The web persists the orchestration
 * cache to IndexedDB; the Bun TUI subprocess has no cache dir, so we back it with
 * a `Map`. That still gives within-session persistence — an LRU-evicted thread
 * re-opens instantly from this cache before its live subscription re-establishes.
 */
const inMemoryCacheStoreLayer = Layer.sync(EnvironmentCacheStore, () => {
  // Threads are cached as detail SNAPSHOTS ({ snapshotSequence, thread }) so a
  // cache hit can resume live sync from the right projection sequence.
  const threads = new Map<string, OrchestrationV2ThreadDetailSnapshot>();
  const shells = new Map<string, OrchestrationV2ShellSnapshot>();
  const serverConfigs = new Map<string, ServerConfig>();
  const vcsRefs = new Map<string, VcsListRefsResult>();
  const threadKey = (environmentId: string, threadId: string) =>
    `${environmentId}\u0000${threadId}`;
  return EnvironmentCacheStore.of({
    loadShell: (environmentId) => Effect.succeed(Option.fromUndefinedOr(shells.get(environmentId))),
    saveShell: (environmentId, snapshot) =>
      Effect.sync(() => {
        shells.set(environmentId, snapshot);
      }),
    loadThread: (environmentId, threadId) =>
      Effect.succeed(Option.fromUndefinedOr(threads.get(threadKey(environmentId, threadId)))),
    saveThread: (environmentId, snapshot) =>
      Effect.sync(() => {
        threads.set(threadKey(environmentId, snapshot.projection.thread.id), snapshot);
      }),
    removeThread: (environmentId, threadId) =>
      Effect.sync(() => {
        threads.delete(threadKey(environmentId, threadId));
      }),
    loadServerConfig: (environmentId) =>
      Effect.succeed(Option.fromUndefinedOr(serverConfigs.get(environmentId))),
    saveServerConfig: (environmentId, config) =>
      Effect.sync(() => {
        serverConfigs.set(environmentId, config);
      }),
    loadVcsRefs: (environmentId, cwd) =>
      Effect.succeed(Option.fromUndefinedOr(vcsRefs.get(`${environmentId}\u0000${cwd}`))),
    saveVcsRefs: (environmentId, cwd, refs) =>
      Effect.sync(() => {
        vcsRefs.set(`${environmentId}\u0000${cwd}`, refs);
      }),
    removeVcsRefs: (environmentId, cwd) =>
      Effect.sync(() => {
        vcsRefs.delete(`${environmentId}\u0000${cwd}`);
      }),
    clearVcsRefs: (environmentId) =>
      Effect.sync(() => {
        for (const key of vcsRefs.keys()) {
          if (key.startsWith(`${environmentId}\u0000`)) vcsRefs.delete(key);
        }
      }),
    clear: (environmentId) =>
      Effect.sync(() => {
        shells.delete(environmentId);
        serverConfigs.delete(environmentId);
        for (const key of vcsRefs.keys()) {
          if (key.startsWith(`${environmentId}\u0000`)) vcsRefs.delete(key);
        }
        for (const key of threads.keys()) {
          if (key.startsWith(`${environmentId}\u0000`)) threads.delete(key);
        }
      }),
  });
});

/**
 * Assemble a self-contained runtime that provides {@link EnvironmentSupervisor}
 * and {@link Crypto.Crypto} so the UI can issue RPC requests and subscriptions
 * without knowing anything about Effect layers.
 */
export function buildTuiRuntime(options: TuiOptions): TuiRuntime {
  const services = Layer.mergeAll(
    NodeServices.layer,
    Layer.succeed(References.MinimumLogLevel, "Warn"),
    fileLoggerLayer(options.logPath),
  );

  const rpcLayer = layerWithOptions({
    ...(options.pingIntervalMs === undefined ? {} : { pingIntervalMs: options.pingIntervalMs }),
    ...(options.silentPings === undefined ? {} : { silentPings: options.silentPings }),
  }).pipe(Layer.provide(Socket.layerWebSocketConstructorGlobal));

  const { via } = options;
  const supervisor =
    via === undefined
      ? makeTuiSupervisor(options)
      : Effect.promise(() => via.runPromise(EnvironmentSupervisor)).pipe(
          Effect.flatMap((home) => makeTuiSupervisor(options, home)),
        );
  const supervisorLayer = Layer.effect(EnvironmentSupervisor, supervisor).pipe(
    Layer.provideMerge(rpcLayer),
    Layer.provideMerge(services),
  );

  // Both snapshots come over the socket, and so do older thread pages (the
  // thread's window grows on its subscription), so the HTTP loaders answer
  // `unavailable` and `none`. The history controller serializes the page requests.
  const snapshotLoaders = Layer.mergeAll(
    Layer.succeed(
      ThreadSnapshotLoader,
      ThreadSnapshotLoader.of({ load: () => Effect.succeed({ _tag: "unavailable" }) }),
    ),
    threadHistoryControllerLayer,
    Layer.succeed(ShellSnapshotLoader, ShellSnapshotLoader.of({ load: () => Effect.succeedNone })),
  ).pipe(Layer.provideMerge(remoteHttpClientLayer(globalThis.fetch)));

  const runtimeLayer = Layer.mergeAll(supervisorLayer, inMemoryCacheStoreLayer, snapshotLoaders);

  return ManagedRuntime.make(runtimeLayer) as unknown as TuiRuntime;
}

// ── Imperative client surface consumed by the UI components ────────────────

/** Where the loopback connection is: first connect, live, or retrying after a drop. */
export type TuiConnectionPhase = "connecting" | "connected" | "reconnecting";

/** A workspace file as `readFile` reads it. */
export interface TuiFileText {
  readonly contents: string;
  readonly truncated: boolean;
  /** Where it is: its path in the workspace, or the whole one when it is outside (`~/` written out). */
  readonly path?: string;
}

/**
 * Whether a refused read says there is no such file. The MC sends no code of its own for
 * that: its `operation_failed` message ends with the system's (`HalC2.Workspace.stat/2`).
 */
const isMissingFile = (error: unknown): boolean =>
  typeof error === "object" &&
  error !== null &&
  "failure" in error &&
  error.failure === "operation_failed" &&
  "message" in error &&
  /: (enoent|enotdir)$/.test(String(error.message));

/** Whose something is that the merged list names (`TuiClient.machineOf`). */
export interface MachineOfKey {
  readonly client: TuiClient;
  /** What its own MC calls it. */
  readonly id: string;
  /** The machine, or null for the one this client is paired with. */
  readonly machine: {
    readonly id: string;
    readonly label: string;
    readonly online: boolean;
  } | null;
}

/** What adding a project asks of the machine it is added on. */
export type ProjectAdder = Pick<
  TuiClient,
  | "browseFilesystem"
  | "discoverSourceControl"
  | "lookupRepository"
  | "cloneRepository"
  | "createProject"
  | "createNewProject"
  | "listTemplates"
  | "createAppFromTemplate"
  | "getServerConfig"
>;

/** The threads with a message that has the words searched for, each with the words around them. */
export interface MessageSearch {
  readonly matches: ReadonlyArray<{
    readonly threadId: string;
    readonly snippet: string;
    /** Whose message it is and when it was written, which is all the MC says of which one. */
    readonly source?: string;
    readonly messageCreatedAt?: string | null;
  }>;
  /** The machines that could not be searched, by name. */
  readonly unasked: ReadonlyArray<string>;
}

export interface TuiClient extends TuiFeatureClient, TuiSettingsClient {
  readonly hostPlatform: NodeJS.Platform;
  /**
   * Live connection phase (emits the current one first), with why the MC refuses this
   * client while it does (another protocol, a revoked session). Returns an unsubscribe fn.
   */
  readonly subscribeConnection: (
    onPhase: (phase: TuiConnectionPhase, refusal: string | null) => void,
  ) => () => void;
  /** Tries a lost connection again at once instead of at its next retry. */
  readonly retryNow: () => void;
  /** Told when a machine of this machine's cluster joins, leaves, goes offline or comes back. */
  readonly subscribeCluster: (onChange: () => void) => () => void;
  /**
   * The projects and threads of another machine of the cluster as this machine's MC last heard
   * them, also while that machine is away.
   */
  readonly subscribePeerShell: (
    environmentId: string,
    onSnapshot: (snapshot: OrchestrationShellSnapshot) => void,
  ) => () => void;
  /**
   * Says which project the draft on screen is in, null once it closes. In a
   * cluster a checkout path several machines have is then read on that
   * project's machine (clusterClient.ts).
   */
  readonly viewProject: (projectId: string | null) => void;
  readonly browseFilesystem: (partialPath: string, cwd?: string) => Promise<FilesystemBrowseResult>;
  /**
   * The version control and hosts' tools of the machine a checkout is on, this MC's without one.
   * `projectId` says whose machine `cwd` is on: two can have the same path.
   */
  readonly discoverSourceControl: (checkout?: {
    readonly cwd: string;
    readonly projectId: string | null;
  }) => Promise<SourceControlDiscoveryResult>;
  readonly lookupRepository: (
    provider: SourceControlProviderKind,
    repository: string,
  ) => Promise<SourceControlRepositoryInfo>;
  /** This machine's cluster: who is in it, an invite for another machine, joining, removing. */
  readonly clusterStatus: () => Promise<ClusterStatus>;
  readonly clusterInvite: (input: ClusterInviteInput) => Promise<ClusterInvite>;
  readonly clusterJoin: (link: string) => Promise<ClusterStatus>;
  readonly clusterRemove: (id: string) => Promise<ClusterStatus>;
  /** Switches a machine of the cluster off, or back on, for every member; the MC keeps the choice. */
  readonly clusterSwitch: (id: string, on: boolean) => Promise<ClusterStatus>;
  /** Has every connected member on another version take the one this machine runs. */
  readonly clusterUpdate: () => Promise<ClusterUpdateResult>;
  /** The other machines of the cluster a thread could move to, and their projects. */
  readonly moveDestinations: (threadId: string) => Promise<ReadonlyArray<ThreadMoveDestination>>;
  /**
   * Move a thread to another machine. Besides `moved` the MC may answer `confirm`
   * (ask again with `confirmed`) or `choose_project` (ask again with a `projectId`).
   */
  readonly moveThread: (input: ThreadMoveInput) => Promise<ThreadMoveResult>;
  /**
   * Where the MC would start a new thread the user is starting in a project of
   * one of the cluster's machines: that same pair, or another machine's checkout.
   */
  readonly placeThread: (input: ThreadPlacementInput) => Promise<ThreadPlacement>;
  /** The MC's settings document, and the version to write it back at. */
  readonly readSettings: () => Promise<McSettings>;
  /**
   * Replace the MC's settings document. False when it changed since `version`
   * was read: read it again and reapply the edit.
   */
  readonly writeSettings: (settings: McSettings["settings"], version: number) => Promise<boolean>;
  readonly cloneRepository: (
    remoteUrl: string,
    destinationPath: string,
  ) => Promise<SourceControlCloneRepositoryResult>;
  /** Live list of every project + thread. Returns an unsubscribe fn. */
  readonly subscribeShell: (
    onSnapshot: (snapshot: OrchestrationShellSnapshot) => void,
  ) => () => void;
  /**
   * Live detail (messages, session, activities) for one thread: the one on screen, or with
   * `beside` one that is read while another is on screen.
   */
  readonly subscribeThread: (
    threadId: ThreadId,
    onThread: (thread: OrchestrationThread, page: TuiThreadPage) => void,
    options?: { readonly beside?: boolean },
  ) => () => void;
  /**
   * Reads settled threads the shell left out (`TuiShellSnapshot.settledLeftOut`) into it: the
   * next older ones of some projects, those whose title has the query, or threads by id.
   * Gives the ids of those it read.
   */
  readonly readSettledThreads: (ask: SettledAsk) => Promise<ReadonlyArray<string>>;
  /**
   * What the MC has under a thread id the list does not show, and lists it if it is an
   * older settled one the shell left out: "missing" when it has no
   * such thread or it was deleted. `environmentId` is the machine a link names ("" for none).
   * Offline, nothing answers until the MC is back: abort `signal` to stop waiting, which
   * rejects and stops following the thread.
   */
  readonly findThread: (
    threadId: ThreadId,
    environmentId: string,
    signal?: AbortSignal,
  ) => Promise<"open" | "archived" | "missing">;
  /**
   * Loads earlier turns of a live thread, in bounded pages, up to where one starts; `"run"`
   * loads only the rest of the turn the thread starts inside.
   */
  readonly loadOlderThreadTurns: (threadId: ThreadId, goal?: ThreadHistoryGoal) => boolean;
  /** Last-seen detail for a thread (from the warm cache), or null. Synchronous. */
  readonly peekThread: (threadId: ThreadId) => OrchestrationThread | null;
  /**
   * Attach to a thread terminal; raw PTY bytes are delivered via onEvent. `ack` tells the
   * MC everything up to a sequence has been handled: past 64 KiB waiting it stops sending
   * output, and sends one snapshot when told all of it was (`HalC2.Terminal.OutputWindow`).
   */
  readonly subscribeTerminal: (
    input: {
      readonly threadId: ThreadId;
      readonly terminalId: string;
      readonly cwd: string;
      readonly worktreePath: string | null;
      /** The room for it, asked at every attach: a connection that comes back attaches again. */
      readonly size: () => { readonly cols: number; readonly rows: number };
      /** The most history a snapshot replays, its newest. */
      readonly maxHistoryBytes?: number;
      /** What a shell started by this attach finds in its environment. */
      readonly env?: Readonly<Record<string, string>>;
      /** The provider instance whose own environment that shell gets too. */
      readonly providerInstanceId?: ProviderInstanceId;
      /** Asked at every attach: a shell it starts is stopped when the thread settles. */
      readonly stopsOnSettle?: () => boolean;
    },
    onEvent: (event: TerminalAttachStreamEvent, ack?: (sequence: number) => void) => void,
    /** The MC refused the attach; it is asked again when the connection comes back. */
    onRefused?: (error: unknown) => void,
  ) => () => void;
  /** Start the terminal's shell (again, when it has ended) so a command can be written to it. */
  readonly terminalOpen: (input: {
    readonly threadId: ThreadId;
    readonly terminalId: string;
    readonly cwd: string;
    readonly worktreePath: string | null;
    readonly cols: number;
    readonly rows: number;
    readonly env?: Readonly<Record<string, string>>;
    readonly providerInstanceId?: ProviderInstanceId;
    /** Whether what runs in it is stopped when the thread settles. */
    readonly stopOnSettle?: boolean;
  }) => Promise<void>;
  readonly sendReply: (
    thread: Pick<OrchestrationThread, "id" | "runtimeMode" | "interactionMode">,
    text: string,
    /** One the MC already has goes by its id. */
    attachments?: ReadonlyArray<ChatAttachment | UploadChatImageAttachment>,
    /** Only the user's pick: with none the turn runs on the thread's own selection. */
    modelSelection?: ModelSelection,
    /** The typed payloads behind the message's context references (terminal output, diff notes). */
    context?: OrchestrationMessageContext,
    /** The thread's selectionRevision the pick was made against (refused as selection-stale once moved past). */
    selectionBase?: number,
    /** Wait behind the running turn, or join it, instead of the MC's own choice. */
    dispatchMode?: "queue" | "steer",
    ids?: TuiSendIds,
    /** Start a new provider conversation with this message, with nothing handed over. */
    freshSession?: boolean,
    /** Compact the long idle conversation before it, as the user was offered. */
    compactFirst?: boolean,
  ) => Promise<number | undefined>;
  /**
   * Uploads a file for a message or an answer to name, to the MC of `machineId` (null is the
   * one this terminal is paired with), and resolves to its attachment id. `read` is asked for
   * the bytes only once that MC has taken the file's size.
   */
  readonly uploadFile: (
    machineId: string | null,
    file: { readonly name: string; readonly mimeType: string; readonly sizeBytes: number },
    read: () => Promise<Uint8Array>,
  ) => Promise<string>;
  /** Discards an upload no message or answer took. */
  readonly discardUpload: (machineId: string | null, attachmentId: string) => Promise<void>;
  /** Register a local workspace as a project and return its generated id. */
  readonly createProject: (workspaceRoot: string) => Promise<ProjectId>;
  /** Start a project from just its name, in a new folder the MC makes. */
  readonly createNewProject: (name: string) => Promise<ProjectCreateNewResult>;
  /** List bundled and installed app templates on the MC. */
  readonly listTemplates?: () => Promise<TemplateListResult>;
  /** Scaffold and register a new app project from a template + build instructions. */
  readonly createAppFromTemplate?: (
    input: TemplateCreateAppInput,
  ) => Promise<TemplateCreateAppResult>;
  /**
   * Where a project is added on the machine `environmentId` of a cluster, naming what it adds
   * as the merged list does. Absent on a client of one MC, which adds them itself.
   */
  readonly onMachine?: (environmentId: string) => ProjectAdder;
  /**
   * The machine of what the merged list calls `key` (`<environment id>:<its id>` on another
   * machine), with its client and its own id for it. Ask again before each use: a machine that
   * left and came back has a new client. Absent on a client of one MC.
   */
  readonly machineOf?: (key: string) => MachineOfKey;
  readonly createThread: (input: TuiCreateThreadInput) => Promise<ThreadId>;
  readonly implementPlan: (
    thread: Pick<OrchestrationThread, "id" | "runtimeMode">,
    planId: string,
  ) => Promise<void>;
  /**
   * Stop a thread's run and what it delegated (`run.interrupt`, `stopDelegated`):
   * `runId`, else the one `interruptibleRun` names. False when there is none: nothing is sent.
   */
  readonly interrupt: (threadId: ThreadId, runId?: string) => Promise<boolean>;
  /** Stop a worker's thread that has no run to interrupt (`run.interrupt` without a run). */
  readonly stopWithoutRun: (threadId: ThreadId) => Promise<void>;
  /** Stop one subagent the provider runs in `runId`, and nothing else (`subagent.stop`). */
  readonly stopSubagent: (threadId: ThreadId, runId: string, subagentId: string) => Promise<void>;
  /** The run an interrupt would stop now: the active run, or one with background work. */
  readonly interruptibleRun: (threadId: ThreadId) => Promise<string | null>;
  /** Force stops a run whose agent did not answer its Stop (`run.force-stop`); user only. */
  readonly forceStop: (threadId: ThreadId, runId: string) => Promise<void>;
  /** Starts a held queue again (`queue.resume`). */
  readonly resumeQueue: (threadId: ThreadId) => Promise<void>;
  /** A refusal notice's Allow: adds its host to the project's allowed hosts (`sandbox-host.allow`). */
  readonly allowSandboxHost: (threadId: ThreadId, itemId: string) => Promise<void>;
  /**
   * Send a queued message now: it joins the running turn, or stops it and runs next (the MC
   * decides which, `queued-message.promote-to-steer`); with no turn running it starts first
   * (`queued-run.start`). `activeRunId` is the thread's running turn, if any.
   */
  readonly sendQueuedNow: (
    threadId: ThreadId,
    runId: string,
    activeRunId: string | null,
  ) => Promise<void>;
  /**
   * Saves a queued message's new text in its place in line (`queued-run.edit`). `edit` also
   * replaces its attachments and context; without it both stay as they are.
   */
  readonly editQueued: (
    threadId: ThreadId,
    runId: string,
    text: string,
    edit?: Parameters<typeof editQueuedRun>[0]["edit"],
  ) => Promise<void>;
  /** Drops a queued message (`queued-run.cancel`). */
  readonly removeQueued: (threadId: ThreadId, runId: string) => Promise<void>;
  /**
   * Resume a stopped run: the MC sends its unsent request again, or rejects with
   * why it cannot (the error's message is for the user).
   */
  readonly resumeRun: (threadId: ThreadId, runId: string) => Promise<void>;
  readonly approve: (
    threadId: ThreadId,
    requestId: string,
    decision: ProviderApprovalDecision,
    /** With "decline": what to tell the agent. Rejects where the provider cannot take it. */
    feedback?: string,
  ) => Promise<void>;
  readonly respondUserInput: (
    threadId: ThreadId,
    requestId: string,
    /** A secret card's answer may name where a secret provider keeps it. */
    answers: Record<
      string,
      string | string[] | { readonly provider: string; readonly reference: string }
    >,
    /** The records the answers' context links name. */
    context?: OrchestrationMessageContext,
    /** The files on each question's answer, uploaded before. */
    attachmentsByQuestionId?: UserInputAttachments,
  ) => Promise<void>;
  /** Resolves to the selectionRevision the change moved the thread to, when the MC names one. */
  readonly setRuntimeMode: (threadId: ThreadId, mode: RuntimeMode) => Promise<number | undefined>;
  /** Resolves to the selectionRevision the change moved the thread to, when the MC names one. */
  readonly setInteractionMode: (
    threadId: ThreadId,
    mode: ProviderInteractionMode,
  ) => Promise<number | undefined>;
  /**
   * Make a model the thread's own (`thread.model-selection.set`). With `selectionBase`,
   * the revision the pick was made against, the MC refuses it as selection-stale once the
   * thread moved past; without, it is for an MC that keeps no selectionRevision, which
   * takes a message's model into the thread only on a steer or a provider switch.
   * Resolves to the selectionRevision the change moved the thread to, when the MC names one.
   */
  readonly setThreadModel: (
    threadId: ThreadId,
    modelSelection: ModelSelection,
    selectionBase?: number,
  ) => Promise<number | undefined>;
  readonly renameThread: (threadId: ThreadId, title: string) => Promise<void>;
  /**
   * Have the MC make the thread's title anew. It answers at once; the thread's row carries
   * `requestId` in `titleRegeneration` until the title is made, or kept.
   */
  readonly regenerateThreadTitle: (threadId: ThreadId, requestId: string) => Promise<void>;
  /** Fork a side chat off a thread, on what is named here instead of what the thread runs on. */
  readonly startSideChat: (
    threadId: ThreadId,
    runs: {
      readonly modelSelection?: ModelSelection;
      readonly interactionMode?: ProviderInteractionMode;
    },
  ) => Promise<ThreadId>;
  /** Hand what a fork did up to `runId` to the thread it was forked from. */
  readonly mergeThreadBack: (forkId: ThreadId, sourceId: ThreadId, runId: RunId) => Promise<void>;
  /** Have the thread work in another checkout: a worktree, or (null) the project's own folder. */
  readonly moveThreadToCheckout: (
    threadId: ThreadId,
    checkout: { readonly branch: string; readonly worktreePath: string | null },
  ) => Promise<void>;
  /** Resume the thread when the usage limit of `runId` resets at `resetAt` (or stop doing so). */
  readonly setLimitRecovery: (
    threadId: ThreadId,
    recovery: { readonly runId: string; readonly resetAt: string; readonly autoResume: boolean },
  ) => Promise<void>;
  readonly archiveThread: (threadId: ThreadId) => Promise<void>;
  readonly unarchiveThread: (threadId: ThreadId) => Promise<void>;
  readonly deleteThread: (threadId: ThreadId) => Promise<void>;
  /** Park the thread in the sidebar's Settled shelf. The server rejects it while the thread still needs attention. */
  readonly settleThread: (threadId: ThreadId) => Promise<void>;
  /** Return a settled thread to Active, pinned there until real activity clears the pin server-side. */
  readonly unsettleThread: (threadId: ThreadId) => Promise<void>;
  /** Put a thread back where the user had it among the pinned or the active threads (settling clears it). */
  readonly restoreThreadPlace: (
    threadId: ThreadId,
    place: { readonly pinned: boolean; readonly orderKey: string | null },
  ) => Promise<void>;
  /** Turn automatic settlement off (`enabled: false`) or back on for one thread; settling by hand still works. */
  readonly setThreadAutoSettle: (threadId: ThreadId, enabled: boolean) => Promise<void>;
  /** Hide the thread until `snoozedUntil` (ISO); the server refuses one that waits on the user. */
  readonly snoozeThread: (threadId: ThreadId, snoozedUntil: string) => Promise<void>;
  readonly unsnoozeThread: (threadId: ThreadId) => Promise<void>;
  /** The user has seen the thread up to `visitedAt` (ISO), on every device. */
  readonly visitThread: (threadId: ThreadId, visitedAt: string) => Promise<void>;
  /** The thread's last finished turn reads as unseen again; refused when it has none. */
  readonly markThreadUnread: (threadId: ThreadId) => Promise<void>;
  readonly stopSession: (threadId: ThreadId) => Promise<void>;
  /**
   * `worktreeSetup.retry`: runs a failed workspace preparation again for the same run. False
   * when the MC has nothing to retry (the setup is gone, running, or already past the worktree).
   */
  readonly retryWorktreeSetup: (threadId: ThreadId) => Promise<boolean>;
  /** The preparation of a thread's new worktree, as it goes; null while the MC runs none. */
  readonly subscribeWorktreeSetup: (
    threadId: ThreadId,
    onSetup: (setup: WorktreeSetupSnapshot | null) => void,
  ) => () => void;
  readonly revertCheckpoint: (
    threadId: ThreadId,
    turnCount: number,
    restoreFiles?: boolean,
  ) => Promise<void>;
  /**
   * Live git status for a worktree (folded from the snapshot/local/remote stream). Here and in
   * the git calls below, `projectId` says whose checkout it is: two machines can have one path.
   */
  readonly subscribeVcsStatus: (
    cwd: string,
    onStatus: (status: VcsStatusResult) => void,
    projectId?: ProjectId,
  ) => () => void;
  /** The clones the MC that holds `cwd` runs for new projects: all of them now, then on every change. */
  readonly subscribeProjectClones: (
    cwd: string,
    onClones: (clones: ReadonlyArray<ProjectCloneSnapshot>) => void,
  ) => () => void;
  /**
   * Run a stacked git action (commit/push/create_pr/…); resolves with the
   * server's result (null if the stream ended without one) when it finishes.
   */
  readonly runGitStackedAction: (
    input: {
      readonly cwd: string;
      readonly action: GitStackedAction;
      readonly commitMessage?: string;
      readonly featureBranch?: boolean;
      /** Commit only these paths, relative to the repository's top; absent commits all. */
      readonly filePaths?: ReadonlyArray<string>;
    },
    /** Sees each phase, hook and line of hook output as the server reports it. */
    onProgress?: (event: GitActionProgressEvent) => void,
    projectId?: ProjectId,
  ) => Promise<GitRunStackedActionResult | null>;
  /** Pull the worktree's branch from its upstream. */
  readonly runGitPull: (cwd: string, projectId?: ProjectId) => Promise<void>;
  /** Fetch the unified diff for the turn that produced the given checkpoint. */
  readonly getTurnDiff: (threadId: ThreadId, toTurnCount: number) => Promise<string>;
  /** Fetch the cumulative diff of all changes in the thread up to `toTurnCount`. */
  readonly getFullThreadDiff: (threadId: ThreadId, toTurnCount: number) => Promise<string>;
  /**
   * A command's output, which the thread does not carry: what it has printed so far
   * while it runs (at most the last 64 KiB), what the thread kept once it ended.
   */
  readonly getCommandOutput: (
    threadId: ThreadId,
    itemId: string,
  ) => Promise<{ readonly output: string; readonly running: boolean }>;
  /** The unified diff of what one tool call changed, for a file change that says `hasDiff`. */
  readonly getFileChangeDiff: (threadId: ThreadId, itemId: string) => Promise<string>;
  /** Find text in one thread: the whole thread is searched on the MC, not only what is loaded. */
  readonly searchThread: (
    input: OrchestrationV2SearchThreadInput,
  ) => Promise<OrchestrationV2SearchThreadResult>;
  /** Find threads by what was said in them, on every machine that can be asked. */
  readonly searchMessages: (query: string) => Promise<MessageSearch>;
  /** The selectable models reported by the server's configured providers. */
  readonly listModels: () => Promise<ModelOption[]>;
  /**
   * Current server settings, including new-thread workspace defaults. With `cwd`, those
   * of the cluster member whose workspace it is (clusterClient.ts), this MC's otherwise;
   * `projectId` says which when two machines have the same folder.
   */
  readonly getServerConfig: (cwd?: string, projectId?: string) => Promise<ServerConfig>;
  /**
   * `path` of the MC that has it as a path on this machine, or why its files
   * cannot be reached from here. An editor starts only on a path it gives
   * (filesState.ts). With `environmentId`, `path` is that cluster member's, and
   * this MC, when it runs here, says where in the folder it keeps for the member
   * it is (`files.localPath`).
   */
  readonly localPathFor: (path: string, environmentId?: string) => Promise<LocalPath>;
  /**
   * The first branches of the folder, or of those `query` finds; `nextCursor` says there are
   * more. In a cluster `projectId` says whose checkout `cwd` is, here and in `followRefs`.
   */
  readonly listRefs: (
    cwd: string,
    query?: string,
    projectId?: string,
  ) => Promise<VcsListRefsResult>;
  /**
   * The refs of `cwd` again on each connection after this one, for a list on screen: a branch
   * may have been made while the client was away. A read that fails is retried without a word.
   */
  readonly followRefs: (
    cwd: string,
    onListed: (listed: VcsListRefsResult) => void,
    projectId?: string,
  ) => () => void;
  /** Switch the selected checkout to a ref before creating a thread in it. */
  readonly switchRef: (cwd: string, refName: string) => Promise<VcsSwitchRefResult>;
  readonly terminalWrite: (threadId: ThreadId, terminalId: string, data: string) => Promise<void>;
  readonly terminalResize: (
    threadId: ThreadId,
    terminalId: string,
    cols: number,
    rows: number,
  ) => Promise<void>;
  /** Clear one terminal's persisted history and visible buffer. */
  readonly terminalClear: (threadId: ThreadId, terminalId: string) => Promise<void>;
  /** Restart one terminal session in-place, preserving its tab identity. */
  readonly terminalRestart: (input: TerminalRestartInput) => Promise<void>;
  /** Close one terminal session (and its history) for a thread. */
  readonly terminalClose: (threadId: ThreadId, terminalId: string) => Promise<void>;
  /** List live and persisted terminal identities retained for a thread. */
  readonly listTerminalIds: (threadId: ThreadId) => Promise<ReadonlyArray<string>>;
  /**
   * Subscribe to the environment's terminal-metadata stream so the UI can
   * discover sessions it didn't open itself (agent-spawned, web-created, or
   * from a prior run). Emits a snapshot, then upsert/remove deltas.
   */
  readonly subscribeTerminalMetadata: (
    onEvent: (event: TerminalMetadataStreamEvent) => void,
  ) => () => void;
  /**
   * Resolve a message attachment to an absolute URL, or null on failure. It is served as `file`
   * when given, else as plain bytes without a name. It is the open thread's, or `ofThread`'s.
   */
  readonly getAttachmentUrl: (
    attachmentId: string,
    file?: { readonly fileName: string; readonly mimeType: string },
    ofThread?: string,
  ) => Promise<string | null>;
  /** Download and decode a bounded native-image preview for a resolved attachment URL. */
  readonly getAttachmentImage: (
    attachmentId: string,
    resolvedUrl: string,
  ) => Promise<ImagePreview | null>;
  /** List the workspace's files + directories (bounded index) for the file browser. */
  readonly listEntries: (cwd: string) => Promise<ReadonlyArray<ProjectEntry>>;
  /** The workspace's files that match `query`, best first; `truncated` when there were more. */
  readonly searchFiles: (
    cwd: string,
    query: string,
  ) => Promise<{ readonly paths: ReadonlyArray<string>; readonly truncated: boolean }>;
  /**
   * The files and folders of a workspace that best match `query`, best first (the most
   * recently changed without one), `limit` at most. Rejects when they cannot be searched.
   */
  readonly searchEntries: (
    cwd: string,
    query: string,
    limit: number,
  ) => Promise<ReadonlyArray<ProjectEntry>>;
  /**
   * Read a workspace file's text, or null when there is no such file; any other
   * failure rejects with why. `truncated`: the file is larger than the MC reads
   * whole (1 MB), and `contents` is only its start.
   */
  readonly readFile: (cwd: string, relativePath: string) => Promise<TuiFileText | null>;
  /** Read a bounded workspace file as base64 for attachment preparation. */
  readonly readFileBase64: (
    cwd: string,
    relativePath: string,
  ) => Promise<Pick<ProjectReadFileResult, "contents" | "byteLength" | "truncated"> | null>;
  readonly dispose: () => Promise<void>;
}

// The MC's own methods (`hal-c2.*`) are outside the RPC contract, so their
// answers are decoded here.
const decodeMoveDestinations = Schema.decodeUnknownSync(Schema.Array(ThreadMoveDestination));
const decodeMoveResult = Schema.decodeUnknownSync(ThreadMoveResult);
const decodePlacement = Schema.decodeUnknownSync(ThreadPlacement);

/** The MC's settings document as stored: a client edits the keys it knows and keeps the rest. */
export type McSettings = McSettingsDocument;
const decodeSettings = Schema.decodeUnknownSync(McSettingsDocument);

/** The MC refused a settings write because another client wrote first. */
const isStaleSettings = (error: unknown): boolean =>
  (error as { readonly detail?: { readonly _tag?: unknown } } | null)?.detail?._tag ===
  "StaleSettings";

const randomUuid = Effect.gen(function* () {
  const crypto = yield* Crypto.Crypto;
  return yield* crypto.randomUUIDv4.pipe(Effect.orDie);
});

/** A long-lived SubscriptionRef kept warm in its own scope until `close()`. */
interface WarmSubscriptionRef<S> {
  readonly ref: Promise<SubscriptionRef.SubscriptionRef<S>>;
  readonly close: () => void;
  order: number;
}

interface WarmThread extends WarmSubscriptionRef<EnvironmentThreadState> {
  /** How many views show the thread. */
  readers: number;
  /** Its subscription failed and is being retried. */
  broken: boolean;
}

/** Number of recently-viewed threads whose live state we keep warm (LRU). */
const THREAD_WARM_LIMIT = 8;

/** `own` is false for another machine of the cluster, reached through the MC now at `origin`. */
export function makeTuiClient(
  runtime: TuiRuntime,
  origin: () => string = () => "",
  own = true,
): TuiClient {
  const attachmentImages = createAttachmentImageCache();
  // oxlint-disable-next-line hal-c2/no-global-process-runtime -- @hal-c2/shared/hostProcess imports node:sea, which the Bun-run TUI lacks.
  const hostPlatform = process.platform;
  const drainStreamUntilUnsubscribe = <A>(
    stream: Stream.Stream<A, unknown, EnvironmentSupervisor>,
  ): (() => void) => {
    const fiber = runtime.runFork(Stream.runDrain(stream));
    return () => {
      runtime.runFork(Fiber.interrupt(fiber));
    };
  };

  const readRefs = (cwd: string, query?: string) =>
    request(WS_METHODS.vcsListRefs, {
      cwd,
      ...(query ? { query: TrimmedNonEmptyString.make(query) } : {}),
      limit: PositiveInt.make(100),
    });

  // ── Warm state registry (the web's caching engine) ──────────────────────────
  //
  // `makeEnvironmentThreadState`/`makeEnvironmentShellState` build a SubscriptionRef
  // that loads the cache, subscribes to the socket, applies referentially-stable
  // deltas, persists on close, and re-syncs on reconnect. We run each in a scope we
  // keep open (Effect.never) so it stays warm; closing the scope interrupts it and
  // flushes the last value to the in-memory cache.

  const startWarmSubscriptionRef = <S>(
    build: Effect.Effect<
      SubscriptionRef.SubscriptionRef<S>,
      never,
      | EnvironmentSupervisor
      | EnvironmentCacheStore
      | ThreadSnapshotLoader
      | ShellSnapshotLoader
      | Scope.Scope
    >,
  ): WarmSubscriptionRef<S> => {
    let resolveRef: (ref: SubscriptionRef.SubscriptionRef<S>) => void = () => {};
    const ref = new Promise<SubscriptionRef.SubscriptionRef<S>>((resolve) => {
      resolveRef = resolve;
    });
    const fiber = runtime.runFork(
      Effect.scoped(
        Effect.gen(function* () {
          const subscriptionRef = yield* build;
          resolveRef(subscriptionRef);
          return yield* Effect.never;
        }),
      ),
    );
    return {
      ref,
      close: () => {
        runtime.runFork(Fiber.interrupt(fiber));
      },
      order: 0,
    };
  };

  /** Stream a warm ref's changes into a callback; returns an unsubscribe. */
  const subscribeToWarmRef = <S>(
    entry: WarmSubscriptionRef<S>,
    onValue: (value: S) => void,
  ): (() => void) => {
    let cancelled = false;
    let fiber: Fiber.Fiber<void, unknown> | null = null;
    void entry.ref.then((subscriptionRef) => {
      if (cancelled) return;
      fiber = runtime.runFork(
        SubscriptionRef.changes(subscriptionRef).pipe(
          Stream.runForEach((value) => Effect.sync(() => onValue(value))),
        ),
      );
      // The first value can answer what the caller was waiting for.
      if (cancelled) runtime.runFork(Fiber.interrupt(fiber));
    });
    return () => {
      cancelled = true;
      if (fiber) runtime.runFork(Fiber.interrupt(fiber));
    };
  };

  const warmThreads = new Map<string, WarmThread>();
  // Last-seen detail per thread, kept in sync by the UI subscription, so a
  // re-select can paint instantly (no blank) before the fresh value streams in.
  const latestThreads = new Map<string, OrchestrationThread>();
  // Warm threads the MC had nothing for when it was asked: opened again, they are asked again.
  const missingThreads = new Set<string>();
  let warmOrder = 0;
  let shellWarm: WarmSubscriptionRef<EnvironmentShellState> | null = null;
  // Monotonic id correlating a stacked-git-action's progress stream on the server.
  let gitActionSeq = 0;

  /** Close a warm thread's scope and drop its cached snapshot. */
  const evictThread = (key: string) => {
    warmThreads.get(key)?.close();
    warmThreads.delete(key);
    latestThreads.delete(key);
    missingThreads.delete(key);
  };

  const hasNoThread = (state: EnvironmentThreadState): boolean =>
    state.status === "deleted" || (state.status === "live" && Option.isNone(state.data));

  const acquireThread = (threadId: ThreadId): WarmThread => {
    const key = threadId as string;
    if (missingThreads.has(key)) evictThread(key);
    const existing = warmThreads.get(key);
    if (existing) {
      existing.order = ++warmOrder;
      return existing;
    }
    // Build the warm thread state and keep it live in its own scope. An internal
    // watcher keeps `latestThreads` fresh (so peekThread is instant) and evicts the
    // entry if the thread is deleted, or breaks with nobody reading it: its
    // subscription would be retried for as long as it is kept.
    let resolveRef: (
      ref: SubscriptionRef.SubscriptionRef<EnvironmentThreadState>,
    ) => void = () => {};
    const ref = new Promise<SubscriptionRef.SubscriptionRef<EnvironmentThreadState>>((resolve) => {
      resolveRef = resolve;
    });
    const entry: WarmThread = {
      ref,
      close: () => {
        runtime.runFork(Fiber.interrupt(fiber));
      },
      order: ++warmOrder,
      readers: 0,
      broken: false,
    };
    warmThreads.set(key, entry);
    // Runs at once up to its first wait, so what it reads is made above.
    const fiber = runtime.runFork(
      Effect.scoped(
        Effect.gen(function* () {
          const subscriptionRef = yield* makeEnvironmentThreadState(threadId);
          resolveRef(subscriptionRef);
          yield* SubscriptionRef.changes(subscriptionRef).pipe(
            Stream.runForEach((state) =>
              Effect.sync(() => {
                if (Option.isSome(state.data)) {
                  latestThreads.set(key, presentTuiThread(state.data.value));
                }
                if (hasNoThread(state)) missingThreads.add(key);
                else missingThreads.delete(key);
                entry.broken = Option.isSome(state.error);
                if (state.status === "deleted" || (entry.broken && entry.readers === 0)) {
                  evictThread(key);
                }
              }),
            ),
          );
        }),
      ),
    );
    // Evict the least-recently-used warm thread beyond the cap (never the new one).
    if (warmThreads.size > THREAD_WARM_LIMIT) {
      let oldestKey: string | null = null;
      let oldestOrder = Number.POSITIVE_INFINITY;
      for (const [candidateKey, candidate] of warmThreads) {
        if (candidate.order < oldestOrder) {
          oldestOrder = candidate.order;
          oldestKey = candidateKey;
        }
      }
      if (oldestKey !== null && oldestKey !== key) evictThread(oldestKey);
    }
    return entry;
  };

  /** Follow a thread as one of its readers, which keeps it while it breaks; returns the leave. */
  const readThread = (
    threadId: ThreadId,
    onState: (state: EnvironmentThreadState) => void,
  ): (() => void) => {
    const entry = acquireThread(threadId);
    entry.readers += 1;
    const unsubscribe = subscribeToWarmRef(entry, onState);
    let left = false;
    return () => {
      if (left) return;
      left = true;
      unsubscribe();
      entry.readers -= 1;
      if (entry.broken && entry.readers === 0 && warmThreads.get(threadId) === entry) {
        evictThread(threadId);
      }
    };
  };

  const disposeWarm = () => {
    for (const entry of warmThreads.values()) entry.close();
    warmThreads.clear();
    latestThreads.clear();
    shellWarm?.close();
    shellWarm = null;
  };

  return {
    ...makeFeatureClient(runtime),
    ...makeTuiSettingsClient(runtime, origin),
    hostPlatform,
    browseFilesystem: (partialPath, cwd) =>
      runtime.runPromise(
        request(WS_METHODS.filesystemBrowse, {
          partialPath: FolderPath.make(partialPath),
          ...(cwd ? { cwd: FolderPath.make(cwd) } : {}),
        }),
      ),
    discoverSourceControl: () =>
      runtime.runPromise(request(WS_METHODS.serverDiscoverSourceControl, {})),
    lookupRepository: (provider, repository) =>
      runtime.runPromise(
        request(WS_METHODS.sourceControlLookupRepository, {
          provider,
          repository: TrimmedNonEmptyString.make(repository),
        }),
      ),
    clusterStatus: () => runtime.runPromise(request(WS_METHODS.clusterStatus, {})),
    clusterInvite: (input) => runtime.runPromise(request(WS_METHODS.clusterInvite, input)),
    clusterJoin: (link) => runtime.runPromise(request(WS_METHODS.clusterJoin, { link })),
    clusterRemove: (id) => runtime.runPromise(request(WS_METHODS.clusterRemove, { id })),
    clusterSwitch: (id, on) => runtime.runPromise(request(WS_METHODS.clusterSwitch, { id, on })),
    clusterUpdate: () => runtime.runPromise(request(WS_METHODS.clusterUpdate, {})),
    moveDestinations: (threadId) =>
      runtime
        .runPromise(mcRequest("hal-c2.moveDestinations", { threadId }))
        .then(decodeMoveDestinations),
    moveThread: (input) =>
      runtime.runPromise(mcRequest("hal-c2.moveThread", input)).then(decodeMoveResult),
    placeThread: (input) =>
      runtime.runPromise(mcRequest("hal-c2.placeThread", input)).then(decodePlacement),
    readSettings: () =>
      runtime.runPromise(mcRequest("hal-c2.readSettings", {})).then(decodeSettings),
    writeSettings: (settings, version) =>
      runtime.runPromise(mcRequest("hal-c2.writeSettings", { settings, version })).then(
        () => true,
        (error: unknown) => {
          if (isStaleSettings(error)) return false;
          throw error;
        },
      ),
    cloneRepository: (remoteUrl, destinationPath) =>
      runtime.runPromise(
        request(WS_METHODS.sourceControlCloneRepository, {
          remoteUrl: TrimmedNonEmptyString.make(remoteUrl),
          destinationPath: FolderPath.make(destinationPath),
        }),
      ),
    subscribeConnection: (onPhase) => {
      const toPhase = connectionPhases();
      return drainStreamUntilUnsubscribe(
        Stream.unwrap(
          Effect.gen(function* () {
            const supervisor = yield* EnvironmentSupervisor;
            return SubscriptionRef.changes(supervisor.state);
          }),
        ).pipe(Stream.tap((state) => Effect.sync(() => onPhase(toPhase(state), refusalOf(state))))),
      );
    },
    retryNow: () => {
      runtime.runFork(
        Effect.gen(function* () {
          const supervisor = yield* EnvironmentSupervisor;
          yield* supervisor.retryNow;
        }),
      );
    },
    subscribeCluster: (onChange) =>
      drainStreamUntilUnsubscribe(mcMembers.pipe(Stream.tap(() => Effect.sync(onChange)))),
    subscribePeerShell: (environmentId, onSnapshot) =>
      drainStreamUntilUnsubscribe(
        peerShell(environmentId).pipe(
          Stream.tap((snapshot) => Effect.sync(() => onSnapshot(presentTuiShell(snapshot)))),
        ),
      ),
    // One machine: every path is its own.
    viewProject: () => {},
    subscribeShell: (onSnapshot) => {
      shellWarm ??= startWarmSubscriptionRef(makeEnvironmentShellState());
      return subscribeToWarmRef(shellWarm, (state) => {
        if (Option.isSome(state.snapshot)) onSnapshot(presentTuiShell(state.snapshot.value));
      });
    },

    subscribeThread: (threadId, onThread) =>
      readThread(threadId, (state) => {
        if (Option.isSome(state.data)) {
          onThread(presentTuiThread(state.data.value), {
            ...historyToPage(state.history, state.data.value.runs),
            catchingUp: state.status === "synchronizing",
          });
        }
      }),

    readSettledThreads: (ask) => runtime.runPromise(readSettledThreads(ask)),

    findThread: (threadId, _environmentId, signal) =>
      new Promise((resolve, reject) => {
        if (signal?.aborted) return reject(signal.reason);
        const stop = readThread(threadId, (state) => {
          const missing = hasNoThread(state);
          // Held from before the connection dropped: the MC has not said yet.
          if (!missing && state.status !== "live") return;
          stop();
          const thread = Option.getOrNull(state.data)?.thread;
          if (missing || thread?.archivedAt) return resolve(missing ? "missing" : "archived");
          // It opens without its row too, so a failure to read that is no reason not to.
          const open = () => resolve("open");
          runtime.runPromise(readSettledThreads({ threadIds: [threadId] })).then(open, open);
        });
        const giveUp = () => {
          stop();
          reject(signal?.reason);
        };
        signal?.addEventListener("abort", giveUp, { once: true });
      }),

    loadOlderThreadTurns: (threadId, goal) => {
      runtime.runFork(
        Effect.gen(function* () {
          const controller = yield* ThreadHistoryController;
          const supervisor = yield* EnvironmentSupervisor;
          return yield* controller.loadEarlier(supervisor.target.environmentId, threadId, goal);
        }),
      );
      return true;
    },

    peekThread: (threadId) => latestThreads.get(threadId as string) ?? null,

    subscribeTerminal: (
      { size, maxHistoryBytes, env, stopsOnSettle, ...input },
      onEvent,
      onRefused,
    ) => {
      const stream = subscribeDynamicWithSession(
        WS_METHODS.terminalAttach,
        () =>
          Effect.sync(() => ({
            ...input,
            ...size(),
            ...(maxHistoryBytes ? { maxHistoryBytes: PositiveInt.make(maxHistoryBytes) } : {}),
            ...(env ? { env } : {}),
            ...(stopsOnSettle?.() ? { stopOnSettle: true } : {}),
            restartIfNotRunning: true,
            acks: true,
          })),
        {
          onExpectedFailure: (cause) => Effect.sync(() => onRefused?.(Cause.squash(cause))),
        },
      ).pipe(
        Stream.tap(([session, event]) =>
          Effect.sync(() =>
            // Tied to the session the event came from: an ack outliving it goes nowhere.
            onEvent(event, (sequence) =>
              session.ackTerminal?.(input.threadId, input.terminalId, sequence),
            ),
          ),
        ),
      );
      return drainStreamUntilUnsubscribe(stream);
    },

    // The message carries the pick; an MC with selection revisions takes it into the
    // thread when the turn starts (the composer sets it first on one without).
    sendReply: (
      thread,
      text,
      attachments = [],
      modelSelection,
      context,
      selectionBase,
      dispatchMode,
      ids,
      freshSession,
      compactFirst,
    ) =>
      runtime.runPromise(
        Effect.gen(function* () {
          // Both ids are the send's, not the attempt's: the MC takes a repeat as the same message.
          const messageId = MessageIdSchema.make(ids?.messageId ?? (yield* randomUuid));
          const commandId = CommandId.make(ids?.commandId ?? (yield* randomUuid));
          const result = yield* resendOnDrop(
            startThreadTurn({
              commandId,
              ...buildThreadReplyTurn({
                thread,
                messageId,
                text,
                attachments,
                ...(modelSelection ? { modelSelection } : {}),
                ...(selectionBase === undefined ? {} : { selectionBase }),
                ...(context ? { context } : {}),
                ...(dispatchMode ? { dispatchMode } : {}),
                ...(freshSession ? { freshSession } : {}),
                ...(compactFirst ? { compactFirst } : {}),
              }),
            }),
          );
          // The revision the message moved the thread's selection to, when it moved it.
          return "selectionRevision" in result && typeof result.selectionRevision === "number"
            ? result.selectionRevision
            : undefined;
        }),
      ),

    createThread: (input) =>
      runtime.runPromise(
        Effect.gen(function* () {
          const threadId = input.threadId ?? ThreadIdSchema.make(yield* randomUuid);
          const messageId = MessageIdSchema.make(input.ids?.messageId ?? (yield* randomUuid));
          const createdAt = yield* DateTime.now.pipe(Effect.map(DateTime.formatIso));
          const worktreeToken = input.createWorktree ? yield* randomUuid : null;
          const worktreeBranch = worktreeToken
            ? buildTemporaryWorktreeBranchName((byteLength) =>
                worktreeToken.replaceAll("-", "").slice(0, byteLength * 2),
              )
            : null;
          yield* startThreadTurn({
            ...(input.ids ? { commandId: CommandId.make(input.ids.commandId) } : {}),
            threadId,
            message: {
              messageId,
              role: "user",
              text: input.firstMessage,
              attachments: [...input.attachments],
              ...(input.context ? { context: input.context } : {}),
            },
            modelSelection: input.modelSelection,
            titleSeed: TrimmedNonEmptyString.make(input.title),
            runtimeMode: input.runtimeMode,
            interactionMode: input.interactionMode,
            bootstrap: buildThreadCreationBootstrap(input, createdAt, worktreeBranch),
            ...(input.sourceProposedPlan
              ? {
                  sourceProposedPlan: {
                    threadId: input.sourceProposedPlan.threadId,
                    planId: PlanId.make(input.sourceProposedPlan.planId),
                  },
                }
              : {}),
            createdAt,
          });
          return threadId;
        }),
      ),

    uploadFile: async (_machineId, file, read) => {
      const { attachmentId, relativeUrl } = await runtime
        .runPromise(request(WS_METHODS.attachmentsCreateUploadUrl, { type: "file", ...file }))
        .catch((error: unknown) => {
          throw uploadAddressError(error);
        });
      await uploadToMc(new URL(relativeUrl, origin() || undefined), await read(), file.mimeType);
      return attachmentId;
    },

    discardUpload: (_machineId, attachmentId) =>
      runtime.runPromise(
        request(WS_METHODS.attachmentsDelete, { attachmentId }).pipe(Effect.asVoid),
      ),

    createProject: (workspaceRoot) =>
      runtime.runPromise(
        Effect.gen(function* () {
          const projectId = ProjectIdSchema.make(yield* randomUuid);
          yield* createProjectOp({
            projectId,
            title: TrimmedNonEmptyString.make(inferProjectTitleFromPath(workspaceRoot)),
            workspaceRoot: FolderPath.make(workspaceRoot),
            createWorkspaceRootIfMissing: true,
            defaultModelSelection: null,
          });
          return projectId;
        }),
      ),

    createNewProject: (name) =>
      runtime.runPromise(
        request(WS_METHODS.projectsCreateNew, { name: TrimmedNonEmptyString.make(name) }),
      ),

    listTemplates: () =>
      runtime.runPromise(mcRequest(TEMPLATE_METHODS.list, {})) as Promise<TemplateListResult>,

    createAppFromTemplate: (input) =>
      runtime.runPromise(
        mcRequest(TEMPLATE_METHODS.createApp, input),
      ) as Promise<TemplateCreateAppResult>,

    implementPlan: (thread, planId) =>
      runtime.runPromise(
        Effect.gen(function* () {
          // Implementing means leaving plan mode so the agent executes the plan.
          // Persist the thread's interaction mode first (mirrors the web's
          // persistThreadSettingsForNextTurn → setThreadInteractionMode) so the
          // composer reflects build mode and later replies don't revert to plan.
          yield* setThreadInteractionMode({ threadId: thread.id, interactionMode: "default" });
          const messageId = MessageIdSchema.make(yield* randomUuid);
          yield* startThreadTurn({
            threadId: thread.id,
            message: {
              messageId,
              role: "user",
              text: "Implement the plan.",
              attachments: [],
            },
            runtimeMode: thread.runtimeMode,
            interactionMode: "default",
            sourceProposedPlan: {
              threadId: thread.id,
              planId: PlanId.make(planId),
            },
          });
        }),
      ),

    interrupt: (threadId, runId) =>
      runtime.runPromise(
        interruptThreadTurn({
          threadId,
          ...(runId === undefined ? {} : { runId: RunId.make(runId) }),
          // A command the MC took has a sequence of its own; 0 is no command sent.
        }).pipe(Effect.map(({ sequence }) => sequence > 0)),
      ),

    stopWithoutRun: (threadId) =>
      runtime.runPromise(stopThreadWithoutRun({ threadId }).pipe(Effect.asVoid)),

    stopSubagent: (threadId, runId, subagentId) =>
      runtime.runPromise(
        stopSubagent({
          threadId,
          runId: RunId.make(runId),
          subagentId: NodeId.make(subagentId),
        }).pipe(Effect.asVoid),
      ),

    interruptibleRun: (threadId) =>
      runtime.runPromise(
        interruptibleThreadRun(threadId).pipe(Effect.map((runId) => runId ?? null)),
      ),

    forceStop: (threadId, runId) =>
      runtime.runPromise(
        forceStopThreadRun({ threadId, runId: RunId.make(runId) }).pipe(Effect.asVoid),
      ),

    allowSandboxHost: (threadId, itemId) =>
      runtime.runPromise(
        allowSandboxHost({ threadId, itemId: TurnItemId.make(itemId) }).pipe(Effect.asVoid),
      ),

    resumeQueue: (threadId) =>
      runtime.runPromise(resumeThreadQueue({ threadId }).pipe(Effect.asVoid)),

    sendQueuedNow: (threadId, runId, activeRunId) =>
      runtime.runPromise(
        (activeRunId === null
          ? startQueuedRun({ threadId, runId: RunId.make(runId) })
          : promoteQueuedRun({
              threadId,
              queuedRunId: RunId.make(runId),
              targetRunId: RunId.make(activeRunId),
            })
        ).pipe(Effect.asVoid),
      ),

    editQueued: (threadId, runId, text, edit) =>
      runtime.runPromise(
        editQueuedRun({
          threadId,
          runId: RunId.make(runId),
          text,
          ...(edit === undefined ? {} : { edit }),
        }).pipe(Effect.asVoid),
      ),

    removeQueued: (threadId, runId) =>
      runtime.runPromise(
        cancelQueuedRun({ threadId, runId: RunId.make(runId) }).pipe(Effect.asVoid),
      ),

    resumeRun: (threadId, runId) =>
      runtime.runPromise(
        Effect.gen(function* () {
          const messageId = MessageIdSchema.make(yield* randomUuid);
          yield* resumeThreadRun({ threadId, runId: RunId.make(runId), messageId });
        }),
      ),

    approve: (threadId, requestId, decision, feedback) =>
      runtime.runPromise(
        respondToThreadApproval({
          threadId,
          requestId: RuntimeRequestId.make(requestId),
          decision,
          ...(feedback === undefined ? {} : { feedback }),
        }).pipe(Effect.asVoid),
      ),

    respondUserInput: (threadId, requestId, answers, context, attachmentsByQuestionId) =>
      runtime.runPromise(
        respondToThreadUserInput({
          threadId,
          requestId: RuntimeRequestId.make(requestId),
          answers,
          ...(context === undefined ? {} : { context }),
          ...(attachmentsByQuestionId === undefined ? {} : { attachmentsByQuestionId }),
        }).pipe(Effect.asVoid),
      ),

    setRuntimeMode: (threadId, mode) =>
      runtime.runPromise(
        setThreadRuntimeMode({ threadId, runtimeMode: mode }).pipe(
          Effect.map((result) => result.selectionRevision),
        ),
      ),

    setInteractionMode: (threadId, mode) =>
      runtime.runPromise(
        setThreadInteractionMode({ threadId, interactionMode: mode }).pipe(
          Effect.map((result) => result.selectionRevision),
        ),
      ),

    setThreadModel: (threadId, modelSelection, selectionBase) =>
      runtime.runPromise(
        updateThreadMetadata({
          threadId,
          modelSelection,
          ...(selectionBase === undefined ? {} : { selectionBase }),
        }).pipe(
          Effect.map((result) =>
            "selectionRevision" in result ? result.selectionRevision : undefined,
          ),
        ),
      ),

    renameThread: (threadId, title) =>
      runtime.runPromise(
        updateThreadMetadata({ threadId, title: TrimmedNonEmptyString.make(title) }).pipe(
          Effect.asVoid,
        ),
      ),

    regenerateThreadTitle: (threadId, requestId) =>
      runtime.runPromise(
        updateThreadMetadata({
          threadId,
          commandId: CommandId.make(requestId),
          regenerateTitle: true,
        }).pipe(Effect.asVoid),
      ),

    startSideChat: (threadId, runs) =>
      runtime.runPromise(
        Effect.gen(function* () {
          const targetThreadId = ThreadIdSchema.make(yield* randomUuid);
          yield* startSideChatOp({ sourceThreadId: threadId, targetThreadId, ...runs });
          return targetThreadId;
        }),
      ),

    mergeThreadBack: (forkId, sourceId, runId) =>
      runtime.runPromise(
        mergeThreadBackOp({ sourceThreadId: forkId, targetThreadId: sourceId, runId }).pipe(
          Effect.asVoid,
        ),
      ),

    moveThreadToCheckout: (threadId, checkout) =>
      runtime.runPromise(updateThreadMetadata({ threadId, ...checkout }).pipe(Effect.asVoid)),

    setLimitRecovery: (threadId, recovery) =>
      runtime.runPromise(
        updateThreadMetadata({
          threadId,
          limitRecovery: recovery as OrchestrationV2LimitRecoveryUpdate,
        }).pipe(Effect.asVoid),
      ),

    archiveThread: (threadId) =>
      runtime.runPromise(archiveThreadOp({ threadId }).pipe(Effect.asVoid)),

    unarchiveThread: (threadId) =>
      runtime.runPromise(unarchiveThreadOp({ threadId }).pipe(Effect.asVoid)),

    deleteThread: (threadId) =>
      runtime.runPromise(deleteThreadOp({ threadId }).pipe(Effect.asVoid)),

    settleThread: (threadId) =>
      runtime.runPromise(settleThreadOp({ threadId }).pipe(Effect.asVoid)),

    unsettleThread: (threadId) =>
      runtime.runPromise(unsettleThreadOp({ threadId, reason: "user" }).pipe(Effect.asVoid)),

    restoreThreadPlace: async (threadId, { pinned, orderKey }) => {
      const key = orderKey === null ? {} : { orderKey };
      if (pinned) await runtime.runPromise(pinThread({ threadId, ...key }));
      else if (orderKey !== null) {
        await runtime.runPromise(reorderActiveThread({ threadId, orderKey }));
      }
    },

    setThreadAutoSettle: (threadId, enabled) =>
      runtime.runPromise(setThreadAutoSettleOp({ threadId, enabled }).pipe(Effect.asVoid)),

    snoozeThread: (threadId, snoozedUntil) =>
      runtime.runPromise(snoozeThreadOp({ threadId, snoozedUntil }).pipe(Effect.asVoid)),

    unsnoozeThread: (threadId) =>
      runtime.runPromise(unsnoozeThreadOp({ threadId, reason: "user" }).pipe(Effect.asVoid)),

    visitThread: (threadId, visitedAt) =>
      runtime.runPromise(visitThreadOp({ threadId, visitedAt }).pipe(Effect.asVoid)),

    markThreadUnread: (threadId) =>
      runtime.runPromise(markThreadUnreadOp({ threadId }).pipe(Effect.asVoid)),

    stopSession: (threadId) =>
      runtime.runPromise(stopThreadSession({ threadId }).pipe(Effect.asVoid)),

    retryWorktreeSetup: (threadId) =>
      runtime
        .runPromise(request(WS_METHODS.worktreeSetupRetry, { threadId }))
        .then((result) => result.retried),

    subscribeWorktreeSetup: (threadId, onSetup) =>
      drainStreamUntilUnsubscribe(
        subscribe(WS_METHODS.subscribeWorktreeSetup, { threadId }).pipe(
          Stream.tap((setup) => Effect.sync(() => onSetup(setup))),
        ),
      ),

    revertCheckpoint: (threadId, turnCount, restoreFiles) =>
      runtime.runPromise(
        revertThreadCheckpoint({
          threadId,
          turnCount: NonNegativeInt.make(turnCount),
          ...(restoreFiles === undefined ? {} : { restoreFiles }),
        }).pipe(Effect.asVoid),
      ),

    subscribeTerminalMetadata: (onEvent) => {
      const stream = subscribe(WS_METHODS.subscribeTerminalMetadata, {}).pipe(
        Stream.tap((event) => Effect.sync(() => onEvent(event))),
      );
      return drainStreamUntilUnsubscribe(stream);
    },

    subscribeVcsStatus: (cwd, onStatus) => {
      const fold = vcsStatusFold();
      const stream = subscribe(WS_METHODS.subscribeVcsStatus, { cwd }).pipe(
        Stream.tap((event) =>
          Effect.sync(() => {
            const status = fold(event);
            if (status) onStatus(status);
          }),
        ),
      );
      return drainStreamUntilUnsubscribe(stream);
    },

    subscribeProjectClones: (_cwd, onClones) =>
      drainStreamUntilUnsubscribe(
        subscribe(WS_METHODS.subscribeProjectClones, {}).pipe(
          Stream.tap((clones) => Effect.sync(() => onClones(clones))),
        ),
      ),

    runGitStackedAction: (input, onProgress) => {
      let finished: GitRunStackedActionResult | null = null;
      return runtime.runPromise(
        runStream(WS_METHODS.gitRunStackedAction, {
          actionId: `tui-action-${++gitActionSeq}`,
          cwd: input.cwd,
          action: input.action,
          ...(input.commitMessage ? { commitMessage: input.commitMessage } : {}),
          ...(input.featureBranch !== undefined ? { featureBranch: input.featureBranch } : {}),
          ...(input.filePaths ? { filePaths: input.filePaths } : {}),
        }).pipe(
          // The stream ends when the action completes; an action_failed event (a
          // GitActionFailure, with its remedy) or a failed stream surfaces as a
          // rejected promise.
          Stream.runForEach((event) => {
            onProgress?.(event);
            if (event.kind === "action_failed")
              return Effect.fail(new GitActionFailure(event.message, event.cta ?? null));
            if (event.kind === "action_finished") finished = event.result;
            return Effect.void;
          }),
          Effect.map(() => finished),
        ),
      );
    },

    runGitPull: (cwd) =>
      runtime.runPromise(request(WS_METHODS.vcsPull, { cwd }).pipe(Effect.asVoid)),

    getTurnDiff: (threadId, toTurnCount) =>
      runtime.runPromise(
        request(ORCHESTRATION_V2_WS_METHODS.getTurnDiff, {
          threadId,
          fromTurnCount: NonNegativeInt.make(Math.max(0, toTurnCount - 1)),
          toTurnCount: NonNegativeInt.make(toTurnCount),
        }).pipe(Effect.map((result) => result.diff)),
      ),

    searchThread: (input) =>
      runtime.runPromise(request(ORCHESTRATION_V2_WS_METHODS.searchThread, input)),

    searchMessages: (query) =>
      runtime.runPromise(
        request(ORCHESTRATION_V2_WS_METHODS.searchThreads, { query }).pipe(
          Effect.map(({ matches }) => ({ matches, unasked: [] })),
        ),
      ),

    getFullThreadDiff: (threadId, toTurnCount) =>
      runtime.runPromise(
        request(ORCHESTRATION_V2_WS_METHODS.getFullThreadDiff, {
          threadId,
          toTurnCount: NonNegativeInt.make(toTurnCount),
        }).pipe(Effect.map((result) => result.diff)),
      ),

    getCommandOutput: (threadId, itemId) =>
      runtime.runPromise(
        request(ORCHESTRATION_V2_WS_METHODS.getCommandOutput, {
          threadId,
          itemId: itemId as never,
        }),
      ),

    getFileChangeDiff: (threadId, itemId) =>
      runtime.runPromise(
        request(ORCHESTRATION_V2_WS_METHODS.getFileChangeDiff, {
          threadId,
          itemId: itemId as never,
        }).pipe(Effect.map((result) => result.diff)),
      ),

    listModels: () =>
      runtime.runPromise(
        request(WS_METHODS.serverGetConfig, {}).pipe(
          Effect.map((config) => flattenModelOptions(config.providers)),
        ),
      ),

    getServerConfig: () => runtime.runPromise(request(WS_METHODS.serverGetConfig, {})),

    // An MC elsewhere mounts nothing here, and one that does not describe
    // itself is not taken to run here.
    localPathFor: async (path, environmentId) => {
      const [config, ours] = await Promise.all([
        runtime.runPromise(request(WS_METHODS.serverGetConfig, {})).catch(() => null),
        thisMachineId(),
      ]);
      if (!config) return { problem: FILES_ELSEWHERE };
      const theirs = config.environment.platform.machineId;
      if (!hostedHere({ ours, theirs, own, origin: origin() })) return { problem: FILES_ELSEWHERE };
      if (environmentId === undefined) return { path };
      const answer = await runtime
        .runPromise(
          request(WS_METHODS.filesLocalPath, {
            environmentId: TrimmedNonEmptyString.make(environmentId),
            path: FolderPath.make(path),
          }),
        )
        // An MC from before files.localPath has no folders to offer.
        .catch(() => null);
      if (answer === null) return { problem: FILES_ELSEWHERE };
      return "path" in answer ? { path: answer.path } : { problem: answer.message };
    },

    listRefs: (cwd, query) => runtime.runPromise(readRefs(cwd, query)),

    followRefs: (cwd, onListed) =>
      drainStreamUntilUnsubscribe(
        Stream.unwrap(
          Effect.gen(function* () {
            const { session } = yield* EnvironmentSupervisor;
            const readOn = yield* SubscriptionRef.get(session);
            return SubscriptionRef.changes(session).pipe(
              Stream.filter((now) => now !== readOn),
              Stream.switchMap((now) =>
                Option.isNone(now)
                  ? Stream.empty
                  : Stream.fromEffect(retryWithBackoff("250 millis", () => readRefs(cwd))),
              ),
            );
          }),
        ).pipe(Stream.tap((listed) => Effect.sync(() => onListed(listed)))),
      ),

    switchRef: (cwd, refName) =>
      runtime.runPromise(
        request(WS_METHODS.vcsSwitchRef, {
          cwd: FolderPath.make(cwd),
          refName: TrimmedNonEmptyString.make(refName),
        }),
      ),

    terminalOpen: (input) =>
      runtime.runPromise(
        request(WS_METHODS.terminalOpen, {
          threadId: input.threadId,
          terminalId: input.terminalId,
          cwd: input.cwd,
          worktreePath: input.worktreePath,
          cols: input.cols,
          rows: input.rows,
          ...(input.env ? { env: input.env } : {}),
          ...(input.providerInstanceId ? { providerInstanceId: input.providerInstanceId } : {}),
          ...(input.stopOnSettle === undefined ? {} : { stopOnSettle: input.stopOnSettle }),
        }).pipe(Effect.asVoid),
      ),

    terminalWrite: (threadId, terminalId, data) =>
      runtime.runPromise(
        request(WS_METHODS.terminalWrite, { threadId, terminalId, data }).pipe(Effect.asVoid),
      ),

    terminalResize: (threadId, terminalId, cols, rows) =>
      runtime.runPromise(
        request(WS_METHODS.terminalResize, { threadId, terminalId, cols, rows }).pipe(
          Effect.asVoid,
        ),
      ),

    terminalClear: (threadId, terminalId) =>
      runtime.runPromise(
        request(WS_METHODS.terminalClear, { threadId, terminalId }).pipe(Effect.asVoid),
      ),

    terminalRestart: (input) =>
      runtime.runPromise(request(WS_METHODS.terminalRestart, input).pipe(Effect.asVoid)),

    terminalClose: (threadId, terminalId) =>
      runtime.runPromise(
        request(WS_METHODS.terminalClose, { threadId, terminalId, deleteHistory: true }).pipe(
          Effect.asVoid,
        ),
      ),

    listTerminalIds: (threadId) =>
      runtime.runPromise(
        request(WS_METHODS.terminalList, { threadId }).pipe(
          Effect.map((result) => result.terminalIds),
        ),
      ),

    listEntries: (cwd) =>
      runtime
        .runPromise(
          request(WS_METHODS.projectsListEntries, { cwd }).pipe(Effect.map((r) => r.entries)),
        )
        .catch(() => []),

    searchFiles: (cwd, query) =>
      runtime.runPromise(
        request(WS_METHODS.projectsSearchEntries, { cwd, query, limit: 50, kind: "file" }).pipe(
          Effect.map(({ entries, truncated }) => ({
            paths: entries.map((entry) => entry.path),
            truncated,
          })),
        ),
      ),

    searchEntries: (cwd, query, limit) =>
      runtime.runPromise(
        request(WS_METHODS.projectsSearchEntries, { cwd, query, limit }).pipe(
          Effect.map((r) => r.entries),
        ),
      ),

    readFile: (cwd, relativePath) =>
      runtime
        .runPromise(
          request(WS_METHODS.projectsReadFile, { cwd, relativePath }).pipe(
            Effect.map((r): TuiFileText => ({
              contents: r.contents,
              truncated: r.truncated,
              path: r.relativePath,
            })),
          ),
        )
        .catch((error: unknown) => {
          if (isMissingFile(error)) return null;
          throw error;
        }),

    readFileBase64: (cwd, relativePath) =>
      runtime
        .runPromise(
          request(WS_METHODS.projectsReadFile, { cwd, relativePath, encoding: "base64" }).pipe(
            Effect.map(({ contents, byteLength, truncated }) => ({
              contents,
              byteLength,
              truncated,
            })),
          ),
        )
        .catch(() => null),

    getAttachmentUrl: (attachmentId, file) =>
      runtime
        .runPromise(
          request(WS_METHODS.assetsCreateUrl, {
            resource: { _tag: "attachment", attachmentId, ...file },
          }).pipe(
            Effect.map((result) => {
              try {
                return new URL(result.relativeUrl, origin() || undefined).toString();
              } catch {
                return result.relativeUrl;
              }
            }),
          ),
        )
        .catch(() => null),

    getAttachmentImage: (attachmentId, resolvedUrl) =>
      attachmentImages.load(attachmentId, resolvedUrl),

    dispose: () => {
      disposeWarm();
      attachmentImages.clear();
      return runtime.dispose();
    },
  };
}

export type { OrchestrationShellSnapshot, OrchestrationThread };
