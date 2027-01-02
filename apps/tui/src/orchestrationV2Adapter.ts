import {
  isOrchestrationV2WorkActive,
  type OrchestrationShellSnapshot,
  type OrchestrationThread,
  type OrchestrationThreadActivity,
  type OrchestrationThreadShell,
  type OrchestrationV2Notification,
  type OrchestrationV2Run,
  type OrchestrationV2IdleCompaction,
  type OrchestrationV2ShellSnapshot,
  type OrchestrationV2SideChatSummary,
  type OrchestrationV2Subagent,
  type OrchestrationV2SubagentWorkflow,
  type OrchestrationV2ThreadMoveTarget,
  type OrchestrationV2ThreadProjection,
  type OrchestrationV2ThreadShell,
  type OrchestrationV2TurnItem,
  type ProviderInteractionMode,
  type ThreadPluginMark,
} from "@hal-c2/contracts";
import { type CompactOffer, compactOfferOf } from "@hal-c2/client-runtime/state/compact-offer";
import { deriveThreadCheckpointSummaries } from "@hal-c2/client-runtime/state/thread-checkpoints";
import { canSnooze, userRequests } from "@hal-c2/client-runtime/state/thread-settled";
import {
  deriveLatestThreadRun,
  deriveThreadRuntime,
  latestUnheldRun,
} from "@hal-c2/client-runtime/state/thread-execution";
import { derivePendingBackgroundWork } from "@hal-c2/shared/orchestrationV2PendingBackgroundWork";
import {
  collectComposerContextReferences,
  replaceComposerContextReferences,
} from "@hal-c2/shared/composerContextReferences";
import * as DateTime from "effect/DateTime";
import {
  AGENT_STATES,
  startingState,
  type StartingState,
  subagentStateKey,
  subagentStateWord,
} from "./agentStates.ts";
import { formatTokens } from "./contextWindow.ts";
import { printable, printableEntity } from "./controlCharacters.ts";
import { withCodexFileCitations } from "./codexFileCitations.ts";
import { oneLine, plainLines } from "./format.ts";
import { servedModelName } from "./modelNames.ts";
import { requestKey } from "./requestKey.ts";
import { otherSenderOf } from "./sentByOthers.ts";
import { withoutUltrathinkPrefix } from "./models.ts";
import {
  namedBackgroundTasks,
  onePerWorker,
  otherTasksOf,
  resumedNotification,
  subagentPreview,
  subagentStop,
  type SubagentStop,
  type TuiBackgroundTask,
  type WorkflowMember,
  withSubagentsOfRows,
} from "./subagents.ts";
import { ranOnInstance, selectionChanges } from "./timelineMarks.ts";
import { thoughtPreview } from "./thoughtPreview.ts";

import { callFailed, halC2ToolOf, type TurnItemRecord } from "./toolSummary.ts";
import { DEFAULT_KEY_NAMES, keyed, type KeyNameOf } from "./keymap.ts";

// The TUI still uses its compact legacy-shaped presentation model. Keep that
// compatibility at the connection boundary while the server and shared client
// runtime expose only native orchestration-v2 projections.

const iso = (value: DateTime.Utc): string => DateTime.formatIso(value);
const nullableIso = (value: DateTime.Utc | null): string | null =>
  value === null ? null : iso(value);

/** A machine of the cluster the shell spans. */
export interface TuiMachine {
  /** Its environment id. */
  readonly id: string;
  readonly label: string;
  readonly online: boolean;
  /** The user switched it off for the cluster; absent while it is on. */
  readonly off?: boolean;
  /** Its MC keeps project pins and archives; absent for this machine, and until it has said. */
  readonly projectOrganization?: boolean;
  /** Its MC can start a fresh session in a thread; absent for this machine, and until it has said. */
  readonly freshSessions?: boolean;
  /** The tags its settings hide, null for none; absent for this machine, and until it has said. */
  readonly hiddenTags?: ReadonlyArray<string> | null;
}

export interface OpenRequest {
  readonly id: string;
  readonly kind: ChildRequestKind;
}

export type TuiThreadShell = Omit<OrchestrationThreadShell, "snoozedUntil" | "snoozedAt"> &
  Pick<OrchestrationV2ThreadShell, "lineage"> & {
    // Always present (null when unset) so client-runtime's snooze helpers accept it.
    readonly snoozedUntil: string | null;
    readonly snoozedAt: string | null;
    /** When the question it waits on was asked: a snooze set since then holds over it. */
    readonly pendingUserInputAt?: string | null;
    /** The `requestKey` of every question it waits on. */
    readonly pendingQuestions?: ReadonlyArray<string>;
    /** Set while the user has turned automatic settlement off for the thread. */
    readonly autoSettleDisabledAt?: string | null;
    /** Why the latest run failed, its class, and when a usage limit resets. */
    readonly lastErrorClass?: OrchestrationV2ThreadShell["lastErrorClass"];
    readonly usageLimitResetAt?: string | null;
    /** What the user chose for the limit (resume at its reset); the MC arms it. */
    readonly limitRecovery?: OrchestrationV2ThreadShell["limitRecovery"];
    /** ChatGPT's code for a plan limit: which recovery the thread offers. */
    readonly lastErrorCode?: string | null;
    /**
     * The last message the user typed, not an agent's, a wake's or a delegated result
     * (the Working section's order). Absent from older MCs.
     */
    readonly latestUserAuthoredMessageAt?: string | null;
    /** What compacting it before the next message would summarise, once it is idle long enough. */
    readonly compactOffer?: CompactOffer;
    /** The machine an MC is moving the thread to, until it arrives. */
    readonly moving?: OrchestrationV2ThreadMoveTarget | null;
    /** Set on the row a machine keeps for a thread that left (clusterClient.ts: `movedAway`). */
    readonly movedTo?: OrchestrationV2ThreadMoveTarget | null;
    /** Its machine is away: the row is what that machine last said, and nothing can be asked of it. */
    readonly offline?: boolean;
    /** Only awaited background work is left: the thread reads Waiting, not Working. */
    readonly waitingOnBackground?: boolean;
    /** Why its goal stopped; absent while there is nothing to say, and from an older MC. */
    readonly goalStatus?: OrchestrationV2ThreadShell["goalStatus"];
    /** When the user last looked at it on any device; absent where the MC keeps no visits. */
    readonly lastVisitedAt?: string | null;
    /** When the work it is doing began; see `continueWorkingSince` for work that wakes it. */
    readonly workingSince?: string | null;
    /** All it waits on the user for, newest first, then what its subagents do; absent for none. */
    readonly openRequests?: ReadonlyArray<OpenRequest>;
    /** Its latest run was a wake, not something the user wrote. */
    readonly latestRunAutomatic?: boolean;
    /** What started it when the user did not: one of the MC's kinds, or one newer than this client. */
    readonly latestRunWokenBy?: string;
    /** The request whose title could not be made, until a title is asked for or set again. */
    readonly titleFailed?: { readonly requestId: string };
    /** A monitor its agent set still runs, and wakes it with each line. */
    readonly monitored?: boolean;
    /** It waits on a secret, which only the user can give. */
    readonly hasPendingSecret?: boolean;
    /** What a delegated subagent, at any depth, asks: its thread has no row to say it on. */
    readonly childRequest?: { readonly threadId: string; readonly kind: ChildRequestKind };
    /** What a side chat of it asks: the thread itself waits for nothing. */
    readonly sideChatRequest?: { readonly threadId: string; readonly kind: ChildRequestKind };
    /** Why a starting session has not started work yet. */
    readonly startingAs?: StartingState;
    /** The plugin that started it, such as a code review. */
    readonly plugin?: ThreadPluginMark | null;
    /** What its agent keeps using a lot of; absent while nothing is, and from an older MC. */
    readonly heavyUse?: OrchestrationV2ThreadShell["heavyUse"];
    /** The label of the machine it lives on, when the shell spans several. */
    readonly machine?: string;
    /** The user's tags: a machine's settings can hide threads by them (`host/hiddenThreads.ts`). */
    readonly tags?: ReadonlyArray<string>;
  };
export type TuiProjectShell = OrchestrationShellSnapshot["projects"][number] & {
  /** The label of the machine it is on, when the shell spans several. */
  readonly machine?: string;
  /** That machine's environment id: labels are the user's own and may repeat. */
  readonly machineId?: string;
};
/** A project as lists name it: with its machine when the shell spans several. */
export const projectLabel = (project: {
  readonly title: string;
  readonly machine?: string | undefined;
}): string => (project.machine ? `${project.title} · ${project.machine}` : project.title);

export type TuiShellSnapshot = Omit<OrchestrationShellSnapshot, "threads" | "projects"> & {
  readonly projects: ReadonlyArray<TuiProjectShell>;
  readonly threads: ReadonlyArray<TuiThreadShell>;
  /** Older settled threads `threads` lacks (`TuiClient.readSettledThreads`), counted by project. */
  readonly settledLeftOut?: OrchestrationV2ShellSnapshot["settledLeftOut"];
  /** The cluster's machines, this one first; absent while this machine is alone. */
  readonly machines?: ReadonlyArray<TuiMachine>;
  /**
   * Threads that moved to a machine this client has no list from, and where each went:
   * not rows (nothing here can open them), but a link to one can say where it is.
   */
  readonly movedAway?: ReadonlyArray<{
    readonly id: TuiThreadShell["id"];
    readonly movedTo: OrchestrationV2ThreadMoveTarget;
  }>;
  /**
   * This list with the threads the user hides, which `threads` lacks; absent while no tags are
   * hidden. Read it through `wholeShell` (`host/hiddenThreads.ts`), never to show something.
   */
  readonly whole?: TuiShellSnapshot;
};

function legacyRunState(
  status: OrchestrationV2Run["status"],
): NonNullable<OrchestrationThread["latestTurn"]>["state"] {
  switch (status) {
    case "completed":
      return "completed";
    case "failed":
      return "error";
    case "interrupted":
    case "cancelled":
    case "rolled_back":
      return "interrupted";
    case "preparing":
    case "queued":
    case "starting":
    case "running":
    case "waiting":
      return "running";
  }
}

function legacySessionStatus(
  status: NonNullable<ReturnType<typeof deriveThreadRuntime>>["status"],
): NonNullable<OrchestrationThread["session"]>["status"] {
  switch (status) {
    case "preparing":
    case "queued":
    case "starting":
      return "starting";
    case "running":
    case "waiting":
      return "running";
    case "completed":
      return "ready";
    case "failed":
      return "error";
    case "interrupted":
    case "cancelled":
    case "rolled_back":
      return "interrupted";
    case "idle":
      return "idle";
  }
}

function shellLatestTurn(
  thread: OrchestrationV2ThreadShell,
): OrchestrationThreadShell["latestTurn"] {
  if (thread.latestRunId === null) return null;
  const status = thread.status === "idle" ? "completed" : thread.status;
  return {
    turnId: thread.latestRunId as unknown as NonNullable<
      OrchestrationThreadShell["latestTurn"]
    >["turnId"],
    state: legacyRunState(status),
    requestedAt: nullableIso(thread.latestRunRequestedAt ?? null) ?? iso(thread.createdAt),
    startedAt: nullableIso(thread.latestRunStartedAt ?? null),
    completedAt: nullableIso(thread.latestRunCompletedAt ?? null),
    assistantMessageId: null,
  };
}

