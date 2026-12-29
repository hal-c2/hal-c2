import { remapComposerContextAttachments } from "@hal-c2/shared/composerContextReferences";
import {
  type ThreadLinkedPullRequest,
  CommandId,
  CheckpointId,
  CheckpointScopeId,
  ORCHESTRATION_V2_WS_METHODS,
  OrchestrationV2CheckpointUnavailableError,
  WS_METHODS,
  type ChatAttachment,
  type MessageId,
  type ModelSelection,
  type TurnItemId,
  type OrchestrationV2Command,
  type OrchestrationV2CreationSource,
  type OrchestrationV2ThreadProjection,
  type PlanId,
  type ProjectId,
  type ProjectIconOverride,
  type ProjectScript,
  type ProviderApprovalDecision,
  type ProviderInteractionMode,
  type ProviderUserInputAnswers,
  type NodeId,
  type RunId,
  type RuntimeMode,
  type RuntimeRequestId,
  type ThreadId,
  type ThreadEnvMode,
  type UploadChatAttachment,
} from "@hal-c2/contracts";
import { modelSelectionCommandType } from "@hal-c2/shared/model";
import { derivePendingBackgroundWork } from "@hal-c2/shared/orchestrationV2PendingBackgroundWork";
import * as Crypto from "effect/Crypto";
import * as Effect from "effect/Effect";
import * as Option from "effect/Option";

import { EnvironmentSupervisor } from "../connection/supervisor.ts";
import { getInitialServerConfig, request } from "../rpc/client.ts";
import { diffCheckpoints } from "../state/threadCheckpoints.ts";
import { latestUnheldRun } from "../state/threadExecution.ts";
import { ThreadHistoryController } from "../state/threadHistoryController.ts";

interface CommandMetadata {
  readonly commandId?: CommandId;
  readonly createdAt?: string;
  readonly creationSource?: OrchestrationV2CreationSource;
}

export interface CreateProjectInput extends CommandMetadata {
  readonly projectId: ProjectId;
  readonly title: string;
  readonly workspaceRoot: string;
  readonly createWorkspaceRootIfMissing?: boolean;
  readonly defaultModelSelection?: ModelSelection | null;
  readonly scripts?: ReadonlyArray<ProjectScript>;
}

export interface UpdateProjectInput extends CommandMetadata {
  readonly projectId: ProjectId;
  readonly title?: string;
  readonly workspaceRoot?: string;
  readonly defaultModelSelection?: ModelSelection | null;
  readonly autoPull?: boolean;
  readonly projectIcon?: ProjectIconOverride | null;
  readonly faviconPath?: string | null;
  readonly defaultThreadEnvMode?: ThreadEnvMode | null;
  readonly trusted?: boolean;
  readonly scripts?: ReadonlyArray<ProjectScript>;
  readonly pinned?: boolean;
  readonly archived?: boolean;
}

export interface DeleteProjectInput extends CommandMetadata {
  readonly projectId: ProjectId;
  readonly force?: boolean;
}

export interface CreateThreadInput extends CommandMetadata {
  readonly threadId: ThreadId;
  readonly projectId: ProjectId;
  readonly title: string;
  readonly modelSelection: ModelSelection;
  readonly runtimeMode: RuntimeMode;
  readonly interactionMode: ProviderInteractionMode;
  readonly branch: string | null;
  readonly worktreePath: string | null;
}

export interface ThreadCommandInput extends CommandMetadata {
  readonly threadId: ThreadId;
}

export type DeleteThreadInput = ThreadCommandInput;
export type ArchiveThreadInput = ThreadCommandInput;
export type UnarchiveThreadInput = ThreadCommandInput;
export type SettleThreadInput = ThreadCommandInput;

export interface UnsettleThreadInput extends ThreadCommandInput {
  readonly reason: "user";
}

export interface SetThreadAutoSettleInput extends ThreadCommandInput {
  /** False keeps the thread out of automatic settlement; true lets it settle on its own again. */
  readonly enabled: boolean;
}

export interface PinThreadInput extends ThreadCommandInput {
  /** Initial slot in the user-arranged pinned order; omit to pin keyless. */
  readonly orderKey?: string;
}
export type UnpinThreadInput = ThreadCommandInput;

export interface ReorderPinnedThreadInput extends ThreadCommandInput {
  /** Fractional-index key that sorts between the drop position's neighbors. */
  readonly orderKey: string;
}

export interface ReorderActiveThreadInput extends ThreadCommandInput {
  /** Fractional-index key that sorts between the drop position's neighbors. */
  readonly orderKey: string;
}

export interface SnoozeThreadInput extends ThreadCommandInput {
  readonly snoozedUntil: string;
}

export interface UnsnoozeThreadInput extends ThreadCommandInput {
  readonly reason: "user";
}

export interface VisitThreadInput extends ThreadCommandInput {
  /** Watermark of the thread state the viewer has seen (ISO timestamp). */
  readonly visitedAt: string;
}

export type MarkThreadUnreadInput = ThreadCommandInput;

export interface UpdateThreadMetadataInput extends ThreadCommandInput {
  readonly limitRecovery?: import("@hal-c2/contracts").OrchestrationV2LimitRecoveryUpdate | null;
  readonly title?: string;
  readonly modelSelection?: ModelSelection;
  /** The thread's selectionRevision the modelSelection was picked against; sent only with it. */
  readonly selectionBase?: number;
  readonly branch?: string | null;
  readonly worktreePath?: string | null;
  /** Kick off an async title regeneration for the thread. */
  readonly regenerateTitle?: boolean;
  /** Link (object) or unlink (null) a pull request (#8160). */
  readonly linkedPullRequest?: ThreadLinkedPullRequest | null;
}