function shellSession(thread: OrchestrationV2ThreadShell): OrchestrationThreadShell["session"] {
  if (thread.latestRunId === null && thread.activeProviderThreadId === null) return null;
  const status = thread.activityRunStatus ?? thread.status;
  return {
    threadId: thread.id,
    status: legacySessionStatus(status),
    providerName: null,
    providerInstanceId: thread.providerInstanceId,
    runtimeMode: thread.runtimeMode,
    activeTurnId:
      thread.activeRunId === null
        ? null
        : (thread.activeRunId as unknown as NonNullable<
            OrchestrationThreadShell["session"]
          >["activeTurnId"]),
    lastError: (thread.lastError ? printable(thread.lastError) : null) as NonNullable<
      OrchestrationThreadShell["session"]
    >["lastError"],
    updatedAt: iso(thread.updatedAt),
  };
}

/**
 * Whether the thread is held by background work: any task the MC lists as holding it
 * (`pendingBackgroundTasks`), whatever else runs beside it, as the desktop reads it
 * (sidebar_model.rs). A usage limit is what needs the user, so it never reads Waiting.
 */
export function waitsOnBackground(
  thread: Pick<OrchestrationV2ThreadShell, "pendingBackgroundTasks" | "status" | "lastErrorClass">,
): boolean {
  if ((thread.pendingBackgroundTasks ?? []).length === 0) return false;
  return !(thread.status === "failed" && thread.lastErrorClass === "usage_limit");
}

const openRequestsOf = (requests: ReturnType<typeof userRequests>): ReadonlyArray<OpenRequest> =>
  requests.map(({ id, kind, secret }) => ({
    id,
    kind: secret ? "secret" : kind === "user_input" ? "input" : "approval",
  }));

export function presentTuiThreadShell(thread: OrchestrationV2ThreadShell): TuiThreadShell {
  const startingAs = startingState(thread.activityRunStatus ?? thread.status);
  const requests = userRequests(thread);
  const openRequests = openRequestsOf(requests);
  const questions = requests.filter((request) => request.kind === "user_input");
  return {
    id: thread.id,
    projectId: thread.projectId,
    title: thread.title,
    lineage: thread.lineage,
    modelSelection: thread.modelSelection,
    runtimeMode: thread.runtimeMode,
    interactionMode: thread.interactionMode,
    ...(thread.selectionRevision === undefined
      ? {}
      : { selectionRevision: thread.selectionRevision }),
    branch: thread.branch,
    worktreePath: thread.worktreePath,
    pullRequests: thread.pullRequests ?? [],
    latestTurn: shellLatestTurn(thread),
    createdAt: iso(thread.createdAt),
    updatedAt: iso(thread.updatedAt),
    archivedAt: nullableIso(thread.archivedAt),
    settledOverride: thread.settledOverride,
    settledAt: nullableIso(thread.settledAt),
    snoozedUntil: nullableIso(thread.snoozedUntil ?? null),
    snoozedAt: nullableIso(thread.snoozedAt ?? null),
    autoSettleDisabledAt: nullableIso(thread.autoSettleDisabledAt ?? null),
    ...(thread.tags?.length ? { tags: thread.tags } : {}),
    pinnedAt: nullableIso(thread.pinnedAt ?? null),
    pinOrderKey: thread.pinOrderKey ?? null,
    activeOrderKey: thread.activeOrderKey ?? null,
    titleRegeneration:
      thread.titleRegeneration == null
        ? null
        : {
            requestId: thread.titleRegeneration.requestId,
            startedAt: iso(thread.titleRegeneration.startedAt),
          },
    session: shellSession(thread),
    ...(thread.lastErrorClass ? { lastErrorClass: thread.lastErrorClass } : {}),
    ...(thread.usageLimitResetAt ? { usageLimitResetAt: thread.usageLimitResetAt } : {}),
    ...(thread.limitRecovery ? { limitRecovery: thread.limitRecovery } : {}),
    ...(thread.lastErrorCode ? { lastErrorCode: thread.lastErrorCode } : {}),
    latestUserMessageAt: nullableIso(thread.latestUserMessageAt),
    ...(thread.latestUserAuthoredMessageAt === undefined
      ? {}
      : { latestUserAuthoredMessageAt: nullableIso(thread.latestUserAuthoredMessageAt) }),
    hasPendingApprovals: requests.length > questions.length,
    hasPendingUserInput: questions.length > 0,
    ...(openRequests.length === 0 ? {} : { openRequests }),
    ...(thread.compactOffer ? { compactOffer: compactOfferOf(thread)! } : {}),
    ...(thread.latestRunAutomatic ? { latestRunAutomatic: true } : {}),
    ...(thread.latestRunWokenBy ? { latestRunWokenBy: thread.latestRunWokenBy } : {}),
    ...(thread.titleFailed ? { titleFailed: { requestId: thread.titleFailed.requestId } } : {}),
    ...((thread.runningBackgroundTasks ?? []).some((task) => task.taskType === "monitor")
      ? { monitored: true }
      : {}),
    ...(questions.some((request) => request.secret) ? { hasPendingSecret: true } : {}),
    ...(questions[0]
      ? {
          pendingUserInputAt: iso(questions[0].createdAt),
          pendingQuestions: questions.map(({ id, createdAt }) =>
            requestKey({ requestId: id, createdAt: iso(createdAt) }),
          ),
        }
      : {}),
    hasActionableProposedPlan: thread.hasActionableProposedPlan,
    backgroundLiveness: (thread.pendingBackgroundTasks?.length ?? 0) > 0 ? "working" : null,
    ...(waitsOnBackground(thread) ? { waitingOnBackground: true } : {}),
    ...(thread.goalStatus ? { goalStatus: thread.goalStatus } : {}),
    ...(thread.heavyUse ? { heavyUse: thread.heavyUse } : {}),
    ...(thread.lastVisitedAt === undefined
      ? {}
      : { lastVisitedAt: nullableIso(thread.lastVisitedAt) }),
    workingSince: nullableIso(thread.activityRunStartedAt ?? thread.latestRunStartedAt ?? null),
    ...(startingAs === null ? {} : { startingAs }),
    ...(thread.moving ? { moving: thread.moving } : {}),
    ...(thread.movedTo ? { movedTo: thread.movedTo } : {}),
    ...(thread.plugin ? { plugin: thread.plugin } : {}),
  };
}

const isBusy = (thread: TuiThreadShell): boolean =>
  thread.session?.status === "running" ||
  thread.session?.status === "starting" ||
  thread.waitingOnBackground === true;

/**
 * `next` with the working time of a thread that never came to rest since `previous`, though
 * another run took over: a background wake or a message the agent queued goes on with the same
 * work, so only a message the user typed starts a fresh timer. The MC's rows carry the start of
 * the current run alone. With nothing to carry it is `next` itself: a new object reads as a
 * changed list to everything that draws from it.
 */
export function continueWorkingSince(
  previous: TuiShellSnapshot | null,
  next: TuiShellSnapshot,
): TuiShellSnapshot {
  if (previous === null) return next;
  const before = new Map(previous.threads.map((thread) => [thread.id, thread]));
  let carried = false;
  const threads = next.threads.map((thread) => {
    const known = before.get(thread.id);
    if (
      !known?.workingSince ||
      !thread.workingSince ||
      known.workingSince >= thread.workingSince ||
      thread.latestUserAuthoredMessageAt === undefined ||
      known.latestUserAuthoredMessageAt !== thread.latestUserAuthoredMessageAt ||
      !isBusy(known)
    ) {
      return thread;
    }
    carried = true;
    return { ...thread, workingSince: known.workingSince };
  });
  return carried ? { ...next, threads } : next;
}

/**
 * Whether this is a delegated subagent's own thread: it lives in its parent's agents panel,
 * so the list, the project rollups and the alerts leave it out.
 */
export const isSubagentThread = (thread: {
  readonly lineage?: TuiThreadShell["lineage"] | undefined;
}): boolean => thread.lineage?.relationshipToParent === "subagent";

/** Whether this is a side chat of the thread it was forked from, which it opens beside and goes with. */
export const isSideChat = (thread: {
  readonly lineage?: TuiThreadShell["lineage"] | undefined;
}): boolean => thread.lineage?.sideChat === true;

/**
 * A thread's row, and a row for each of its side chats. The MC sends none of those: `sideChats`
 * on their thread's names them, with no more than their title and what they ask. The rest is the
 * thread's until the side chat is read (`asRead`).
 */
export function withSideChats(
  thread: TuiThreadShell,
  sideChats: ReadonlyArray<OrchestrationV2SideChatSummary> | undefined,
): ReadonlyArray<TuiThreadShell> {
  const chats = (sideChats ?? []).map((chat): TuiThreadShell => {
    const openRequests = openRequestsOf(chat.pendingRuntimeRequests);
    const createdAt = iso(chat.createdAt);
    return {
      id: chat.threadId,
      projectId: thread.projectId,
      title: chat.title,
      lineage: {
        rootThreadId: thread.lineage?.rootThreadId ?? thread.id,
        parentThreadId: thread.id,
        relationshipToParent: "fork",
        sideChat: true,
      },
      modelSelection: thread.modelSelection,
      runtimeMode: thread.runtimeMode,
      interactionMode: thread.interactionMode,
      branch: thread.branch,
      worktreePath: thread.worktreePath,
      pullRequests: [],
      latestTurn: null,
      createdAt,
      updatedAt: createdAt,
      archivedAt: null,
      settledOverride: null,
      settledAt: null,
      snoozedUntil: null,
      snoozedAt: null,
      pinnedAt: null,
      pinOrderKey: null,
      activeOrderKey: null,
      titleRegeneration: null,
      session: null,
      latestUserMessageAt: null,
      hasPendingApprovals: openRequests.some(({ kind }) => kind === "approval"),
      hasPendingUserInput: openRequests.some(({ kind }) => kind !== "approval"),
      ...(openRequests.length === 0 ? {} : { openRequests }),
      hasActionableProposedPlan: false,
      backgroundLiveness: null,
      // Its own: what its thread is tagged with hides it too (`visibleThreads`).
      ...(chat.tags?.length ? { tags: chat.tags } : {}),
      ...(thread.machine === undefined ? {} : { machine: thread.machine }),
    };
  });
  return [thread, ...chats];
}

/** Each thread says what a side chat of it among `threads` asks: an approval first. */
function withSideChatRequests(
  threads: ReadonlyArray<TuiThreadShell>,
): ReadonlyArray<TuiThreadShell> {
  const requests = new Map<string, NonNullable<TuiThreadShell["sideChatRequest"]>>();
  for (const chat of threads) {
    const parent = chat.openRequests && isSideChat(chat) ? chat.lineage.parentThreadId : null;
    if (parent === null) continue;
    for (const { kind } of chat.openRequests!) {
      const known = requests.get(parent);
      if (!known || (kind === "approval" && known.kind !== "approval"))
        requests.set(parent, { threadId: chat.id, kind });
    }
  }
  if (requests.size === 0) return threads;
  return threads.map((thread) => {
    const sideChatRequest = requests.get(thread.id);
    return sideChatRequest ? { ...thread, sideChatRequest } : thread;
  });
}