export interface SetThreadRuntimeModeInput extends ThreadCommandInput {
  readonly runtimeMode: RuntimeMode;
}

export interface SetThreadInteractionModeInput extends ThreadCommandInput {
  readonly interactionMode: ProviderInteractionMode;
}

interface StartThreadBootstrap {
  readonly createThread?: {
    readonly projectId: ProjectId;
    readonly title: string;
    readonly modelSelection: ModelSelection;
    readonly runtimeMode: RuntimeMode;
    readonly interactionMode: ProviderInteractionMode;
    readonly branch: string | null;
    readonly worktreePath: string | null;
    readonly createdAt: string;
  };
  readonly prepareWorktree?: {
    /** V2 worktree launches always fail rather than falling back to the project checkout. */
    readonly requireWorktree?: boolean;
    readonly projectCwd: string;
    readonly baseBranch: string;
    readonly branch?: string;
    readonly startFromOrigin?: boolean;
  };
  readonly runSetupScript?: boolean;
}

export interface StartThreadTurnInput extends ThreadCommandInput {
  readonly message: {
    readonly messageId: MessageId;
    readonly role: "user";
    readonly text: string;
    readonly attachments: ReadonlyArray<ChatAttachment | UploadChatAttachment>;
    readonly context?: import("@hal-c2/contracts").OrchestrationMessageContext;
  };
  readonly modelSelection?: ModelSelection;
  /** The thread's selectionRevision the modelSelection was picked against; sent only with it. */
  readonly selectionBase?: number;
  readonly titleSeed?: string;
  readonly runtimeMode: RuntimeMode;
  readonly interactionMode: ProviderInteractionMode;
  readonly bootstrap?: StartThreadBootstrap;
  readonly sourceProposedPlan?: { readonly threadId: ThreadId; readonly planId: PlanId };
  readonly dispatchMode?: "auto" | "queue" | "steer" | "restart" | "start";
  /** Start a new provider conversation with this message; only where `threadFreshSessions` is reported. */
  readonly freshSession?: boolean;
  /** The user left on the offer to compact the long idle thread first (`state/compact-offer`). */
  readonly compactFirst?: boolean;
}

export interface InterruptThreadTurnInput extends ThreadCommandInput {
  readonly runId?: RunId;
  /** Temporary caller compatibility while UI naming moves from turns to runs. */
  readonly turnId?: string;
}

export interface ForceStopThreadRunInput extends ThreadCommandInput {
  readonly runId: RunId;
}

export interface RespondToThreadApprovalInput extends ThreadCommandInput {
  readonly requestId: RuntimeRequestId;
  readonly decision: ProviderApprovalDecision;
  /** Text only; declines the approval and tells the agent why. The MC refuses it where it cannot go. */
  readonly feedback?: string;
}

export interface RespondToThreadUserInputInput extends ThreadCommandInput {
  readonly requestId: RuntimeRequestId;
  readonly answers: ProviderUserInputAnswers;
  readonly attachmentsByQuestionId?: import("@hal-c2/contracts").UserInputAttachments;
  /** The records the answers' context links name. */
  readonly context?: import("@hal-c2/contracts").OrchestrationMessageContext;
}

export interface DismissThreadUserInputInput extends ThreadCommandInput {
  readonly requestId: RuntimeRequestId;
}

export interface RevertThreadCheckpointInput extends ThreadCommandInput {
  readonly restoreFiles?: boolean;
  readonly checkpointId?: string;
  readonly scopeId?: string;
  readonly turnCount?: number;
}

export type StopThreadSessionInput = ThreadCommandInput;

export interface ForkThreadFromRunInput extends CommandMetadata {
  readonly sourceThreadId: ThreadId;
  readonly targetThreadId: ThreadId;
  readonly runId: RunId;
  readonly title?: string;
}

export interface StartSideChatInput extends CommandMetadata {
  readonly sourceThreadId: ThreadId;
  readonly targetThreadId: ThreadId;
  /** What it runs on and in, where that is not what its thread does. */
  readonly modelSelection?: ModelSelection;
  readonly interactionMode?: ProviderInteractionMode;
}

export interface MergeThreadBackInput extends CommandMetadata {
  readonly sourceThreadId: ThreadId;
  readonly targetThreadId: ThreadId;
  readonly runId: RunId;
}

export interface ReorderQueuedRunInput extends ThreadCommandInput {
  readonly runId: RunId;
  readonly beforeRunId: RunId | null;
}

export interface PromoteQueuedRunInput extends ThreadCommandInput {
  readonly queuedRunId: RunId;
  readonly targetRunId: RunId;
}

export interface CancelQueuedRunInput extends ThreadCommandInput {
  readonly runId: RunId;
}

export interface EditQueuedRunInput extends ThreadCommandInput {
  readonly runId: RunId;
  readonly text: string;
  /**
   * Full replacement attachment list for the queued message. Omitted =
   * text-only edit that leaves attachments untouched. `dataUrl` entries are
   * persisted against `messageId` (the queued run's user message) before
   * dispatch, so `messageId` is required whenever attachments are present.
   */
  readonly edit?: {
    readonly messageId: MessageId;
    readonly attachments: ReadonlyArray<ChatAttachment | UploadChatAttachment>;
    readonly context?: import("@hal-c2/contracts").OrchestrationMessageContext;
  };
}

const allocateCommandId = Effect.fn("EnvironmentCommands.allocateCommandId")(function* (
  input: CommandMetadata,
) {
  if (input.commandId !== undefined) return input.commandId;
  const crypto = yield* Crypto.Crypto;
  return CommandId.make(yield* crypto.randomUUIDv4.pipe(Effect.orDie));
});

const dispatch = (command: OrchestrationV2Command) =>
  request(ORCHESTRATION_V2_WS_METHODS.dispatchCommand, command);

const getProjection = (threadId: ThreadId) =>
  request(ORCHESTRATION_V2_WS_METHODS.getThreadProjection, { threadId });

const supportsServerResolvedCommandContext = Effect.fn(
  "EnvironmentCommands.supportsServerResolvedCommandContext",
)(function* () {
  const config = yield* getInitialServerConfig();
  return config.environment.capabilities.serverResolvedCommandContext === true;
});

const persistAttachments = Effect.fn("EnvironmentCommands.persistAttachments")(function* (
  threadId: ThreadId,
  messageId: MessageId,
  attachments: ReadonlyArray<ChatAttachment | UploadChatAttachment>,
) {
  const stored = attachments.filter(
    (attachment): attachment is ChatAttachment => !("dataUrl" in attachment),
  );
  const uploads = attachments.filter(
    (attachment): attachment is UploadChatAttachment => "dataUrl" in attachment,
  );
  if (uploads.length === 0) return stored;
  const result = yield* request(WS_METHODS.assetsPersistChatAttachments, {
    threadId,
    messageId,
    attachments: uploads,
  });
  if (stored.length === 0) return result.attachments;
  const byUpload = new Map(
    uploads.map((attachment, index) => [attachment, result.attachments[index]]),
  );
  return attachments.flatMap((attachment) => {
    if (!("dataUrl" in attachment)) return [attachment];
    const persisted = byUpload.get(attachment);
    return persisted === undefined ? [] : [persisted];
  });
});

const mutateProject = Effect.fn("EnvironmentCommands.mutateProject")(function* (
  mutation:
    | {
        readonly type: "project.create";
        readonly commandId: CommandId;
        readonly projectId: ProjectId;
        readonly title: string;
        readonly workspaceRoot: string;
        readonly createWorkspaceRootIfMissing?: boolean;
        readonly defaultModelSelection?: ModelSelection | null;
        readonly scripts?: ReadonlyArray<ProjectScript>;
      }
    | {
        readonly type: "project.update";
        readonly commandId: CommandId;
        readonly projectId: ProjectId;
        readonly title?: string;
        readonly workspaceRoot?: string;
        readonly defaultModelSelection?: ModelSelection | null;
        readonly trusted?: boolean;
        readonly scripts?: ReadonlyArray<ProjectScript>;
      }
    | {
        readonly type: "project.delete";
        readonly commandId: CommandId;
        readonly projectId: ProjectId;
        readonly force?: boolean;
      },
) {
  return yield* request(WS_METHODS.projectsMutate, mutation);
});

export const createProject = Effect.fn("EnvironmentCommands.createProject")(function* (
  input: CreateProjectInput,
) {
  return yield* mutateProject({
    type: "project.create",
    commandId: yield* allocateCommandId(input),
    projectId: input.projectId,
    title: input.title,
    workspaceRoot: input.workspaceRoot,
    ...(input.createWorkspaceRootIfMissing === undefined
      ? {}
      : { createWorkspaceRootIfMissing: input.createWorkspaceRootIfMissing }),
    ...(input.defaultModelSelection === undefined
      ? {}
      : { defaultModelSelection: input.defaultModelSelection }),
    ...(input.scripts === undefined ? {} : { scripts: input.scripts }),
  });
});

export const updateProject = Effect.fn("EnvironmentCommands.updateProject")(function* (
  input: UpdateProjectInput,
) {
  return yield* mutateProject({
    type: "project.update",
    commandId: yield* allocateCommandId(input),
    projectId: input.projectId,
    ...(input.title === undefined ? {} : { title: input.title }),
    ...(input.workspaceRoot === undefined ? {} : { workspaceRoot: input.workspaceRoot }),
    ...(input.defaultModelSelection === undefined
      ? {}
      : { defaultModelSelection: input.defaultModelSelection }),
    ...(input.autoPull === undefined ? {} : { autoPull: input.autoPull }),
    ...(input.projectIcon === undefined ? {} : { projectIcon: input.projectIcon }),
    ...(input.faviconPath === undefined ? {} : { faviconPath: input.faviconPath }),
    ...(input.defaultThreadEnvMode === undefined
      ? {}
      : { defaultThreadEnvMode: input.defaultThreadEnvMode }),
    ...(input.trusted === undefined ? {} : { trusted: input.trusted }),
    ...(input.scripts === undefined ? {} : { scripts: input.scripts }),
    ...(input.pinned === undefined ? {} : { pinned: input.pinned }),
    ...(input.archived === undefined ? {} : { archived: input.archived }),
  });
});

export const deleteProject = Effect.fn("EnvironmentCommands.deleteProject")(function* (
  input: DeleteProjectInput,
) {
  return yield* mutateProject({
    type: "project.delete",
    commandId: yield* allocateCommandId(input),
    projectId: input.projectId,
    ...(input.force === undefined ? {} : { force: input.force }),
  });
});

export const createThread = Effect.fn("EnvironmentCommands.createThread")(function* (
  input: CreateThreadInput,
) {
  return yield* dispatch({
    type: "thread.create",
    commandId: yield* allocateCommandId(input),
    createdBy: "user",
    creationSource: input.creationSource ?? "web",
    threadId: input.threadId,
    projectId: input.projectId,
    title: input.title,
    modelSelection: input.modelSelection,
    runtimeMode: input.runtimeMode,
    interactionMode: input.interactionMode,
    branch: input.branch,
    worktreePath: input.worktreePath,
  });
});