/**
 * The rows, each saying what the threads under it among them ask of the user. It is done once, on
 * the whole list with every thread the user hides left out (`host/hiddenThreads.ts`), so a row
 * never speaks for a thread that is not shown.
 */
export const withWhatIsAsked = (
  threads: ReadonlyArray<TuiThreadShell>,
): ReadonlyArray<TuiThreadShell> => withChildRequests(withSideChatRequests(threads));

/** A side chat's row with what its thread says of it, itself while that is what it says already. */
export function asRead(row: TuiThreadShell, thread: OrchestrationThread): TuiThreadShell {
  const facts = ({
    title,
    modelSelection,
    runtimeMode,
    interactionMode,
    latestTurn,
    session,
  }: Pick<
    TuiThreadShell,
    "title" | "modelSelection" | "runtimeMode" | "interactionMode" | "latestTurn" | "session"
  >) => ({ title, modelSelection, runtimeMode, interactionMode, latestTurn, session });
  const said = facts(thread);
  return JSON.stringify(facts(row)) === JSON.stringify(said) ? row : { ...row, ...said };
}

/** The thread whose row stands for `threadId` in the lists: a side chat's is its parent's. */
export function listedAs(
  threads: ReadonlyArray<TuiThreadShell> | undefined,
  threadId: string,
): string {
  const row = threads?.find(({ id }) => id === threadId);
  return (row && isSideChat(row) ? row.lineage.parentThreadId : null) ?? threadId;
}

/** What a subagent asks. Its parent's agent can answer an `input`; the others are the user's. */
export type ChildRequestKind = "approval" | "secret" | "input";

/**
 * Whether the user may snooze a thread now: the server's rule, and what a subagent asks of the
 * user holds its parent as the thread's own approval does.
 */
export const mayBeSnoozed = (thread: TuiThreadShell, now: string): boolean =>
  (thread.childRequest?.kind ?? "input") === "input" && canSnooze(thread, { now });

/** Whether the sidebar counts and lists this thread as one of the user's own. */
export const isOwnThread = (thread: {
  readonly archivedAt?: string | null | undefined;
  readonly lineage?: TuiThreadShell["lineage"] | undefined;
}): boolean => thread.archivedAt == null && !isSubagentThread(thread) && !isSideChat(thread);

/**
 * A delegated subagent's thread has no row, so what it asks shows on the nearest thread that
 * has one: `childRequest` offers it there. Only an approval or a secret marks that thread as
 * needing the user, since its agent can answer a question; one whose subagent ended is left to
 * the subagent's own thread. The thread's own request comes first, then an approval, a secret
 * and a question. A subagent can run on another machine than its parent.
 */
function withChildRequests(threads: ReadonlyArray<TuiThreadShell>): ReadonlyArray<TuiThreadShell> {
  const asking = threads.filter(
    (thread) =>
      isSubagentThread(thread) &&
      thread.archivedAt === null &&
      (thread.hasPendingApprovals || (thread.hasPendingUserInput && isBusy(thread))),
  );
  if (asking.length === 0) return threads;
  const byId = new Map(threads.map((thread) => [thread.id as string, thread]));
  const requests = new Map<string, TuiThreadShell>();
  const asked = new Map<string, ReadonlyArray<OpenRequest>>();
  const kindOf = (child: TuiThreadShell): ChildRequestKind =>
    child.hasPendingApprovals ? "approval" : child.hasPendingSecret ? "secret" : "input";
  const first: ReadonlyArray<ChildRequestKind> = ["approval", "secret", "input"];
  for (const child of asking) {
    const seen = new Set<string>();
    let owner: TuiThreadShell | undefined = child;
    while (owner && isSubagentThread(owner) && !seen.has(owner.id)) {
      seen.add(owner.id);
      owner = byId.get(owner.lineage.parentThreadId ?? "");
    }
    if (!owner || isSubagentThread(owner)) continue;
    // A question of its own is its starter's agent's to answer.
    const ofUser = (child.openRequests ?? []).filter(({ kind }) => kind !== "input");
    if (ofUser.length > 0) asked.set(owner.id, [...(asked.get(owner.id) ?? []), ...ofUser]);
    const known = requests.get(owner.id);
    if (!known || first.indexOf(kindOf(child)) < first.indexOf(kindOf(known))) {
      requests.set(owner.id, child);
    }
  }
  return threads.map((row) => {
    const child = requests.get(row.id);
    const ofChildren = asked.get(row.id) ?? [];
    const thread =
      ofChildren.length > 0
        ? { ...row, openRequests: [...(row.openRequests ?? []), ...ofChildren] }
        : row;
    if (!child || thread.hasPendingApprovals || thread.hasPendingUserInput) return thread;
    const kind = kindOf(child);
    return {
      ...thread,
      hasPendingApprovals: kind === "approval",
      hasPendingUserInput: kind === "secret",
      ...(kind === "secret" && child.pendingUserInputAt
        ? { pendingUserInputAt: child.pendingUserInputAt }
        : {}),
      childRequest: { threadId: child.id, kind },
    };
  });
}

export function presentTuiShell(snapshot: OrchestrationV2ShellSnapshot): TuiShellSnapshot {
  const sourceThreads = [...snapshot.threads, ...snapshot.archivedThreads];
  const updatedAt = sourceThreads.reduce(
    (latest, thread) => {
      const candidate = iso(thread.updatedAt);
      return candidate > latest ? candidate : latest;
    },
    snapshot.projects.reduce(
      (latest, project) => (project.updatedAt > latest ? project.updatedAt : latest),
      "1970-01-01T00:00:00.000Z",
    ),
  );
  return {
    snapshotSequence: snapshot.snapshotSequence,
    projects: snapshot.projects,
    threads: sourceThreads.flatMap((thread) =>
      withSideChats(presentTuiThreadShell(thread), thread.sideChats),
    ),
    updatedAt,
    ...(snapshot.settledLeftOut ? { settledLeftOut: snapshot.settledLeftOut } : {}),
  };
}

function itemStatus(item: OrchestrationV2TurnItem): string {
  switch (item.status) {
    case "idle":
    case "pending":
    case "running":
    case "waiting":
      return "inProgress";
    case "completed":
      return "completed";
    case "failed":
      return "failed";
    case "cancelled":
    case "interrupted":
      return "stopped";
  }
}

/** The MC projects a read as a search for the one file it read (acp/thread_runtime.ex). */
function isFileRead(item: Extract<OrchestrationV2TurnItem, { type: "file_search" }>): boolean {
  return item.results?.length === 1 && item.results[0]?.fileName === item.pattern;
}

const isThinking = (item: Extract<OrchestrationV2TurnItem, { type: "reasoning" }>) =>
  item.streaming || item.status === "running";

/**
 * Reasoning reads "Thinking" while it is written; once it is done, what was
 * thought ("Thought" when there are no words).
 */
function reasoningLabel(item: Extract<OrchestrationV2TurnItem, { type: "reasoning" }>): string {
  return isThinking(item) ? "Thinking" : thoughtPreview(item.text ?? "", "Thought");
}

/** When it was asked, which tells it from an earlier request that had its id. */
const askedAt = (
  request: OrchestrationV2ThreadProjection["runtimeRequests"][number] | undefined,
): { askedAt?: string } => (request ? { askedAt: iso(request.createdAt) } : {});

/** How an answered approval ended, as its row's status (a pending one carries none). */
function approvalOutcome(
  request: OrchestrationV2ThreadProjection["runtimeRequests"][number] | undefined,
): { status?: string } {
  if (!request || request.status === "pending") return {};
  if (request.decision === "decline") return { status: "declined" };
  if (request.decision === "cancel" || request.status !== "resolved") return { status: "stopped" };
  return { status: "completed" };
}

/** "attempt 2 of 5", as far as the provider says. */
function retryLabel(
  retry: NonNullable<Extract<OrchestrationV2TurnItem, { type: "error" }>["retry"]>,
) {
  return retry.maxAttempts === null
    ? `attempt ${retry.attempt}`
    : `attempt ${retry.attempt} of ${retry.maxAttempts}`;
}

/** What a compaction did or is doing, as the desktop's marker says it (timeline.rs). */
function compactionWords(status: OrchestrationV2TurnItem["status"]): string {
  switch (status) {
    case "failed":
      return "Context compaction failed";
    case "cancelled":
    case "interrupted":
      return "Context compaction stopped";
    case "completed":
      return "Context compacted";
    default:
      return "Compacting context";
  }
}

function itemSummary(item: OrchestrationV2TurnItem): string {
  if (item.type === "reasoning") return reasoningLabel(item);
  // A request the provider is trying again is a retry, not the turn's failure.
  if (item.type === "error" && item.retry) return "Provider retry";
  if (item.title?.trim()) return item.title.trim();
  switch (item.type) {
    case "command_execution":
      return "Ran command";
    case "file_change":
      return `Changed ${item.fileName}`;
    case "file_search":
      return isFileRead(item) ? "Read file" : "Searched files";
    case "web_search":
      return "Searched the web";
    case "approval_request":
      return "Approval requested";
    case "user_input_request":
      return "Input requested";
    case "error":
      return item.failure.message;
    case "system_notice":
      return item.message;
    case "notification":
      return item.summary;
    case "subagent":
      return "Subagent";
    case "dynamic_tool":
      return halC2ToolOf(item as TurnItemRecord)?.displayName ?? item.toolName ?? "Used tool";
    case "compaction":
      return compactionWords(item.status);
    case "handoff":
      return "Context handoff";
    case "fork":
      return "Conversation fork";
    case "thread_created":
      return "Created thread";
    case "run_interrupt_request":
    case "run_interrupt_result":
      return item.message;
    case "checkpoint":
      return "Checkpoint captured";
    case "proposed_plan":
      return "Proposed plan";
    case "todo_list":
      return "Updated plan";
    case "user_message":
    case "assistant_message":
      return "Message";
  }
}

/** How a task's report marks what became of the task, in the words of the subagent's own row. */
const NOTICE_OUTCOMES: Partial<Record<OrchestrationV2Notification["outcome"], object>> = {
  completed: { status: "completed", statusLabel: subagentStateWord("done") },
  failed: { status: "failed", statusLabel: subagentStateWord("failed") },
  cancelled: { status: "stopped", statusLabel: subagentStateWord("stopped") },
  // It goes on: the news is what it asks or says, not that it ended.
  updated: { status: "stopped", statusLabel: "Updated" },
};

/** The run states in which a notice's `interrupt` still stops something. */
const NOTICE_RUN_WORKING = new Set(["preparing", "starting", "running", "waiting"]);