function simpleThreadCommand(
  type:
    | "thread.delete"
    | "thread.archive"
    | "thread.unarchive"
    | "thread.settle"
    | "thread.pin"
    | "thread.unpin",
  input: ThreadCommandInput,
) {
  return allocateCommandId(input).pipe(
    Effect.flatMap((commandId) => dispatch({ type, commandId, threadId: input.threadId })),
  );
}

export const deleteThread = Effect.fn("EnvironmentCommands.deleteThread")(function* (
  input: DeleteThreadInput,
) {
  return yield* simpleThreadCommand("thread.delete", input);
});

export const archiveThread = Effect.fn("EnvironmentCommands.archiveThread")(function* (
  input: ArchiveThreadInput,
) {
  return yield* simpleThreadCommand("thread.archive", input);
});

export const unarchiveThread = Effect.fn("EnvironmentCommands.unarchiveThread")(function* (
  input: UnarchiveThreadInput,
) {
  return yield* simpleThreadCommand("thread.unarchive", input);
});

export const settleThread = Effect.fn("EnvironmentCommands.settleThread")(function* (
  input: SettleThreadInput,
) {
  return yield* simpleThreadCommand("thread.settle", input);
});

export const setThreadAutoSettle = Effect.fn("EnvironmentCommands.setThreadAutoSettle")(function* (
  input: SetThreadAutoSettleInput,
) {
  return yield* dispatch({
    type: "thread.auto-settle.set",
    commandId: yield* allocateCommandId(input),
    threadId: input.threadId,
    enabled: input.enabled,
  });
});

export const pinThread = Effect.fn("EnvironmentCommands.pinThread")(function* (
  input: PinThreadInput,
) {
  const commandId = yield* allocateCommandId(input);
  return yield* dispatch({
    type: "thread.pin",
    commandId,
    threadId: input.threadId,
    ...(input.orderKey === undefined ? {} : { orderKey: input.orderKey }),
  });
});

export const reorderPinnedThread = Effect.fn("EnvironmentCommands.reorderPinnedThread")(function* (
  input: ReorderPinnedThreadInput,
) {
  const commandId = yield* allocateCommandId(input);
  return yield* dispatch({
    type: "thread.pin.reorder",
    commandId,
    threadId: input.threadId,
    orderKey: input.orderKey,
  });
});

export const reorderActiveThread = Effect.fn("EnvironmentCommands.reorderActiveThread")(function* (
  input: ReorderActiveThreadInput,
) {
  return yield* dispatch({
    type: "thread.active.reorder",
    commandId: yield* allocateCommandId(input),
    threadId: input.threadId,
    orderKey: input.orderKey,
  });
});

export const unpinThread = Effect.fn("EnvironmentCommands.unpinThread")(function* (
  input: UnpinThreadInput,
) {
  return yield* simpleThreadCommand("thread.unpin", input);
});

export const unsettleThread = Effect.fn("EnvironmentCommands.unsettleThread")(function* (
  input: UnsettleThreadInput,
) {
  return yield* dispatch({
    type: "thread.unsettle",
    commandId: yield* allocateCommandId(input),
    threadId: input.threadId,
    reason: input.reason,
  });
});

export const snoozeThread = Effect.fn("EnvironmentCommands.snoozeThread")(function* (
  input: SnoozeThreadInput,
) {
  return yield* dispatch({
    type: "thread.snooze",
    commandId: yield* allocateCommandId(input),
    threadId: input.threadId,
    snoozedUntil: input.snoozedUntil,
  });
});

export const unsnoozeThread = Effect.fn("EnvironmentCommands.unsnoozeThread")(function* (
  input: UnsnoozeThreadInput,
) {
  return yield* dispatch({
    type: "thread.unsnooze",
    commandId: yield* allocateCommandId(input),
    threadId: input.threadId,
    reason: input.reason,
  });
});

export const visitThread = Effect.fn("EnvironmentCommands.visitThread")(function* (
  input: VisitThreadInput,
) {
  return yield* dispatch({
    type: "thread.visit",
    commandId: yield* allocateCommandId(input),
    threadId: input.threadId,
    visitedAt: input.visitedAt,
  });
});

export const markThreadUnread = Effect.fn("EnvironmentCommands.markThreadUnread")(function* (
  input: MarkThreadUnreadInput,
) {
  return yield* dispatch({
    type: "thread.mark-unread",
    commandId: yield* allocateCommandId(input),
    threadId: input.threadId,
  });
});

export const updateThreadMetadata = Effect.fn("EnvironmentCommands.updateThreadMetadata")(
  function* (input: UpdateThreadMetadataInput) {
    const commandId = yield* allocateCommandId(input);
    let result = null;
    if (
      input.title !== undefined ||
      input.branch !== undefined ||
      input.worktreePath !== undefined ||
      input.regenerateTitle !== undefined ||
      input.linkedPullRequest !== undefined ||
      input.limitRecovery !== undefined
    ) {
      result = yield* dispatch({
        type: "thread.metadata.update",
        ...(input.limitRecovery === undefined ? {} : { limitRecovery: input.limitRecovery }),
        commandId,
        threadId: input.threadId,
        ...(input.title === undefined ? {} : { title: input.title }),
        ...(input.branch === undefined ? {} : { branch: input.branch }),
        ...(input.worktreePath === undefined ? {} : { worktreePath: input.worktreePath }),
        ...(input.regenerateTitle === undefined ? {} : { regenerateTitle: input.regenerateTitle }),
        ...(input.linkedPullRequest === undefined
          ? {}
          : { linkedPullRequest: input.linkedPullRequest }),
      });
    }
    if (input.modelSelection !== undefined) {
      const type = (yield* supportsServerResolvedCommandContext())
        ? ("thread.model-selection.set" as const)
        : modelSelectionCommandType(
            (yield* getProjection(input.threadId)).thread.providerInstanceId,
            input.modelSelection,
          );
      result = yield* dispatch({
        type,
        commandId: result === null ? commandId : CommandId.make(`${commandId}:model-selection`),
        threadId: input.threadId,
        modelSelection: input.modelSelection,
        ...(type === "thread.model-selection.set" && input.selectionBase !== undefined
          ? { selectionBase: input.selectionBase }
          : {}),
      });
    }
    return result ?? { sequence: 0 };
  },
);

export const setThreadRuntimeMode = Effect.fn("EnvironmentCommands.setThreadRuntimeMode")(
  function* (input: SetThreadRuntimeModeInput) {
    return yield* dispatch({
      type: "thread.runtime-mode.set",
      commandId: yield* allocateCommandId(input),
      threadId: input.threadId,
      runtimeMode: input.runtimeMode,
    });
  },
);

export const setThreadInteractionMode = Effect.fn("EnvironmentCommands.setThreadInteractionMode")(
  function* (input: SetThreadInteractionModeInput) {
    return yield* dispatch({
      type: "thread.interaction-mode.set",
      commandId: yield* allocateCommandId(input),
      threadId: input.threadId,
      interactionMode: input.interactionMode,
    });
  },
);

/** A message's model pick and the revision it was made against; the base never goes alone. */
const pickedSelection = (input: StartThreadTurnInput) =>
  input.modelSelection === undefined
    ? {}
    : {
        modelSelection: input.modelSelection,
        ...(input.selectionBase === undefined ? {} : { selectionBase: input.selectionBase }),
      };

export const startThreadTurn = Effect.fn("EnvironmentCommands.startThreadTurn")(function* (
  input: StartThreadTurnInput,
) {
  const commandId = yield* allocateCommandId(input);
  const attachments = yield* persistAttachments(
    input.threadId,
    input.message.messageId,
    input.message.attachments,
  );
  const context = remapComposerContextAttachments(
    input.message.context,
    input.message.attachments,
    attachments,
  );
  const bootstrap = input.bootstrap?.createThread;
  const prepareWorktree = input.bootstrap?.prepareWorktree;
  if (bootstrap !== undefined || prepareWorktree !== undefined) {
    const existingProjection =
      bootstrap === undefined ? yield* getProjection(input.threadId) : null;
    const thread = bootstrap ?? existingProjection!.thread;
    const workspaceStrategy =
      prepareWorktree !== undefined
        ? {
            type: "worktree" as const,
            baseRef: prepareWorktree.baseBranch,
            ...(prepareWorktree.branch === undefined ? {} : { branch: prepareWorktree.branch }),
            ...(prepareWorktree.startFromOrigin === undefined
              ? {}
              : { startFromOrigin: prepareWorktree.startFromOrigin }),
          }
        : bootstrap?.worktreePath
          ? {
              type: "existing_worktree" as const,
              worktreePath: bootstrap.worktreePath,
              ...(bootstrap.branch === null ? {} : { branch: bootstrap.branch }),
            }
          : {
              type: "root" as const,
              ...(bootstrap?.branch === null || bootstrap?.branch === undefined
                ? {}
                : { branch: bootstrap.branch }),
            };
    return yield* request(ORCHESTRATION_V2_WS_METHODS.launchThread, {
      commandId,
      creationSource: input.creationSource ?? "web",
      threadId: input.threadId,
      ...(bootstrap === undefined ? { reuseExistingThread: true } : {}),
      projectId: thread.projectId,
      title: input.titleSeed ?? thread.title,
      generateTitle: input.titleSeed !== undefined,
      modelSelection: input.modelSelection ?? thread.modelSelection,
      runtimeMode: input.runtimeMode,
      interactionMode: input.interactionMode,
      workspaceStrategy,
      initialMessage: {
        messageId: input.message.messageId,
        text: input.message.text,
        ...(context ? { context } : {}),
        attachments,
      },
    });
  }

  const requestedMode = input.dispatchMode ?? "auto";
  if (requestedMode === "start") {
    return yield* dispatch({
      type: "message.dispatch",
      commandId,
      createdBy: "user",
      creationSource: input.creationSource ?? "web",
      threadId: input.threadId,
      messageId: input.message.messageId,
      text: input.message.text,
      ...(context ? { context } : {}),
      attachments,
      ...pickedSelection(input),
      interactionMode: input.interactionMode,
      ...(input.sourceProposedPlan === undefined
        ? {}
        : { sourcePlanRef: input.sourceProposedPlan }),
      dispatchMode: { type: "start_immediately" },
    });
  }

  const serverResolvesCommandContext = yield* supportsServerResolvedCommandContext();
  const projection = serverResolvesCommandContext ? null : yield* getProjection(input.threadId);
  const activeRun = projection?.runs.findLast(
    (run) =>
      run.status === "preparing" ||
      run.status === "starting" ||
      run.status === "running" ||
      run.status === "waiting",
  );
  const activeProviderThread =
    activeRun === undefined
      ? undefined
      : projection?.providerThreads.find((thread) => thread.id === activeRun.providerThreadId);
  const activeProviderSession =
    activeProviderThread?.providerSessionId === null ||
    activeProviderThread?.providerSessionId === undefined
      ? undefined
      : projection?.providerSessions.find(
          (session) => session.id === activeProviderThread.providerSessionId,
        );
  const turnCapabilities = activeProviderSession?.capabilities.turns;
  const dispatchMode = serverResolvesCommandContext
    ? requestedMode === "queue"
      ? ({ type: "queue_after_active" } as const)
      : ({ type: "start_immediately" } as const)
    : activeRun === undefined
      ? ({ type: "start_immediately" } as const)
      : requestedMode === "steer"
        ? ({ type: "steer_active", targetRunId: activeRun.id } as const)
        : requestedMode === "restart"
          ? ({ type: "restart_active", targetRunId: activeRun.id } as const)
          : requestedMode === "queue"
            ? ({ type: "queue_after_active" } as const)
            : turnCapabilities?.supportsActiveSteering === true
              ? ({ type: "steer_active", targetRunId: activeRun.id } as const)
              : turnCapabilities?.supportsQueuedMessages === true
                ? ({ type: "queue_after_active" } as const)
                : turnCapabilities?.supportsSteeringByInterruptRestart === true
                  ? ({ type: "restart_active", targetRunId: activeRun.id } as const)
                  : ({ type: "queue_after_active" } as const);
  const shouldSendTitleSeed =
    input.titleSeed !== undefined &&
    (serverResolvesCommandContext || projection?.messages.length === 0);
  return yield* dispatch({
    type: "message.dispatch",
    commandId,
    createdBy: "user",
    creationSource: input.creationSource ?? "web",
    threadId: input.threadId,
    messageId: input.message.messageId,
    text: input.message.text,
    ...(context ? { context } : {}),
    attachments,
    ...(shouldSendTitleSeed ? { titleSeed: input.titleSeed } : {}),
    ...pickedSelection(input),
    interactionMode: input.interactionMode,
    ...(input.sourceProposedPlan === undefined ? {} : { sourcePlanRef: input.sourceProposedPlan }),
    ...(serverResolvesCommandContext && requestedMode !== "queue"
      ? { deliveryIntent: requestedMode }
      : {}),
    ...(input.freshSession ? { freshSession: true } : {}),
    ...(input.compactFirst ? { compactFirst: true } : {}),
    dispatchMode,
  });
});