/** Esc stops the thread's turn (composerState `interrupt`), the same `run.interrupt` the desktop's Stop sends. */
/** A notice's actions as the timeline words them: the action whose key leads, and what it does. */
export const NOTICE_HINTS = {
  interrupt: { action: "composer.escape", does: "stops this turn" },
  allowHost: { action: "composer.notice.allowHost", does: "allows it" },
} as const;

/** A notice's hint with the default key; the timeline names the key bound now. */
export const noticeHint = (
  { action, does }: (typeof NOTICE_HINTS)[keyof typeof NOTICE_HINTS],
  keyName: KeyNameOf = DEFAULT_KEY_NAMES,
): string => keyed(keyName(action), does)[0] ?? "";

const NOTICE_ACTION_HINTS: Record<string, string> = {
  interrupt: noticeHint(NOTICE_HINTS.interrupt),
};

type SystemNotice = Extract<OrchestrationV2TurnItem, { type: "system_notice" }>;

/** A refused host the notice still offers to allow (`sandbox-host.allow`), until the MC marks it allowed. */
const allowableHostOf = (item: SystemNotice) =>
  item.sandboxHost !== undefined && item.allowed !== true && item.actions?.includes("allowHost")
    ? { itemId: item.id as string, host: item.sandboxHost }
    : null;

/**
 * What a notice's actions read as in the timeline: the key for each action it
 * still offers. A notice offers `interrupt` only while its own run works.
 */
export function noticeActionHints(
  item: Extract<OrchestrationV2TurnItem, { type: "system_notice" }>,
  projection: Pick<OrchestrationV2ThreadProjection, "runs" | "turnItems">,
): string[] {
  const run = projection.runs.find((candidate) => candidate.id === item.runId);
  const stop =
    run && NOTICE_RUN_WORKING.has(run.status)
      ? (item.actions ?? []).flatMap((action) => NOTICE_ACTION_HINTS[action] ?? [])
      : [];
  // The allow key allows the thread's latest refusal, so only that notice names the key.
  // Only a notice that offers it scans for the latest: most notices never do.
  if (allowableHostOf(item) === null) return stop;
  const latest = projection.turnItems.findLast(
    (candidate): candidate is SystemNotice =>
      candidate.type === "system_notice" && allowableHostOf(candidate) !== null,
  );
  return latest?.id === item.id ? [...stop, noticeHint(NOTICE_HINTS.allowHost)] : stop;
}

function itemPayload(
  item: OrchestrationV2TurnItem,
  projection: OrchestrationV2ThreadProjection,
): Record<string, unknown> {
  // A command whose exit or output says it failed, or HAL-C2's tool answering with
  // an error, failed though the provider finished it.
  const status =
    item.status === "completed" && callFailed(item as TurnItemRecord) ? "failed" : itemStatus(item);
  switch (item.type) {
    case "reasoning":
      // Finished reasoning's label is its text, so it is not previewed twice.
      return {
        title: reasoningLabel(item),
        detail: isThinking(item) ? item.text : null,
        status,
      };
    case "command_execution":
      return {
        title: itemSummary(item),
        detail: item.output,
        itemType: item.type,
        status,
        data: {
          item: { command: item.input, result: { output: item.output } },
        },
      };
    case "file_change":
      return {
        title: itemSummary(item),
        // What went wrong, else how much changed; the lines themselves open in the diff viewer.
        // A diff the MC did not count (one kept before it counted Codex's) says nothing here.
        detail:
          item.failure ??
          (item.hasDiff && item.additions !== undefined && item.deletions !== undefined
            ? `+${item.additions} -${item.deletions}`
            : undefined),
        itemType: item.type,
        status,
        data: { item: { path: item.fileName } },
      };
    case "file_search":
      return {
        title: itemSummary(item),
        detail: item.pattern,
        icon: isFileRead(item) ? "fileRead" : "fileSearch",
        status,
      };
    case "web_search":
      return {
        title: itemSummary(item),
        itemType: item.type,
        detail: item.patterns?.join(", "),
        status,
      };
    case "dynamic_tool":
      return {
        title: itemSummary(item),
        itemType: "dynamic_tool_call",
        // The web's work entries show a tool the provider did not classify as a wrench.
        icon: "mcp",
        status,
        data: { item: { input: item.input, result: item.output } },
      };
    case "subagent": {
      // The model is the subagent's own, never the parent thread's.
      const model = projection.subagents.find((entry) => entry.id === item.subagentId)?.model;
      // A subagent that ended shows its answer; one at work, its latest word.
      const settled = !["pending", "running", "waiting"].includes(item.status);
      const said = settled
        ? subagentPreview(item.result) || subagentPreview(item.progress)
        : subagentPreview(item.progress) || subagentPreview(item.result);
      const state = subagentStateKey(item.status, item.waitingOn);
      const detail = [model, said || item.prompt]
        .filter((part): part is string => typeof part === "string" && part.trim().length > 0)
        .join(" · ");
      return {
        title: itemSummary(item),
        detail,
        icon: "subagent",
        // The running mark is for a state that moves (spin or pulse). An idle subagent
        // waits to be resumed and a waiting one on the user: both are still.
        status:
          status === "inProgress" && AGENT_STATES[state].motion === "none" ? "stopped" : status,
        statusLabel: subagentStateWord(state),
        childThreadId: item.childThreadId,
        ...(model ? { model } : {}),
      };
    }
    case "approval_request": {
      const request = projection.runtimeRequests.find(
        (candidate) => candidate.id === item.requestId,
      );
      return {
        requestId: item.requestId,
        requestKind: item.requestKind,
        detail: item.prompt,
        ...askedAt(request),
        ...approvalOutcome(request),
        // What the user told the agent when declining (the request keeps it too).
        ...(item.feedback ? { feedback: item.feedback } : {}),
        ...(item.options ? { options: item.options } : {}),
        ...(item.appName ? { appName: item.appName } : {}),
        // Why the provider asked, and in Full access which check still did.
        ...(item.reason ? { reason: item.reason } : {}),
        ...(item.fullAccessOverride ? { fullAccessOverride: item.fullAccessOverride } : {}),
        // The provider process that asked is gone: nothing can take the answer.
        ...(request?.responseCapability.type === "not_resumable" ? { notResumable: true } : {}),
      };
    }
    case "todo_list": {
      const plan = projection.plans.find((candidate) => candidate.id === item.planId);
      const run = projection.runs.find((candidate) => candidate.id === item.runId);
      const done = item.steps.filter((step) => step.status === "completed").length;
      return {
        // The row opens into the steps, which stay there once the list is done.
        ...(item.steps.length > 0 ? { detail: `${done}/${item.steps.length} done` } : {}),
        // Whose list it is: another provider the thread goes on with does not work on it.
        ...(run ? { providerInstanceId: run.providerInstanceId } : {}),
        explanation: plan?.kind === "todo_list" ? printableEntity(plan.explanation ?? null) : null,
        plan:
          plan?.kind === "todo_list"
            ? printableEntity(plan.steps).map((step) => ({
                step: step.text,
                status: step.status === "running" ? "inProgress" : step.status,
              }))
            : [],
      };
    }
    case "user_input_request": {
      const request = projection.runtimeRequests.find(
        (candidate) => candidate.id === item.requestId,
      );
      return {
        requestId: item.requestId,
        // How it ended tells an answer from a stopped or expired question; the item's
        // own status may only be its run's.
        ...askedAt(request),
        ...(request ? { requestStatus: request.status } : {}),
        questions: item.questions.map((question) => ({
          ...question,
          multiSelect: question.multiSelect === true,
        })),
      };
    }
    case "notification": {
      const resumed = resumedNotification(item, projection);
      if (resumed) {
        const { state, ...row } = resumed;
        // As its own row marks it: one waiting on the user is still, not running.
        const moving = AGENT_STATES[state].motion !== "none";
        return { ...row, icon: "subagent", status: moving ? "inProgress" : "stopped" };
      }
      // A delegated task's report names its worker: the row links to the worker's
      // thread and previews the result, as the subagent row does, with how the task
      // ended then, whatever the worker does now. Other notifications keep the plain row.
      const { source } = item;
      const told =
        source.kind === "delegated_task" && source.taskIds.length === 1
          ? projection.subagents.find((task) => task.id === source.taskIds[0])
          : undefined;
      // Older ones name only the task.
      const workerThreadId = item.workerThreadId ?? told?.childThreadId;
      return workerThreadId
        ? {
            title: itemSummary(item),
            detail:
              // What it reported leads: it is the news, and the row clips its tail.
              [item.selectionChange, subagentPreview(item.detail), told?.model]
                .filter(Boolean)
                .join(" · ") || undefined,
            icon: "subagent",
            ...(NOTICE_OUTCOMES[item.outcome] ?? { status }),
            childThreadId: workerThreadId,
            ...(told?.model ? { model: told.model } : {}),
          }
        : {
            title: itemSummary(item),
            status,
            data: item,
            ...(item.selectionChange ? { detail: item.selectionChange } : {}),
          };
    }
    case "system_notice": {
      // A titled notice's row shows its title, so the message moves to the detail.
      const hints = noticeActionHints(item, projection);
      // The key leads: the row clips its tail.
      const detail = [
        ...hints,
        item.title?.trim() && item.title.trim() !== item.message ? item.message : "",
      ]
        .filter((part) => part !== "")
        .join(" · ");
      return {
        title: itemSummary(item),
        ...(detail ? { detail } : {}),
        status,
        data: item,
      };
    }
    // The MC titles a run's end "Interrupted" and its message says who stopped it, or why
    // a hook did (turn_writer.ex `stopped_by`). The row leads with the message: it clips its tail.
    case "run_interrupt_result":
      return { title: item.message, status, data: item };
    case "error":
      if (item.retry) {
        return {
          title: "Provider retry",
          detail: `${retryLabel(item.retry)} · ${item.failure.message}`,
          status,
          data: item,
        };
      }
      // The MC titles the failures it names itself ("Turn failed to start").
      return {
        title: item.title?.trim() || "Error",
        detail: item.failure.message,
        status: "failed",
        data: item,
      };
    case "compaction": {
      const { beforeTokenCount: before, afterTokenCount: after } = item;
      return {
        title: itemSummary(item),
        // "140k → 1.2k tokens", where the provider counted both.
        ...(before !== undefined && after !== undefined
          ? { detail: `${formatTokens(before)} → ${formatTokens(after)} tokens` }
          : {}),
        status,
        data: item,
      };
    }
    default:
      return { title: itemSummary(item), status, data: item };
  }
}

function itemActivityKind(
  item: OrchestrationV2TurnItem,
  projection: OrchestrationV2ThreadProjection,
): string | null {
  if (item.type === "user_message" || item.type === "assistant_message") return null;
  if (item.type === "checkpoint" || item.type === "proposed_plan") return null;
  // The agent's own step list, as the plan progress reads it (the work log skips it).
  if (item.type === "todo_list") return "turn.plan.updated";
  if (item.type === "reasoning") {
    return item.status === "running" ? "task.progress" : "task.completed";
  }
  if (item.type === "approval_request" || item.type === "user_input_request") {
    const request = projection.runtimeRequests.find((candidate) => candidate.id === item.requestId);
    const pending = request?.status === "pending";
    return item.type === "approval_request"
      ? pending
        ? "approval.requested"
        : "approval.resolved"
      : pending
        ? "user-input.requested"
        : "user-input.resolved";
  }
  return item.status === "running" || item.status === "waiting" ? "tool.updated" : "tool.completed";
}

/** The notices the MC writes the agent itself: a restart, and what is new on a pull request. */
const TOLD: ReadonlySet<string> = new Set(["system", "pull_request"]);

/** The MC's own notice with the prompt the agent received, which its row opens into. */
function withPrompt(item: OrchestrationV2TurnItem, projection: OrchestrationV2ThreadProjection) {
  if (item.type !== "notification" || !TOLD.has(item.source.kind)) return item;
  const { kind } = item.source;
  const sent = projection.messages.find(
    (message) => message.runId === item.runId && message.notification?.source.kind === kind,
  );
  return sent?.text ? { ...item, prompt: printable(sent.text) } : item;
}

/** An item's place in the timeline; a fork shows its source's items too, which count their own. */
const placeOf = (item: OrchestrationV2TurnItem) => `${item.runId}:${item.ordinal}`;

function presentActivity(
  projected: OrchestrationV2ThreadProjection["visibleTurnItems"][number],
  projection: OrchestrationV2ThreadProjection,
  messageAt: ReadonlyMap<string, string> = new Map(),
): OrchestrationThreadActivity | null {
  // A request's answers go back to the MC as they are, so what draws them cleans them.
  const item =
    projected.item.type === "approval_request" || projected.item.type === "user_input_request"
      ? projected.item
      : printableEntity(projected.item);
  const kind = itemActivityKind(item, projection);
  if (kind === null) return null;
  const createdAt =
    nullableIso(item.startedAt) ?? nullableIso(item.completedAt) ?? iso(item.updatedAt);
  const aboveMessageId = item.type === "handoff" ? messageAt.get(placeOf(item)) : undefined;
  return {
    id: item.id as unknown as OrchestrationThreadActivity["id"],
    tone:
      (item.type === "error" && !item.retry) ||
      (item.type === "system_notice" && item.level === "error")
        ? "error"
        : item.type === "approval_request" || item.type === "user_input_request"
          ? "approval"
          : item.type === "reasoning"
            ? "info"
            : "tool",
    kind: kind as OrchestrationThreadActivity["kind"],
    summary: itemSummary(item) as OrchestrationThreadActivity["summary"],
    // The call's own fields, made safe to draw, which a settled group's summary reads.
    payload: {
      ...itemPayload(item, projection),
      turnItem: aboveMessageId
        ? { ...item, aboveMessageId }
        : item.type === "compaction" && idleCompactionOf(item.runId, projection)
          ? { ...item, ofIdleThread: true }
          : withPrompt(item, projection),
    },
    turnId: item.runId as unknown as OrchestrationThreadActivity["turnId"],
    sequence: projected.position,
    createdAt,
  };
}

/** Why the MC compacted the idle thread in run `runId`; undefined for any other run. */
function idleCompactionOf(
  runId: string | null | undefined,
  { runs, messages }: OrchestrationV2ThreadProjection,
): OrchestrationV2IdleCompaction | undefined {
  const messageId = runs.find((run) => run.id === runId)?.userMessageId;
  return messageId && messages.find((message) => message.id === messageId)?.idleCompaction;
}

/** What the adapter adds to the legacy thread shape for the terminal's timeline. */
export interface TuiThreadExtras {
  /** When the work the latest run belongs to began: a wake or the agent's own message goes on with it. */
  readonly workingSince?: string | null;
  /** The provider's own goal for the thread (`/goal`), as its provider thread keeps it. */
  readonly goal?: {
    readonly objective: string;
    readonly status:
      | "active"
      | "paused"
      | "blocked"
      | "usage_limited"
      | "budget_limited"
      | "complete";
    /** Claude: how often its Stop hook checked the goal. */
    readonly checks?: number;
  };
  /** Work the provider still runs after the turn settled (monitors, background commands). */
  readonly pendingBackgroundTasks?: ReadonlyArray<TuiBackgroundTask>;
  /**
   * The MC holds the queue (a Stop, an MC restart, a usage limit) and something waits in
   * it, provider wakes included: it starts again on `queue.resume` or the user's next message.
   */
  readonly queueHeld?: true;
  /**
   * The user's Stop of a run that has not ended yet (upstream #27252 `presentRunStop`): the
   * thread says "Stopping" until it does. `unresponsive` once the MC gave up waiting for the
   * agent (15 s), when Force stop (`run.force-stop` of `runId`) is offered.
   */
  readonly runStop?: TuiRunStop;
  /** The MC compacts the idle thread, for a message that waits or before its cache expires. */
  readonly idleCompacting?: OrchestrationV2IdleCompaction;
  /** Subagents the running turn waits for, having done nothing since it started them. */
  readonly awaitedSubagents?: number;
  /** Why a starting session has not started work yet. */
  readonly startingAs?: StartingState;
  /** What the running turn is at while the agent has shown nothing of it; absent once it has. */
  readonly opening?: TurnOpening;
  /** The latest run failed on a usage limit. */
  readonly usageLimited?: boolean;
  /**
   * The stopped run a Resume continues: the latest run was stopped, none is active and no
   * request waits for an answer (`message.dispatch` with `manualContinuationOfRunId`).
   */
  readonly resumableRunId?: string;
  /** The MC kept the folder as it was before the thread's first turn, so a rewind can go there. */
  readonly rewindsToStart?: boolean;
  /** The provider instance that had taken that run's request; absent while none had. */
  readonly resumableTakenBy?: string;
  /** The latest refused host a sandbox notice still offers to allow (`^X w`). */
  readonly allowableHost?: { readonly itemId: string; readonly host: string };
  /** The provider instance the latest run went to; absent before the first one. */
  readonly ranOnInstance?: string;
  /** The thread's workers (delegated tasks and provider subagents), for the agents panel. */
  readonly subagents?: ReadonlyArray<TuiSubagent>;
  /** Its worktree is still being made, or was never made: only since the last run that started. */
  readonly awaitsWorktree?: true;
  /** A side chat: the runs that are its own, not the ones it was forked with. */
  readonly ownRuns?: number;
  /** What the agent's extensions say of themselves now (Pi's `setStatus`), a line each. */
  readonly extensionStatuses?: ReadonlyArray<string>;
}

/** The status texts of the thread's live sessions, in the order their keys first came. */
const extensionStatusesOf = ({
  providerSessions,
}: Pick<OrchestrationV2ThreadProjection, "providerSessions">): string[] =>
  providerSessions
    .flatMap((session) => session.extensionStatuses ?? [])
    .map(({ text }) => oneLine(printable(text)).trim())
    .filter((text) => text !== "");

const NO_WORKTREE_YET = new Set(["preparing", "failed", "cancelled", "interrupted"]);

/** The MC's rule for a worktree a thread waits for (HalC2.Orchestration.AwaitedWorktree). */
function awaitsWorktree({ thread, runs }: OrchestrationV2ThreadProjection): boolean {
  if (thread.worktreePath !== null) return false;
  const waits = (run: OrchestrationV2Run) =>
    run.workspacePreparation?.type === "worktree" && NO_WORKTREE_YET.has(run.status);
  const started = Math.max(
    0,
    ...runs.filter((run) => !waits(run) && run.startedAt !== null).map(({ ordinal }) => ordinal),
  );
  return runs.some((run) => waits(run) && run.ordinal > started);
}

/** The runs a side chat started itself; undefined for any other thread. */
function ownRunsOf({ thread, runs }: OrchestrationV2ThreadProjection): number | undefined {
  if (!isSideChat(thread)) return undefined;
  const from = thread.forkedFrom?.type === "run" ? thread.forkedFrom.runId : null;
  const forked = runs.find(({ id }) => id === from)?.ordinal ?? 0;
  return runs.filter(({ ordinal }) => ordinal > forked).length;
}

/**
 * A turn before its first output: its provider is still starting (`startingProvider` when
 * the MC knows its session, so it can be named), or has opened the turn and thinks.
 */
export type TurnOpening = "starting" | "startingProvider" | "thinking";

/** How far the active run is before the agent's first item; null once there is one, or no run. */
export function turnOpeningOf(
  projection: Pick<
    OrchestrationV2ThreadProjection,
    "thread" | "runs" | "attempts" | "providerTurns" | "providerSessions" | "turnItems"
  >,
): TurnOpening | null {
  const run = projection.runs.findLast(
    ({ status }) => status === "starting" || status === "running",
  );
  const attempt = projection.attempts.findLast(({ id }) => id === run?.activeAttemptId);
  if (!run || !attempt) return null;
  const opened =
    attempt.providerTurnId !== null ||
    projection.providerTurns.some((turn) => turn.runAttemptId === attempt.id);
  if (opened)
    return projection.turnItems.findLast(
      // The MC marks a handoff before the agent has the turn.
      (item) => item.runId === run.id && item.type !== "user_message" && item.type !== "handoff",
    )
      ? null
      : "thinking";
  // The thread names its own provider, which a pick made since the run began may have changed.
  const own = run.providerInstanceId === projection.thread.providerInstanceId;
  return own &&
    projection.providerSessions.some(
      (session) => session.providerInstanceId === run.providerInstanceId,
    )
    ? "startingProvider"
    : "starting";
}

export interface TuiRunStop {
  readonly runId: string;
  readonly unresponsive: boolean;
}

/** Who stopped the latest turn (`latestTurn`), when the user did not: another agent, or its provider. */
export interface OtherStop {
  readonly stoppedBy: "agent" | "provider";
  readonly stopReason?: string;
}

/** The stop asked of a run that still works (its `run_interrupt_request`), if there is one. */
export function runStopOf(
  projection: Pick<OrchestrationV2ThreadProjection, "runs" | "turnItems">,
): TuiRunStop | null {
  const request = projection.turnItems.findLast(
    (item): item is Extract<OrchestrationV2TurnItem, { type: "run_interrupt_request" }> =>
      item.type === "run_interrupt_request" &&
      item.runId !== null &&
      projection.runs.some((run) => run.id === item.runId && NOTICE_RUN_WORKING.has(run.status)),
  );
  return request === undefined
    ? null
    : {
        runId: request.runId!,
        unresponsive: request.unresponsiveAt !== undefined,
      };
}

/** What the result of a stop says when the user, or an agent, asked for it. */
const ASKED_STOP = /\bby (the )?user\b|^Stopped by an agent\b|^Run interrupted before\b/;

/**
 * Who stopped the run and why, when the user did not: an agent, unless the user had to force
 * the stop it asked for, or the provider when nobody asked.
 */