/**
 * The run `interruptThreadTurn` stops when it is given no run: the thread's
 * active run, else the latest run whose background work still runs, awaited or not:
 * Stop is how the user ends a dev server the agent left behind.
 * `undefined` when the thread has nothing to interrupt.
 */
export const interruptibleThreadRun = Effect.fn("EnvironmentCommands.interruptibleThreadRun")(
  function* (threadId: ThreadId) {
    return interruptibleRunOf(yield* getProjection(threadId));
  },
);

function interruptibleRunOf(projection: OrchestrationV2ThreadProjection): RunId | undefined {
  const active = projection.runs.findLast(
    (run) =>
      run.status === "preparing" ||
      run.status === "starting" ||
      run.status === "running" ||
      run.status === "waiting",
  )?.id;
  if (active !== undefined) return active;
  // Ordinal order, not creation order: a held run that a newer run passed is
  // renumbered above it, so the last-created run need not be the latest.
  const latestRun = latestUnheldRun(projection);
  return derivePendingBackgroundWork({
    latestRun,
    providerThreads: projection.providerThreads,
    turnItems: projection.turnItems,
    activeProviderThreadId: projection.thread.activeProviderThreadId,
    runs: projection.runs,
  }).length > 0
    ? latestRun?.id
    : undefined;
}

/**
 * Stop a thread's run. Given no run it asks the MC for the thread to find one, and the
 * open thread then shows as ended what that answer says ended: a command the client's
 * copy still had running has nothing left to stop, and no event would clear it.
 */
export const interruptThreadTurn = Effect.fn("EnvironmentCommands.interruptThreadTurn")(function* (
  input: InterruptThreadTurnInput,
) {
  let runId = input.runId ?? (input.turnId as RunId | undefined);
  if (runId === undefined) {
    const projection = yield* getProjection(input.threadId);
    runId = interruptibleRunOf(projection);
    const { target } = yield* EnvironmentSupervisor;
    const followed = yield* Effect.serviceOption(ThreadHistoryController);
    if (Option.isSome(followed)) {
      yield* followed.value.adoptEnded(target.environmentId, projection);
    }
  }
  if (runId === undefined) return { sequence: 0 };
  return yield* dispatch({
    type: "run.interrupt",
    commandId: yield* allocateCommandId(input),
    threadId: input.threadId,
    runId,
    stopDelegated: true,
  });
});

/**
 * The user's Stop of a subagent's thread that has no run to interrupt (`run.interrupt`
 * without a run): the MC ends the task its parent still lists as working, and what the
 * thread delegated.
 */
export const stopThreadWithoutRun = Effect.fn("EnvironmentCommands.stopThreadWithoutRun")(
  function* (input: ThreadCommandInput) {
    return yield* dispatch({
      type: "run.interrupt",
      commandId: yield* allocateCommandId(input),
      threadId: input.threadId,
      stopDelegated: true,
    });
  },
);

export interface StopSubagentInput extends ThreadCommandInput {
  readonly runId: RunId;
  readonly subagentId: NodeId;
}

/**
 * The user's Stop of one subagent the provider runs itself (`subagent.stop`): the run it works
 * for and its siblings go on. The MC refuses one the provider does not confirm.
 */
export const stopSubagent = Effect.fn("EnvironmentCommands.stopSubagent")(function* (
  input: StopSubagentInput,
) {
  return yield* dispatch({
    type: "subagent.stop",
    commandId: yield* allocateCommandId(input),
    threadId: input.threadId,
    runId: input.runId,
    subagentId: input.subagentId,
  });
});

/**
 * Force stop a run whose agent did not answer the user's Stop (`run.force-stop`): the MC
 * kills the thread's own agent and ends the run. A user action only.
 */
export const forceStopThreadRun = Effect.fn("EnvironmentCommands.forceStopThreadRun")(function* (
  input: ForceStopThreadRunInput,
) {
  return yield* dispatch({
    type: "run.force-stop",
    commandId: yield* allocateCommandId(input),
    threadId: input.threadId,
    runId: input.runId,
  });
});

export const respondToThreadApproval = Effect.fn("EnvironmentCommands.respondToThreadApproval")(
  function* (input: RespondToThreadApprovalInput) {
    return yield* dispatch({
      type: "runtime-request.respond",
      commandId: yield* allocateCommandId(input),
      threadId: input.threadId,
      requestId: input.requestId,
      decision: input.decision,
      ...(input.feedback === undefined ? {} : { feedback: input.feedback }),
    });
  },
);

export const respondToThreadUserInput = Effect.fn("EnvironmentCommands.respondToThreadUserInput")(
  function* (input: RespondToThreadUserInputInput) {
    return yield* dispatch({
      type: "runtime-request.respond",
      commandId: yield* allocateCommandId(input),
      threadId: input.threadId,
      requestId: input.requestId,
      answers: input.answers,
      ...(input.attachmentsByQuestionId === undefined
        ? {}
        : { attachmentsByQuestionId: input.attachmentsByQuestionId }),
      ...(input.context === undefined ? {} : { context: input.context }),
    });
  },
);

export const dismissThreadUserInput = Effect.fn("EnvironmentCommands.dismissThreadUserInput")(
  function* (input: DismissThreadUserInputInput) {
    return yield* dispatch({
      type: "thread.user-input.dismiss",
      commandId: yield* allocateCommandId(input),
      threadId: input.threadId,
      requestId: input.requestId,
    });
  },
);

export const revertThreadCheckpoint = Effect.fn("EnvironmentCommands.revertThreadCheckpoint")(
  function* (input: RevertThreadCheckpointInput) {
    if (
      input.checkpointId !== undefined &&
      input.scopeId !== undefined &&
      (yield* supportsServerResolvedCommandContext())
    ) {
      return yield* dispatch({
        type: "checkpoint.rollback",
        ...(input.restoreFiles === undefined ? {} : { restoreFiles: input.restoreFiles }),
        commandId: yield* allocateCommandId(input),
        threadId: input.threadId,
        scopeId: CheckpointScopeId.make(input.scopeId),
        checkpointId: CheckpointId.make(input.checkpointId),
      });
    }
    const projection = yield* getProjection(input.threadId);
    const checkpoint =
      projection.checkpoints.find(
        (candidate) => candidate.id === input.checkpointId && candidate.scopeId === input.scopeId,
      ) ??
      (input.turnCount === 0
        ? projection.checkpoints.findLast(
            (candidate) => candidate.ordinalWithinScope === 0 && candidate.appRunOrdinal === null,
          )
        : // A turn count is a position among the diff checkpoints, not a run ordinal.
          diffCheckpoints(projection)[(input.turnCount ?? 0) - 1]);
    if (checkpoint === undefined || checkpoint.status !== "ready") {
      const target =
        input.checkpointId === undefined
          ? `run ordinal ${input.turnCount ?? "unknown"}`
          : `checkpoint ${input.checkpointId}`;
      return yield* new OrchestrationV2CheckpointUnavailableError({
        threadId: input.threadId,
        target,
      });
    }
    return yield* dispatch({
      type: "checkpoint.rollback",
      ...(input.restoreFiles === undefined ? {} : { restoreFiles: input.restoreFiles }),
      commandId: yield* allocateCommandId(input),
      threadId: input.threadId,
      scopeId: checkpoint.scopeId,
      checkpointId: checkpoint.id,
    });
  },
);

export const stopThreadSession = Effect.fn("EnvironmentCommands.stopThreadSession")(function* (
  input: StopThreadSessionInput,
) {
  const projection = yield* getProjection(input.threadId);
  const commandId = yield* allocateCommandId(input);
  let result = { sequence: 0 };
  for (const session of projection.providerSessions) {
    result = yield* dispatch({
      type: "provider-session.detach",
      commandId: CommandId.make(`${commandId}:detach:${session.id}`),
      threadId: input.threadId,
      providerSessionId: session.id,
      reason: "client-requested",
    });
  }
  return result;
});

export const forkThreadFromRun = Effect.fn("EnvironmentCommands.forkThreadFromRun")(function* (
  input: ForkThreadFromRunInput,
) {
  return yield* dispatch({
    type: "thread.fork",
    commandId: yield* allocateCommandId(input),
    createdBy: "user",
    creationSource: input.creationSource ?? "web",
    sourceThreadId: input.sourceThreadId,
    targetThreadId: input.targetThreadId,
    sourcePoint: { type: "run", runId: input.runId },
    ...(input.title === undefined ? {} : { title: input.title }),
  });
});

/** Fork a side chat off a thread's last finished run (`capabilities.sideChats`). */
export const startSideChat = Effect.fn("EnvironmentCommands.startSideChat")(function* (
  input: StartSideChatInput,
) {
  return yield* dispatch({
    type: "thread.fork",
    commandId: yield* allocateCommandId(input),
    createdBy: "user",
    creationSource: input.creationSource ?? "web",
    sourceThreadId: input.sourceThreadId,
    targetThreadId: input.targetThreadId,
    sourcePoint: { type: "latest_stable" },
    sideChat: true,
    ...(input.modelSelection === undefined ? {} : { modelSelection: input.modelSelection }),
    ...(input.interactionMode === undefined ? {} : { interactionMode: input.interactionMode }),
  });
});

export const mergeThreadBack = Effect.fn("EnvironmentCommands.mergeThreadBack")(function* (
  input: MergeThreadBackInput,
) {
  return yield* dispatch({
    type: "thread.merge_back",
    commandId: yield* allocateCommandId(input),
    createdBy: "user",
    creationSource: input.creationSource ?? "web",
    sourceThreadId: input.sourceThreadId,
    targetThreadId: input.targetThreadId,
    sourcePoint: { type: "run", runId: input.runId },
  });
});