function otherStop(
  { turnItems }: Pick<OrchestrationV2ThreadProjection, "turnItems">,
  runId: string,
): OtherStop | null {
  const asked = turnItems.findLast(
    (item) => item.type === "run_interrupt_request" && item.runId === runId,
  );
  const result = turnItems.findLast(
    (item) => item.type === "run_interrupt_result" && item.runId === runId,
  );
  const said = result?.type === "run_interrupt_result" ? result.message : null;
  if (asked === undefined) {
    // The request may be on a page that is not loaded: the result then says who asked.
    if (said === null || ASKED_STOP.test(said)) return null;
    const why = said === "Stopped by the provider" ? "" : oneLine(plainLines(said)).trim();
    return { stoppedBy: "provider", ...(why === "" ? {} : { stopReason: why }) };
  }
  if (asked.type !== "run_interrupt_request" || asked.stoppedBy !== "agent") return null;
  // The request keeps who asked first; only the result says that the user forced it.
  if (said?.startsWith("Force stopped by user")) return null;
  // What the MC writes where the agent gave no reason.
  const reason =
    asked.message === "Interrupt requested" ? "" : oneLine(plainLines(asked.message)).trim();
  return { stoppedBy: "agent", ...(reason === "" ? {} : { stopReason: reason }) };
}

/**
 * How many subagents the active run waits for: the ones still working at its very end
 * (upstream #36334). Anything the run did after them says it works on beside them, and one
 * delegated to report back later (`completionWake` "always") is not waited for at all.
 */
export function awaitedSubagentsOf(
  projection: Pick<OrchestrationV2ThreadProjection, "runs" | "turnItems" | "subagents">,
): number {
  const run = projection.runs.findLast((candidate) => NOTICE_RUN_WORKING.has(candidate.status));
  if (!run) return 0;
  const ofRun = projection.turnItems.filter((item) => item.runId === run.id);
  const tail = ofRun.slice(ofRun.findLastIndex((item) => item.type !== "subagent") + 1);
  return tail.filter(
    (item) =>
      isOrchestrationV2WorkActive(item.status) &&
      !projection.subagents.some(
        (agent) =>
          item.type === "subagent" &&
          agent.id === item.subagentId &&
          agent.completionWake === "always",
      ),
  ).length;
}

function allowableHostExtras(projection: Pick<OrchestrationV2ThreadProjection, "turnItems">) {
  const latest = projection.turnItems.findLast(
    (item): item is SystemNotice => item.type === "system_notice" && allowableHostOf(item) !== null,
  );
  const allowable = latest ? allowableHostOf(latest) : null;
  return allowable ? { allowableHost: allowable } : {};
}

/** One of a thread's workers, as the agents panel reads it. */
export interface TuiSubagent {
  readonly id: string;
  /** The worker's own thread (delegated tasks); null for a provider's in-process subagent. */
  readonly childThreadId: string | null;
  /** The other tasks it was given in that thread, which news can still be of; absent for none. */
  readonly otherTaskIds?: ReadonlyArray<string>;
  readonly title: string | null;
  readonly prompt: string;
  readonly driver: string;
  /** The provider instance it runs on, the user's account. */
  readonly instanceId?: string;
  readonly model: string | null;
  /** Where it works; absent while that is not known. A null path is the project's own folder. */
  readonly checkout?: OrchestrationV2Subagent["checkout"];
  readonly status: OrchestrationV2ThreadProjection["subagents"][number]["status"];
  readonly progress: string | null;
  readonly result: string | null;
  readonly startedAt: string | null;
  /** When it started working again, and the spans it worked before then (`workedMs`). */
  readonly resumedAt?: string | null;
  readonly workedSpans?: ReadonlyArray<{ readonly from: string | null; readonly to: string }>;
  readonly completedAt: string | null;
  readonly updatedAt: string;
  /** How the user stops it alone; null when only its turn's stop ends it. */
  readonly stop: SubagentStop | null;
  /** The workflow it runs, whose members are listed under it (`workflowMembers`). */
  readonly workflow?: OrchestrationV2SubagentWorkflow;
  /** On a row for a workflow's member. */
  readonly member?: WorkflowMember;
}

/** A queued run's place in line, on its user message. */
export interface TuiQueuedMessage {
  readonly runId: string;
  readonly position: number | null;
  /** The queue waits for the user (after a restart, or a usage limit). */
  readonly held: boolean;
  /**
   * The running turn is a bare `/compact`, which the MC cannot steer: Send now stops it and
   * runs this message next (the MC's `Compact.bare/1`; upstream #25837).
   */
  readonly compacting?: boolean;
  /** The provider can neither take it into the running turn nor be stopped for it. */
  readonly mustWait?: boolean;
  /** The mode it was sent in and runs in, when the thread is in another. */
  readonly mode?: ProviderInteractionMode;
}

/** The mode a queued run names, when its thread is in another. */
const otherMode = (
  run: Pick<OrchestrationV2ThreadProjection["runs"][number], "interactionMode">,
  thread: Pick<OrchestrationV2ThreadProjection["thread"], "interactionMode">,
): Pick<TuiQueuedMessage, "mode"> =>
  run.interactionMode === undefined || run.interactionMode === thread.interactionMode
    ? {}
    : { mode: run.interactionMode };

/** How a user's message reached the agent: queued, steered, or queued then promoted. */
export type TuiMessageIntent = "queued_turn" | "steer" | "promoted_queued_to_steer";

/** What the adapter adds to a user's message that is not drawn as it was sent. */
interface DrawnMessage {
  /** Without control characters, and empty for only images; `text` stays as the user sent it. */
  readonly drawnText?: string;
}

/** A message as it is drawn and copied: without control characters. */
export const drawnMessageText = (message: OrchestrationThread["messages"][number]): string =>
  (message as DrawnMessage).drawnText ?? message.text;

type ProjectedMessage = OrchestrationV2ThreadProjection["messages"][number];

// What an agent is given for attachments sent without words. The MC keeps it from the thread, but
// a thread imported from T3 Code has it as the message's text.
const ATTACHMENTS_ONLY_PROMPT =
  "[User attached one or more files without additional text. Respond using the conversation context and the attached files.]";

/** A message with who else sent it, less what an older MC wrote before an automation's prompt. */
function withoutLegacyPrefix(message: ProjectedMessage) {
  const sender = otherSenderOf(message);
  return sender?.kind === "automation" && sender.prefix !== ""
    ? { message: { ...message, text: message.text.slice(sender.prefix.length) }, sender }
    : { message, sender };
}

/** A user's message as they sent it, and as it is drawn when that differs. */
function sentText(message: ProjectedMessage): { readonly text: string } & DrawnMessage {
  const attached = message.attachments.length > 0;
  const wordsOf = (text: string) => withoutUltrathinkPrefix(text).trim();
  const text =
    attached && wordsOf(message.text) === ATTACHMENTS_ONLY_PROMPT
      ? message.text.slice(0, message.text.indexOf(ATTACHMENTS_ONLY_PROMPT))
      : message.text;
  const onlyImages =
    attached &&
    collectComposerContextReferences(text).every(({ kind }) => kind === "image") &&
    wordsOf(replaceComposerContextReferences(text, () => "")) === "";
  const drawnText = onlyImages ? "" : printableEntity(message).text;
  return drawnText === text ? { text } : { text, drawnText };
}