export interface ResumeThreadRunInput extends ThreadCommandInput {
  /** The stopped run to continue. */
  readonly runId: RunId;
  readonly messageId: MessageId;
}

/**
 * Resume a stopped run (`message.dispatch` with `manualContinuationOfRunId`): the MC
 * sends the run's unsent request again, or refuses with why it cannot.
 */
export const resumeThreadRun = Effect.fn("EnvironmentCommands.resumeThreadRun")(function* (
  input: ResumeThreadRunInput,
) {
  return yield* dispatch({
    type: "message.dispatch",
    commandId: yield* allocateCommandId(input),
    createdBy: "user",
    creationSource: input.creationSource ?? "web",
    threadId: input.threadId,
    messageId: input.messageId,
    text: "",
    attachments: [],
    manualContinuationOfRunId: input.runId,
    dispatchMode: { type: "start_immediately" },
  });
});

export const resumeThreadQueue = Effect.fn("EnvironmentCommands.resumeThreadQueue")(function* (
  input: ThreadCommandInput,
) {
  return yield* dispatch({
    type: "queue.resume",
    commandId: yield* allocateCommandId(input),
    threadId: input.threadId,
  });
});

/** Allow the host a sandbox refusal notice names (`sandbox-host.allow`) for the thread's project. */
export const allowSandboxHost = Effect.fn("EnvironmentCommands.allowSandboxHost")(function* (
  input: ThreadCommandInput & { readonly itemId: TurnItemId },
) {
  return yield* dispatch({
    type: "sandbox-host.allow",
    commandId: yield* allocateCommandId(input),
    threadId: input.threadId,
    itemId: input.itemId,
  });
});

export const reorderQueuedRun = Effect.fn("EnvironmentCommands.reorderQueuedRun")(function* (
  input: ReorderQueuedRunInput,
) {
  return yield* dispatch({
    type: "queued-run.reorder",
    commandId: yield* allocateCommandId(input),
    threadId: input.threadId,
    runId: input.runId,
    beforeRunId: input.beforeRunId,
  });
});

export const promoteQueuedRun = Effect.fn("EnvironmentCommands.promoteQueuedRun")(function* (
  input: PromoteQueuedRunInput,
) {
  return yield* dispatch({
    type: "queued-message.promote-to-steer",
    commandId: yield* allocateCommandId(input),
    threadId: input.threadId,
    queuedRunId: input.queuedRunId,
    targetRunId: input.targetRunId,
  });
});

export const startQueuedRun = Effect.fn("EnvironmentCommands.startQueuedRun")(function* (
  input: CancelQueuedRunInput,
) {
  return yield* dispatch({
    type: "queued-run.start",
    commandId: yield* allocateCommandId(input),
    threadId: input.threadId,
    runId: input.runId,
  });
});

export const cancelQueuedRun = Effect.fn("EnvironmentCommands.cancelQueuedRun")(function* (
  input: CancelQueuedRunInput,
) {
  return yield* dispatch({
    type: "queued-run.cancel",
    commandId: yield* allocateCommandId(input),
    threadId: input.threadId,
    runId: input.runId,
  });
});

export const editQueuedRun = Effect.fn("EnvironmentCommands.editQueuedRun")(function* (
  input: EditQueuedRunInput,
) {
  const attachments =
    input.edit === undefined
      ? undefined
      : yield* persistAttachments(input.threadId, input.edit.messageId, input.edit.attachments);
  return yield* dispatch({
    type: "queued-run.edit",
    commandId: yield* allocateCommandId(input),
    threadId: input.threadId,
    runId: input.runId,
    text: input.text,
    ...(attachments === undefined ? {} : { attachments }),
    ...(input.edit?.context && attachments
      ? {
          context: remapComposerContextAttachments(
            input.edit.context,
            input.edit.attachments,
            attachments,
          ),
        }
      : {}),
  });
});

export type LinkThreadPullRequestInput = Omit<
  Extract<OrchestrationV2Command, { type: "thread.pull-request.link" }>,
  "type" | "commandId"
> &
  CommandMetadata;
export type UnlinkThreadPullRequestInput = Omit<
  Extract<OrchestrationV2Command, { type: "thread.pull-request.unlink" }>,
  "type" | "commandId"
> &
  CommandMetadata;
export type WatchThreadPullRequestInput = Omit<
  Extract<OrchestrationV2Command, { type: "thread.pull-request-link.notify" }>,
  "type" | "commandId"
> &
  CommandMetadata;
export const linkThreadPullRequest = Effect.fn("EnvironmentCommands.linkThreadPullRequest")(
  function* (input: LinkThreadPullRequestInput) {
    return yield* dispatch({
      ...input,
      type: "thread.pull-request.link",
      commandId: yield* allocateCommandId(input),
    });
  },
);
/** Which news of a linked pull request wakes the thread: null is every kind, none ends the watch. */
export const watchThreadPullRequest = Effect.fn("EnvironmentCommands.watchThreadPullRequest")(
  function* (input: WatchThreadPullRequestInput) {
    return yield* dispatch({
      ...input,
      type: "thread.pull-request-link.notify",
      commandId: yield* allocateCommandId(input),
    });
  },
);
export const unlinkThreadPullRequest = Effect.fn("EnvironmentCommands.unlinkThreadPullRequest")(
  function* (input: UnlinkThreadPullRequestInput) {
    return yield* dispatch({
      ...input,
      type: "thread.pull-request.unlink",
      commandId: yield* allocateCommandId(input),
    });
  },
);