// <delegated_task_result taskId="…" title="…" status="…" childThreadId="…">
const DELEGATED_RESULT =
  /^<delegated_task_result taskId="[^"]*" title="([^\n]*)" status="(\w+)" childThreadId="[^"\n]*">/;

/**
 * The notification a thread stored as a plain user message, with none of the
 * marks below: a delegated task's result the MC sent, or the provider waking
 * its own agent (as the desktop's TimelineSummary noticeOf reads them).
 */
function storedNotice(
  message: ProjectedMessage,
): Pick<OrchestrationV2Notification, "source" | "outcome" | "summary"> | null {
  if (message.role !== "user") return null;
  if (message.createdBy === "agent") {
    // Another agent's message names its thread, or came in over MCP.
    if (message.creationSource !== "provider" || message.senderThreadId) return null;
    return {
      source: { kind: "background_task" },
      outcome: "updated",
      summary: "Background activity updated" as OrchestrationV2Notification["summary"],
    };
  }
  if (message.createdBy !== "system") return null;
  const match = DELEGATED_RESULT.exec(message.text);
  if (!match) return null;
  const title = match[1]!.trim() || "Delegated task";
  const status = match[2]!;
  const outcome = status === "completed" || status === "failed" ? status : "cancelled";
  const ended = outcome === "completed" ? "finished" : outcome === "failed" ? "failed" : "stopped";
  return {
    source: { kind: "delegated_task", taskIds: [] },
    outcome,
    summary: `${title} ${ended}` as OrchestrationV2Notification["summary"],
  };
}

// A thread stored before the MC put the notification on them has only the older marks:
// the delegated task a result delivers, and `providerWake` on the provider's own wake-up.
const isConversation = (message: ProjectedMessage) =>
  message.notification == null &&
  message.delegatedCompletion == null &&
  message.providerWake !== true &&
  storedNotice(message) === null;

/** The notification rows of messages a thread stored as the user's (see storedNotice). */
function storedNoticeActivities(
  projection: OrchestrationV2ThreadProjection,
): OrchestrationThreadActivity[] {
  return projection.messages.flatMap((message, index) => {
    if (message.notification != null) return [];
    const notice = storedNotice(message);
    if (notice === null) return [];
    const item = {
      id: `turn-item:stored-notice:${message.id}`,
      threadId: message.threadId,
      runId: message.runId,
      nodeId: message.nodeId,
      providerThreadId: null,
      providerTurnId: null,
      nativeItemRef: null,
      parentItemId: null,
      ordinal: 0,
      status: "completed",
      title: null,
      startedAt: message.createdAt,
      completedAt: message.createdAt,
      updatedAt: message.updatedAt,
      type: "notification",
      ...notice,
    } as unknown as OrchestrationV2TurnItem;
    const activity = presentActivity(
      {
        position: projection.visibleTurnItems.length + index,
        visibility: "local",
        sourceThreadId: message.threadId,
        sourceItemId: item.id,
        item,
      },
      projection,
    );
    return activity === null ? [] : [activity];
  });
}

/**
 * The notification rows of results still waiting to wake the agent: the MC has queued the
 * run that delivers them but no turn item exists yet. The row names the worker and, as the
 * notification row does once the run starts, opens the worker's thread.
 */
function waitingNoticeActivities(
  projection: OrchestrationV2ThreadProjection,
): OrchestrationThreadActivity[] {
  const queued = new Set(
    projection.runs.filter((run) => run.status === "queued").map((run) => run.id as string),
  );
  return projection.messages.flatMap((message, index) => {
    const notification = message.notification;
    if (notification == null || message.runId === null || !queued.has(message.runId)) return [];
    const item = {
      id: `turn-item:waiting-notice:${message.id}`,
      threadId: message.threadId,
      runId: message.runId,
      nodeId: message.nodeId,
      providerThreadId: null,
      providerTurnId: null,
      nativeItemRef: null,
      parentItemId: null,
      ordinal: 0,
      status: "completed",
      title: null,
      startedAt: message.createdAt,
      completedAt: message.createdAt,
      updatedAt: message.updatedAt,
      type: "notification",
      ...notification,
      summary: `${notification.summary} · waiting to wake the agent`,
    } as unknown as OrchestrationV2TurnItem;
    const activity = presentActivity(
      {
        position: projection.visibleTurnItems.length + index,
        visibility: "local",
        sourceThreadId: message.threadId,
        sourceItemId: item.id,
        item,
      },
      projection,
    );
    return activity === null ? [] : [activity];
  });
}

const isActiveRun = (run: OrchestrationV2ThreadProjection["runs"][number]) =>
  run.status === "preparing" ||
  run.status === "starting" ||
  run.status === "running" ||
  run.status === "waiting";

/**
 * Whether `run` compacts the context as a turn of its own: its message is a bare `/compact`,
 * however spaced or cased, with nothing attached. A compaction the provider starts inside a
 * turn is not one: a message sent now steers that turn.
 */
export function compactsRun(
  run: { readonly userMessageId: string } | undefined,
  messages: ReadonlyArray<{
    readonly id: string;
    readonly text: string;
    readonly attachments?: ReadonlyArray<unknown>;
  }>,
): boolean {
  const message = run && messages.find((candidate) => candidate.id === run.userMessageId);
  return (
    message !== undefined &&
    (message.attachments?.length ?? 0) === 0 &&
    message.text.trim().toLowerCase() === "/compact"
  );
}

const isInterruptRow = (item: OrchestrationV2TurnItem): boolean =>
  item.type === "run_interrupt_request" || item.type === "run_interrupt_result";

/**
 * Whether a message can only wait for `run` to end: its provider's session says it takes no
 * steer and cannot be stopped. A session not known yet reads as able, as on the desktop.
 */
function mustWaitFor(projection: OrchestrationV2ThreadProjection, runId: string | null): boolean {
  const run = projection.runs.find((candidate) => candidate.id === runId);
  const thread = projection.providerThreads.find((entry) => entry.id === run?.providerThreadId);
  const turns = projection.providerSessions.find((entry) => entry.id === thread?.providerSessionId)
    ?.capabilities.turns;
  return (
    turns?.supportsActiveSteering === false &&
    !turns.supportsSteeringByInterruptRestart &&
    !turns.supportsInterrupt
  );
}

/**
 * When the work the latest run belongs to began. A run that goes on with what came before it
 * keeps the earlier start: one the MC resumed after a restart, one background work or a
 * delegated result woke, and one the agent queued behind a run still going. A run the user
 * asked for, and news that woke a thread at rest (a pull request), start afresh.
 */
function workingSince(projection: OrchestrationV2ThreadProjection): string | null {
  const runs = projection.runs
    .filter((run) => run.status !== "queued")
    .toSorted((left, right) => left.ordinal - right.ordinal);
  const messages = new Map(projection.messages.map((message) => [message.id, message]));
  let index = runs.length - 1;
  while (index > 0) {
    const run = runs[index]!;
    const ended = runs[index - 1]!.completedAt;
    const message = messages.get(run.userMessageId);
    const reports =
      message?.notification !== undefined && message.notification.source.kind !== "pull_request";
    const goesOn =
      run.restartContinuationOfRunId != null ||
      message?.providerWake === true ||
      message?.delegatedCompletion !== undefined ||
      reports ||
      (message?.createdBy === "agent" &&
        ended !== null &&
        DateTime.toEpochMillis(run.requestedAt) <= DateTime.toEpochMillis(ended));
    if (!goesOn) break;
    index -= 1;
  }
  const first = runs[index];
  return first === undefined ? null : iso(first.startedAt ?? first.requestedAt);
}

/** The provider instance that took a run's request, once it had started on it. */
function takenBy(
  projection: OrchestrationV2ThreadProjection,
  runId: string,
): Pick<TuiThreadExtras, "resumableTakenBy"> {
  const run = projection.runs.find((candidate) => candidate.id === runId);
  return run === undefined || run.startedAt === null
    ? {}
    : { resumableTakenBy: run.providerInstanceId };
}

export function presentTuiThread(sent: OrchestrationV2ThreadProjection): OrchestrationThread {
  const projection = withSubagentsOfRows(sent);
  const thread = projection.thread;
  const queuedRuns = new Map(
    projection.runs
      .filter((run) => run.status === "queued")
      .map((run) => [run.id as string, run] as const),
  );
  // Messages that began a fresh session: the run says so, and a queued one's message does.
  const freshFrom = new Set(
    projection.runs.flatMap((run) => (run.freshSession ? [run.userMessageId as string] : [])),
  );
  const changes = selectionChanges(projection.turnItems);
  const ranOn = ranOnInstance(projection.runs);
  const intents = new Map<string, TuiMessageIntent>();
  // The message at each place: a handoff the MC gave the same one goes above it.
  const messageAt = new Map(
    projection.visibleTurnItems.flatMap(({ item }) =>
      item.type === "user_message" ? [[placeOf(item), item.messageId as string] as const] : [],
    ),
  );
  // When a message that did not start its turn at once reached the agent: one that waited in
  // the queue keeps the time it was queued as its own.
  const wentOut = new Map<string, string>();
  for (const turnItem of projection.turnItems) {
    if (turnItem.type !== "user_message") continue;
    const intent = turnItem.inputIntent;
    if (intent === "turn_start") continue;
    intents.set(turnItem.messageId as string, intent);
    const at = nullableIso(turnItem.startedAt);
    if (at !== null) wentOut.set(turnItem.messageId as string, at);
  }
  // A reply a steer interrupted mid-way: the MC names the steer on the run it cut off
  // (a stop, a crash or a restart of the MC leaves no such mark).
  const steered = new Set(
    projection.runs.flatMap((run) => (run.steeredByRunId ? [run.id as string] : [])),
  );
  const cutOff = new Set(
    projection.turnItems.flatMap((item) =>
      item.type === "assistant_message" &&
      item.status === "interrupted" &&
      steered.has(item.runId as string)
        ? [item.messageId as string]
        : [],
    ),
  );
  // The model each run's provider answered on, where it says more than the pick.
  const served = new Map(
    projection.runs.flatMap((run) => {
      if (run.appliedModel === undefined) return [];
      const name = servedModelName(run.modelSelection.model, run.appliedModel);
      return name === null ? [] : [[run.id as string, name] as const];
    }),
  );
  // The provider thread carries the context it has used; a model change keeps the thread.
  const providerThread =
    projection.providerThreads.find((entry) => entry.id === thread.activeProviderThreadId) ??
    projection.providerThreads.at(-1);
  // The latest run's token totals ride beside the fill: a run's total is not how full the
  // context is, so they stay separate numbers (Cursor reports both).
  const runTotals = providerThread
    ? projection.providerTurns
        .filter((turn) => turn.providerThreadId === providerThread.id && turn.tokenUsage)
        .toSorted((a, b) => a.ordinal - b.ordinal)
        .at(-1)?.tokenUsage
    : undefined;
  const contextUsage = providerThread?.contextUsage
    ? {
        ...providerThread.contextUsage,
        ...(runTotals?.inputTokens !== undefined ? { inputTokens: runTotals.inputTokens } : {}),
        ...(runTotals?.cachedInputTokens !== undefined
          ? { cachedInputTokens: runTotals.cachedInputTokens }
          : {}),
        ...(runTotals?.outputTokens !== undefined ? { outputTokens: runTotals.outputTokens } : {}),
      }
    : null;
  // A queued message is not a turn yet: the latest turn is the newest run that began.
  const begun = projection.runs.filter((run) => run.status !== "queued");
  const settled =
    begun.length > 0 && begun.length < projection.runs.length
      ? { ...projection, runs: begun }
      : projection;
  const workingFrom = workingSince(projection);
  const backgroundTasks = derivePendingBackgroundWork({
    latestRun: latestUnheldRun(projection),
    providerThreads: projection.providerThreads,
    turnItems: projection.turnItems,
    activeProviderThreadId: thread.activeProviderThreadId,
    runs: projection.runs,
    // The timeline lists work that is still running, so a monitor from a
    // settled turn stays listed while the next turn runs.
    listDuringActiveRun: true,
  });
  const pendingBackgroundTasks = namedBackgroundTasks(backgroundTasks, projection);
  const latestRun = deriveLatestThreadRun(settled);
  const runStop = runStopOf(projection);
  const awaitedSubagents = awaitedSubagentsOf(projection);
  const ownRuns = ownRunsOf(projection);
  const extensionStatuses = extensionStatusesOf(projection);
  const runtime = deriveThreadRuntime(settled);
  // The compaction's own row says it was stopped; the stop's rows would only repeat it.
  const stoppedCompactions = new Set<string>(
    projection.visibleTurnItems.flatMap(({ item }) =>
      item.type === "compaction" &&
      item.runId !== null &&
      (item.status === "cancelled" || item.status === "interrupted") &&
      compactsRun(
        projection.runs.find((run) => run.id === item.runId),
        projection.messages,
      )
        ? [item.runId]
        : [],
    ),
  );
  // The run Send now names (the session's active turn), so the label and the skip agree.
  const compacting = compactsRun(
    projection.runs.find((run) => run.id === runtime?.activeRunId),
    projection.messages,
  );
  const activeRunId = runtime?.activeRunId ?? null;
  const idleCompacting = idleCompactionOf(activeRunId, projection);
  const mustWait = mustWaitFor(projection, activeRunId);
  // A rewind marks its runs and leaves what they said in the projection; none of it is on the
  // thread any more.
  const rewound = new Set(
    projection.runs.flatMap((run) => (run.status === "rolled_back" ? [run.id as string] : [])),
  );
  const isRewound = (runId: string | null) => runId !== null && rewound.has(runId);
  // What the MC sent the agent for itself (a delegated task's result, the provider's own
  // wake-up) is its notification row, not a message of the user's.
  const conversation = projection.messages.filter(
    // Nor is the "/compact" it sent to an idle thread: the divider says it (upstream #24334).
    (message) =>
      isConversation(message) && !isRewound(message.runId) && message.idleCompaction === undefined,
  );
  const proposedPlans = projection.plans.flatMap((plan) => {
    if (plan.kind !== "proposed_plan" || isRewound(plan.runId)) return [];
    const item = projection.turnItems.findLast(
      (candidate) => candidate.type === "proposed_plan" && candidate.planId === plan.id,
    );
    const updatedAt = item ? iso(item.updatedAt) : iso(projection.updatedAt);
    return [
      {
        id: plan.id as unknown as OrchestrationThread["proposedPlans"][number]["id"],
        turnId: plan.runId as unknown as OrchestrationThread["proposedPlans"][number]["turnId"],
        planMarkdown: plan.markdown as OrchestrationThread["proposedPlans"][number]["planMarkdown"],
        // The plan as written is what gets implemented and saved.
        ...(printableEntity(plan) === plan
          ? {}
          : { drawnMarkdown: printableEntity(plan).markdown }),
        implementedAt:
          plan.status === "completed" || plan.status === "superseded" ? updatedAt : null,
        implementationThreadId: null,
        createdAt: item ? (nullableIso(item.startedAt) ?? updatedAt) : updatedAt,
        updatedAt,
      },
    ];
  });
  const startingAs = startingState(runtime?.status);
  const opening = turnOpeningOf(projection);
  const session: OrchestrationThread["session"] =
    runtime === null
      ? null
      : {
          threadId: thread.id,
          status: legacySessionStatus(runtime.status),
          providerName: runtime.providerName as NonNullable<
            OrchestrationThread["session"]
          >["providerName"],
          providerInstanceId: runtime.providerInstanceId,
          runtimeMode: thread.runtimeMode,
          activeTurnId: runtime.activeRunId as unknown as NonNullable<
            OrchestrationThread["session"]
          >["activeTurnId"],
          lastError: (runtime.lastError ? printable(runtime.lastError) : null) as NonNullable<
            OrchestrationThread["session"]
          >["lastError"],
          updatedAt: runtime.updatedAt,
        };
  return {
    id: thread.id,
    projectId: thread.projectId,
    title: thread.title,
    modelSelection: thread.modelSelection,
    runtimeMode: thread.runtimeMode,
    interactionMode: thread.interactionMode,
    ...(thread.selectionRevision === undefined
      ? {}
      : { selectionRevision: thread.selectionRevision }),
    branch: thread.branch,
    worktreePath: thread.worktreePath,
    pullRequests: thread.pullRequests ?? [],
    latestTurn:
      latestRun === null
        ? null
        : {
            turnId: latestRun.runId as unknown as NonNullable<
              OrchestrationThread["latestTurn"]
            >["turnId"],
            state: legacyRunState(latestRun.status),
            requestedAt: latestRun.requestedAt ?? iso(thread.createdAt),
            startedAt: latestRun.startedAt,
            completedAt: latestRun.completedAt,
            assistantMessageId: latestRun.assistantMessageId,
            // A run the MC cut off says which (the timeline names it, not the user).
            ...(latestRun.cutOffBy === undefined ? {} : { cutOffBy: latestRun.cutOffBy }),
            ...(latestRun.status === "interrupted" ? otherStop(projection, latestRun.runId) : {}),
            ...(latestRun.sourcePlanRef === undefined
              ? {}
              : {
                  sourceProposedPlan: {
                    threadId: latestRun.sourcePlanRef.threadId,
                    planId: latestRun.sourcePlanRef.planId as unknown as NonNullable<
                      NonNullable<OrchestrationThread["latestTurn"]>["sourceProposedPlan"]
                    >["planId"],
                  },
                }),
          },
    createdAt: iso(thread.createdAt),
    updatedAt: iso(thread.updatedAt),
    archivedAt: nullableIso(thread.archivedAt),
    settledOverride: thread.settledOverride,
    settledAt: nullableIso(thread.settledAt),
    snoozedUntil: nullableIso(thread.snoozedUntil ?? null),
    snoozedAt: nullableIso(thread.snoozedAt ?? null),
    pinnedAt: nullableIso(thread.pinnedAt ?? null),
    pinOrderKey: thread.pinOrderKey ?? null,
    activeOrderKey: thread.activeOrderKey ?? null,
    titleRegeneration:
      thread.titleRegeneration == null
        ? null
        : {
            requestId: thread.titleRegeneration.requestId,
            startedAt: iso(thread.titleRegeneration.startedAt),
          },
    deletedAt: nullableIso(thread.deletedAt),
    messages: conversation.map(withoutLegacyPrefix).map(({ message, sender }) => ({
      id: message.id,
      role: message.role,
      // An automation or another agent sent this, not the user.
      ...(sender ? { sentByOther: sender } : {}),
      // The user's own words go back to the prompt as they were (a rewind, a queued edit).
      ...(message.role === "user"
        ? sentText(message)
        : { text: withCodexFileCitations(printableEntity(message).text) }),
      attachments: message.attachments,
      // What the text's context links name, for an edit of a queued message to send again.
      ...(message.role === "user" && message.context ? { context: message.context } : {}),
      turnId: message.runId as unknown as OrchestrationThread["messages"][number]["turnId"],
      streaming: message.streaming,
      createdAt: iso(message.createdAt),
      updatedAt: iso(message.updatedAt),
      // Another agent's thread sent this message (a subagent reporting to its parent).
      ...(message.senderThreadId ? { senderThreadId: message.senderThreadId } : {}),
      // HAL-C2 sent this itself (the /compact of an idle Claude thread, going on once a usage
      // limit reset, which the MC writes as the user's, or an older MC's going on after a
      // restart, which it wrote as an agent's though no agent sent it).
      ...(message.role === "user" &&
      (message.createdBy === "system" ||
        message.usageLimitContinuationOfRunId !== undefined ||
        (message.createdBy === "agent" && sender === null))
        ? { sentByHalC2: true }
        : {}),
      ...(changes.has(message.id) ? { selectionChange: printable(changes.get(message.id)!) } : {}),
      ...(intents.has(message.id) ? { intent: intents.get(message.id)! } : {}),
      ...(wentOut.has(message.id) ? { wentOutAt: wentOut.get(message.id)! } : {}),
      ...(freshFrom.has(message.id) ||
      (message.freshSession && message.runId !== null && queuedRuns.has(message.runId))
        ? { startsSession: true }
        : {}),
      // The provider has not taken this steer yet.
      ...(message.steer === "pending" ? { steerPending: true } : {}),
      // It has, and the running turn has yet to read it.
      ...(message.steerWaiting === true || message.steer === "waiting"
        ? { steerWaiting: true }
        : {}),
      ...(cutOff.has(message.id) ? { cutOff: true } : {}),
      ...(message.role === "assistant" && message.runId !== null && served.has(message.runId)
        ? { servedModel: served.get(message.runId)! }
        : {}),
      // Still waiting for its turn.
      ...(message.runId !== null && queuedRuns.has(message.runId)
        ? {
            queued: {
              runId: message.runId,
              position: queuedRuns.get(message.runId)!.queuePosition ?? null,
              held: queuedRuns.get(message.runId)!.queueHeld === true,
              ...(compacting ? { compacting } : {}),
              ...(mustWait ? { mustWait } : {}),
              ...otherMode(queuedRuns.get(message.runId)!, thread),
            } satisfies TuiQueuedMessage,
          }
        : {}),
    })),
    proposedPlans,
    activities: [
      ...projection.visibleTurnItems.flatMap((item) => {
        if (stoppedCompactions.has(item.item.runId ?? "") && isInterruptRow(item.item)) return [];
        // The working row says it until it ends.
        if (
          idleCompacting &&
          item.item.type === "compaction" &&
          item.item.status === "running" &&
          item.item.runId === activeRunId
        )
          return [];
        const activity = presentActivity(item, projection, messageAt);
        return activity === null ? [] : [activity];
      }),
      ...storedNoticeActivities(projection),
      ...waitingNoticeActivities(projection),
      // The header's context meter reads the newest of these (src/contextWindow.ts).
      ...(contextUsage && providerThread
        ? [
            {
              id: `context-usage:${providerThread.id}`,
              tone: "info",
              kind: "context-window.updated",
              summary: "Context window updated",
              payload: contextUsage,
              turnId: null,
              sequence: projection.visibleTurnItems.length,
              createdAt: iso(providerThread.updatedAt),
            } as unknown as OrchestrationThreadActivity,
          ]
        : []),
    ],
    ...(workingFrom ? { workingSince: workingFrom } : {}),
    ...(idleCompacting ? { idleCompacting } : {}),
    ...(ranOn === null ? {} : { ranOnInstance: ranOn }),
    ...(pendingBackgroundTasks.length > 0 ? { pendingBackgroundTasks } : {}),
    ...(providerThread?.goal
      ? {
          goal: {
            objective: printable(providerThread.goal.objective),
            status: providerThread.goal.status,
            ...(providerThread.goal.checks === undefined
              ? {}
              : { checks: providerThread.goal.checks }),
          },
        }
      : {}),
    ...(projection.subagents.length > 0
      ? {
          subagents: onePerWorker(projection.subagents)
            .map(printableEntity)
            .map((entry): TuiSubagent => ({
              id: entry.id,
              childThreadId: entry.childThreadId,
              ...otherTasksOf(entry, projection.subagents),
              title: entry.title,
              prompt: entry.prompt,
              driver: entry.driver,
              instanceId: entry.providerInstanceId,
              model: entry.model,
              ...(entry.checkout ? { checkout: entry.checkout } : {}),
              status: entry.status,
              progress: entry.progress ?? null,
              result: entry.result,
              startedAt: nullableIso(entry.startedAt),
              ...(entry.resumedAt ? { resumedAt: iso(entry.resumedAt) } : {}),
              ...(entry.workedSpans
                ? {
                    workedSpans: entry.workedSpans.map((span) => ({
                      from: nullableIso(span.from),
                      to: iso(span.to),
                    })),
                  }
                : {}),
              completedAt: nullableIso(entry.completedAt),
              updatedAt: iso(entry.updatedAt),
              stop: subagentStop(entry),
              ...(entry.workflow ? { workflow: entry.workflow } : {}),
            })),
        }
      : {}),
    ...([...queuedRuns.values()].some((run) => run.queueHeld === true)
      ? { queueHeld: true as const }
      : {}),
    ...(runStop === null ? {} : { runStop }),
    ...(awaitedSubagents === 0 ? {} : { awaitedSubagents }),
    ...(awaitsWorktree(projection) ? { awaitsWorktree: true as const } : {}),
    ...(ownRuns === undefined ? {} : { ownRuns }),
    ...(extensionStatuses.length === 0 ? {} : { extensionStatuses }),
    ...(startingAs === null ? {} : { startingAs }),
    ...(opening === null ? {} : { opening }),
    ...(runtime?.lastErrorClass === "usage_limit" ? { usageLimited: true } : {}),
    // A request the ended run left open is answered first: a Resume would leave it behind.
    ...(latestRun?.status === "interrupted" &&
    !projection.runs.some(isActiveRun) &&
    !projection.runtimeRequests.some((request) => request.status === "pending")
      ? {
          resumableRunId: latestRun.runId as string,
          ...takenBy(projection, latestRun.runId),
        }
      : {}),
    ...allowableHostExtras(projection),
    // The one `revertThreadCheckpoint` takes for turn 0.
    ...(projection.checkpoints.some(
      (checkpoint) =>
        checkpoint.ordinalWithinScope === 0 &&
        checkpoint.appRunOrdinal === null &&
        checkpoint.status === "ready",
    )
      ? { rewindsToStart: true }
      : {}),
    checkpoints: deriveThreadCheckpointSummaries(projection).flatMap((checkpoint) =>
      checkpoint.status === "stale"
        ? []
        : [
            {
              turnId:
                checkpoint.runId as unknown as OrchestrationThread["checkpoints"][number]["turnId"],
              checkpointTurnCount: checkpoint.checkpointTurnCount,
              checkpointRef: checkpoint.checkpointRef,
              status: checkpoint.status,
              files: checkpoint.files,
              ...(checkpoint.filesTotal === undefined ? {} : { filesTotal: checkpoint.filesTotal }),
              assistantMessageId: checkpoint.assistantMessageId,
              completedAt: checkpoint.completedAt,
            },
          ],
    ),
    session,
  };
}
