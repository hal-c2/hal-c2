import { describe, expect, it } from "bun:test";

import {
  ProjectId,
  ProviderInstanceId,
  RunId,
  ThreadId,
  TurnItemId,
  type OrchestrationProjectShell,
  type OrchestrationV2ThreadProjection,
  type OrchestrationV2ThreadShell,
} from "@hal-c2/contracts";
import * as DateTime from "effect/DateTime";

import {
  awaitedSubagentsOf,
  continueWorkingSince,
  presentTuiShell,
  withWhatIsAsked,
  compactsRun,
  drawnMessageText,
  isOwnThread,
  isSideChat,
  mayBeSnoozed,
  presentTuiThread,
  waitsOnBackground,
  type TuiQueuedMessage,
  type OtherStop,
  type TuiThreadExtras,
} from "./orchestrationV2Adapter.ts";
import { threadTransitions } from "./host/notificationsState.ts";
import { drawnPlanMarkdown } from "./proposedPlan.ts";

const now = DateTime.makeUnsafe("2026-08-11T10:00:00.000Z");
const projectId = ProjectId.make("project-1");
const threadId = ThreadId.make("thread-1");
const providerInstanceId = ProviderInstanceId.make("codex");

const project: OrchestrationProjectShell = {
  id: projectId,
  title: "Project",
  workspaceRoot: "/workspace/project",
  repositoryIdentity: null,
  defaultModelSelection: null,
  scripts: [],
  createdAt: "2026-08-11T09:00:00.000Z",
  updatedAt: "2026-08-11T09:00:00.000Z",
};

function shell(overrides: Partial<OrchestrationV2ThreadShell> = {}): OrchestrationV2ThreadShell {
  return {
    id: threadId,
    projectId,
    title: "Thread",
    providerInstanceId,
    modelSelection: { instanceId: providerInstanceId, model: "gpt-5.6" },
    runtimeMode: "full-access",
    interactionMode: "default",
    branch: null,
    worktreePath: null,
    activeProviderThreadId: null,
    lineage: {
      rootThreadId: threadId,
      parentThreadId: null,
      relationshipToParent: null,
    },
    forkedFrom: null,
    createdBy: "user",
    creationSource: "web",
    latestRunId: null,
    activeRunId: null,
    status: "idle",
    pendingRuntimeRequest: null,
    latestVisibleMessage: null,
    latestUserMessageAt: null,
    hasActionableProposedPlan: false,
    itemCount: 0,
    visibleItemCount: 0,
    createdAt: now,
    updatedAt: now,
    archivedAt: null,
    settledOverride: null,
    settledAt: null,
    lastVisitedAt: null,
    deletedAt: null,
    ...overrides,
  };
}

function projection(): OrchestrationV2ThreadProjection {
  const thread = shell();
  const reasoningItem = {
    id: TurnItemId.make("item-1"),
    threadId,
    runId: RunId.make("run-1"),
    nodeId: null,
    providerThreadId: null,
    providerTurnId: null,
    nativeItemRef: null,
    parentItemId: null,
    ordinal: 0,
    status: "completed",
    title: null,
    startedAt: now,
    completedAt: now,
    updatedAt: now,
    type: "reasoning",
    text: "Mapped the turn",
    streaming: false,
  } as const;
  return {
    thread: {
      id: thread.id,
      projectId: thread.projectId,
      title: thread.title,
      providerInstanceId: thread.providerInstanceId,
      modelSelection: thread.modelSelection,
      runtimeMode: thread.runtimeMode,
      interactionMode: thread.interactionMode,
      branch: thread.branch,
      worktreePath: thread.worktreePath,
      activeProviderThreadId: thread.activeProviderThreadId,
      lineage: thread.lineage,
      forkedFrom: thread.forkedFrom,
      createdBy: thread.createdBy,
      creationSource: thread.creationSource,
      createdAt: now,
      updatedAt: now,
      archivedAt: null,
      settledOverride: null,
      settledAt: null,
      lastVisitedAt: null,
      deletedAt: null,
    },
    runs: [],
    attempts: [],
    nodes: [],
    subagents: [],
    providerSessions: [],
    providerThreads: [],
    providerTurns: [],
    runtimeRequests: [],
    messages: [],
    plans: [],
    turnItems: [reasoningItem],
    checkpointScopes: [],
    checkpoints: [],
    contextHandoffs: [],
    contextTransfers: [],
    visibleTurnItems: [
      {
        position: 0,
        visibility: "local",
        sourceThreadId: threadId,
        sourceItemId: reasoningItem.id,
        item: reasoningItem,
      },
    ],
    updatedAt: now,
  };
}

describe("orchestration V2 TUI presentation", () => {
  it("preserves thread relationships for sidebar filtering and subthread navigation", () => {
    const subagent = shell({
      id: ThreadId.make("subagent"),
      lineage: {
        rootThreadId: threadId,
        parentThreadId: threadId,
        relationshipToParent: "subagent",
      },
    });
    const fork = shell({
      id: ThreadId.make("fork"),
      lineage: {
        rootThreadId: threadId,
        parentThreadId: threadId,
        relationshipToParent: "fork",
      },
    });
    const result = presentTuiShell({
      schemaVersion: 1,
      snapshotSequence: 1,
      projects: [project],
      threads: [shell(), subagent, fork],
      archivedThreads: [],
    });
    expect(result.threads).toMatchObject([
      { id: threadId, lineage: shell().lineage },
      { id: subagent.id, lineage: subagent.lineage },
      { id: fork.id, lineage: fork.lineage },
    ]);
  });

  it("asks for a nested subagent on the thread that has the row, an approval first", () => {
    const child = (id: string, parent: string, kind: string | null, secret = false) =>
      shell({
        // Its agent waits for the answer.
        status: "running",
        latestRunId: RunId.make(`run-${id}`),
        activeRunId: RunId.make(`run-${id}`),
        activityRunStatus: "running",
        id: ThreadId.make(id),
        lineage: {
          rootThreadId: threadId,
          parentThreadId: ThreadId.make(parent),
          relationshipToParent: "subagent",
        },
        ...(kind === null
          ? {}
          : {
              pendingRuntimeRequest: {
                id: `ask-${id}`,
                kind,
                createdAt: now,
                ...(secret ? { secret } : {}),
              } as never,
            }),
      });
    const present = (...children: ReturnType<typeof child>[]) =>
      withWhatIsAsked(
        presentTuiShell({
          schemaVersion: 1,
          snapshotSequence: 1,
          projects: [project],
          threads: [shell(), ...children],
          archivedThreads: [],
        }).threads,
      )[0]!;
    expect(
      present(
        child("asks", threadId, "user_input"),
        child("between", threadId, null),
        child("runs", "between", "command"),
      ),
    ).toMatchObject({
      hasPendingApprovals: true,
      hasPendingUserInput: false,
      childRequest: { threadId: "runs", kind: "approval" },
    });
    // Its parent's agent can answer a question, but not give a secret.
    const question = present(child("asks", threadId, "user_input"));
    expect(question).toMatchObject({
      hasPendingApprovals: false,
      hasPendingUserInput: false,
      childRequest: { threadId: "asks", kind: "input" },
    });
    expect(question.pendingUserInputAt).toBeUndefined();
    expect(question.openRequests).toBeUndefined();
    expect(mayBeSnoozed(question, "2026-07-15T12:00:00.000Z")).toBe(true);
    const secret = present(
      child("asks", threadId, "user_input"),
      child("signs-in", threadId, "user_input", true),
    );
    expect(secret).toMatchObject({
      hasPendingApprovals: false,
      hasPendingUserInput: true,
      pendingUserInputAt: DateTime.formatIso(now),
      childRequest: { threadId: "signs-in", kind: "secret" },
      openRequests: [{ id: "ask-signs-in", kind: "secret" }],
    });
    expect(mayBeSnoozed(secret, "2026-07-15T12:00:00.000Z")).toBe(false);
    // Two that name each other have no thread above them; nothing is asked on anyone's behalf.
    const lost = present(child("a", "b", "command"), child("b", "a", null));
    expect(lost.childRequest).toBeUndefined();
    expect(lost.hasPendingApprovals).toBe(false);
  });

  it("marks an approval that waits under a newer question, and the other way round", () => {
    const at = (minute: number) => DateTime.makeUnsafe(`2026-07-15T10:0${minute}:00.000Z`);
    const asks = (kind: string, minute: number) =>
      ({ id: `ask-${minute}`, kind, createdAt: at(minute) }) as never;
    // As the MC sends them: the newest first, and alone as the one request.
    const present = (...requests: never[]) =>
      presentTuiShell({
        schemaVersion: 1,
        snapshotSequence: 1,
        projects: [project],
        threads: [shell({ pendingRuntimeRequest: requests[0]!, pendingRuntimeRequests: requests })],
        archivedThreads: [],
      }).threads[0]!;
    const key = (minute: number) => `ask-${minute} ${DateTime.formatIso(at(minute))}`;
    const under = present(asks("user_input", 3), asks("command", 2), asks("user_input", 1));
    expect(under).toMatchObject({
      hasPendingApprovals: true,
      hasPendingUserInput: true,
      pendingUserInputAt: DateTime.formatIso(at(3)),
      pendingQuestions: [key(3), key(1)],
    });
    expect(mayBeSnoozed(under, "2026-07-15T12:00:00.000Z")).toBe(false);
    expect(present(asks("command", 2), asks("user_input", 1))).toMatchObject({
      hasPendingApprovals: true,
      hasPendingUserInput: true,
      pendingUserInputAt: DateTime.formatIso(at(1)),
    });
    // Answering the question that covered the approval is no news of the approval.
    expect(threadTransitions([under], [present(asks("command", 2))])).toEqual([]);
    // A sign-in the MC renews by itself is nobody's to answer.
    expect(present(asks("auth_refresh", 2), asks("user_input", 1))).toMatchObject({
      hasPendingApprovals: false,
      hasPendingUserInput: true,
    });
  });

  it("keeps a row's working time across runs until the user writes or it comes to rest", () => {
    const start = DateTime.makeUnsafe("2026-07-15T12:00:00.000Z");
    const later = DateTime.makeUnsafe("2026-07-15T12:30:00.000Z");
    const present = (fields: Partial<OrchestrationV2ThreadShell>) =>
      presentTuiShell({
        schemaVersion: 1,
        snapshotSequence: 1,
        projects: [project],
        threads: [shell({ latestUserAuthoredMessageAt: start, ...fields })],
        archivedThreads: [],
      });
    const run = (startedAt: typeof start, fields: Partial<OrchestrationV2ThreadShell> = {}) =>
      present({
        latestRunId: RunId.make("run-1"),
        activeRunId: RunId.make("run-1"),
        activityRunStatus: "running",
        activityRunStartedAt: startedAt,
        latestRunStartedAt: startedAt,
        status: "running",
        ...fields,
      });
    const since = (before: ReturnType<typeof run>, next: ReturnType<typeof run>) =>
      continueWorkingSince(before, next).threads[0]!.workingSince;
    expect(since(run(start), run(later))).toBe(DateTime.formatIso(start));
    // A message the user queued starts the moment the run before it ends.
    expect(since(run(start), run(later, { latestUserAuthoredMessageAt: later }))).toBe(
      DateTime.formatIso(later),
    );
    const rested = present({ latestRunStartedAt: start, latestRunCompletedAt: start });
    expect(since(rested, run(later))).toBe(DateTime.formatIso(later));
    // Nothing to carry: the same list, so nothing is drawn again for it.
    const same = run(start);
    expect(continueWorkingSince(same, same)).toBe(same);
  });

  it("preserves active and archived threads in the legacy shell view", () => {
    const activeRunId = RunId.make("run-active");
    const result = presentTuiShell({
      schemaVersion: 1,
      snapshotSequence: 42,
      projects: [project],
      threads: [
        shell({
          latestRunId: activeRunId,
          activeRunId,
          activityRunStatus: "running",
          status: "running",
        }),
      ],
      archivedThreads: [
        shell({
          id: ThreadId.make("thread-archived"),
          archivedAt: now,
        }),
      ],
    });

    expect(result.snapshotSequence).toBe(42);
    expect(result.threads.map((thread) => thread.id)).toEqual([
      threadId,
      ThreadId.make("thread-archived"),
    ]);
    expect(result.threads[0]?.latestTurn?.state).toBe("running");
    expect(result.threads[0]?.session?.status).toBe("running");
    expect(result.threads[1]?.archivedAt).toBe("2026-08-11T10:00:00.000Z");
  });

  it("links a delegated result's notification to its worker and previews the result", () => {
    const base = projection();
    const notice = (fields: Record<string, unknown>) => {
      const item = {
        ...base.turnItems[0],
        id: TurnItemId.make("turn-item:user:message:result"),
        type: "notification",
        source: { kind: "delegated_task", taskIds: ["task:1"] },
        outcome: "completed",
        summary: "Tax tests finished",
        ...fields,
      };
      return presentTuiThread({
        ...base,
        turnItems: [item],
        visibleTurnItems: [{ ...base.visibleTurnItems[0]!, item, sourceItemId: item.id }],
      } as never).activities[0];
    };

    expect(
      notice({
        workerThreadId: "thread:child",
        workerTitle: "Tax tests",
        detail: "12 tests added",
      }),
    ).toMatchObject({
      summary: "Tax tests finished",
      payload: {
        title: "Tax tests finished",
        detail: "12 tests added",
        childThreadId: "thread:child",
        status: "completed",
      },
    });
    expect(notice({ workerThreadId: "thread:child", outcome: "failed" })).toMatchObject({
      payload: { status: "failed", childThreadId: "thread:child" },
    });
    expect(notice({ workerThreadId: "thread:child", outcome: "cancelled" })).toMatchObject({
      payload: { status: "stopped", childThreadId: "thread:child" },
    });
    // One recorded before the MC named the worker has no link.
    expect(notice({})?.payload).not.toHaveProperty("childThreadId");
  });

  describe("a message of only attachments", () => {
    const PROMPT =
      "[User attached one or more files without additional text. Respond using the conversation context and the attached files.]";
    const image = { type: "image", id: "a1", name: "a.png", mimeType: "image/png", sizeBytes: 1 };
    const sent = (text: string, attachments: ReadonlyArray<unknown> = [image]) => {
      const [message] = presentTuiThread({
        ...projection(),
        messages: [
          {
            id: "user-message",
            threadId,
            runId: null,
            nodeId: null,
            role: "user",
            text,
            attachments,
            streaming: false,
            createdAt: now,
            updatedAt: now,
          },
        ],
      } as never).messages;
      return [message!.text, drawnMessageText(message!)];
    };

    it("has no words, also when it was imported with the agent's prompt as its text", () => {
      expect(sent("")).toEqual(["", ""]);
      expect(sent(PROMPT)).toEqual(["", ""]);
    });

    it("keeps the effort it was sent with, undrawn", () => {
      expect(sent(`Ultrathink:\n${PROMPT}`)).toEqual(["Ultrathink:\n", ""]);
    });

    it("keeps the same words where the user wrote them", () => {
      expect(sent(PROMPT, [])).toEqual([PROMPT, PROMPT]);
      expect(sent(`Why does it say ${PROMPT}?`)[0]).toContain(PROMPT);
    });
  });

  it("says when a message that waited in the queue went out, and not when a turn's first one did", () => {
    const later = DateTime.add(now, { minutes: 5 });
    const [message, { item }] = [
      { threadId, nodeId: null, role: "user", text: "a", attachments: [], streaming: false },
      projection().visibleTurnItems[0]!,
    ];
    const wentOut = (inputIntent: string) => {
      const [shown] = presentTuiThread({
        ...projection(),
        messages: [{ ...message, id: "m", runId: "run-1", createdAt: now, updatedAt: now }],
        turnItems: [
          {
            ...item,
            type: "user_message",
            messageId: "m",
            text: "a",
            inputIntent,
            startedAt: later,
          },
        ],
      } as never).messages;
      expect(shown!.createdAt).toBe(DateTime.formatIso(now));
      return (shown as { wentOutAt?: string }).wentOutAt;
    };
    expect(wentOut("queued_turn")).toBe(DateTime.formatIso(later));
    expect(wentOut("promoted_queued_to_steer")).toBe(DateTime.formatIso(later));
    // One sent while its worktree was being made began before the turn did.
    expect(wentOut("turn_start")).toBeUndefined();
  });

  describe("text that holds escape sequences", () => {
    const DIRTY = "\x1b[31mred\x1b[0m\x07 \x1b]0;title\x07done";
    const CLEAN = "red done";
    const message = (role: "user" | "assistant", text: string) => ({
      id: `${role}-message`,
      threadId,
      runId: null,
      nodeId: null,
      role,
      text,
      attachments: [],
      streaming: false,
      createdAt: now,
      updatedAt: now,
    });
    const present = (fields: Record<string, unknown>) =>
      presentTuiThread({ ...projection(), ...fields } as never);

    it("loses them from a reply, and keeps the user's own message as sent beside its drawn text", () => {
      const { messages } = present({
        messages: [message("user", DIRTY), message("assistant", DIRTY)],
      });
      expect(messages.map((entry) => entry.text)).toEqual([DIRTY, CLEAN]);
      expect(messages.map(drawnMessageText)).toEqual([CLEAN, CLEAN]);
    });

    it("leaves nothing of one split over two pieces of a streamed reply", () => {
      const reply = (text: string) =>
        present({ messages: [message("assistant", text)] }).messages[0]!.text;
      expect(reply("a \x1b]0;ti")).toBe("a ");
      expect(reply("a \x1b]0;title\x07b \x1b[3")).toBe("a b ");
      expect(reply("a \x1b]0;title\x07b \x1b[31mc")).toBe("a b c");
    });

    it("loses them from an error row", () => {
      const base = projection();
      const item = {
        ...base.turnItems[0]!,
        type: "error",
        status: "failed",
        failure: { class: "provider_error", code: "x", message: DIRTY, retryable: false },
      };
      const { activities } = present({
        turnItems: [item],
        visibleTurnItems: [{ ...base.visibleTurnItems[0]!, item }],
      });
      expect(JSON.stringify(activities)).toContain(CLEAN);
      expect(JSON.stringify(activities)).not.toMatch(/\\u001b|\\u0007/);
    });

    it("draws a plan without them and implements it as written", () => {
      const plan = {
        id: "plan-1",
        kind: "proposed_plan",
        runId: null,
        status: "active",
        markdown: `# Plan\n${DIRTY}`,
        createdAt: now,
        updatedAt: now,
      };
      const [proposed] = present({ plans: [plan] }).proposedPlans;
      expect(proposed!.planMarkdown).toBe(`# Plan\n${DIRTY}`);
      expect(drawnPlanMarkdown(proposed!)).toBe(`# Plan\n${CLEAN}`);
    });
  });

  it("maps visible V2 turn items into timeline activities", () => {
    const result = presentTuiThread(projection());

    expect(result.id).toBe(threadId);
    expect(result.activities).toHaveLength(1);
    expect(result.activities[0]).toMatchObject({
      kind: "task.completed",
      // Finished reasoning is labelled by what was thought.
      summary: "Mapped the turn",
      sequence: 0,
      payload: {
        title: "Mapped the turn",
        detail: null,
        status: "completed",
      },
    });
  });

  it("shows a subagent that ended without an answer by its last progress", () => {
    const base = projection();
    const subagentItem = {
      ...base.turnItems[0]!,
      id: TurnItemId.make("item-subagent"),
      type: "subagent",
      status: "interrupted",
      subagentId: "task-1",
      origin: "app_owned",
      driver: "codex",
      providerInstanceId,
      childThreadId: ThreadId.make("thread-child"),
      title: "Tax tests",
      prompt: "write the tax tests",
      progress: "Reading the tax code",
      result: "Child task ended with status interrupted.",
    } as unknown as OrchestrationV2ThreadProjection["turnItems"][number];
    const result = presentTuiThread({
      ...base,
      turnItems: [subagentItem],
      visibleTurnItems: [{ ...base.visibleTurnItems[0]!, item: subagentItem }],
    });
    const detail = (result.activities[0]?.payload as { detail?: string }).detail;
    expect(detail).toBe("Reading the tax code");
  });

  it("says what a waiting subagent waits on", () => {
    const base = projection();
    const label = (fields: Record<string, unknown>) => {
      const subagentItem = {
        ...base.turnItems[0]!,
        id: TurnItemId.make("item-subagent"),
        type: "subagent",
        status: "waiting",
        subagentId: "task-1",
        origin: "app_owned",
        driver: "codex",
        providerInstanceId,
        childThreadId: ThreadId.make("thread-child"),
        title: "Tax tests",
        prompt: "write the tax tests",
        result: null,
        ...fields,
      } as unknown as OrchestrationV2ThreadProjection["turnItems"][number];
      const result = presentTuiThread({
        ...base,
        turnItems: [subagentItem],
        visibleTurnItems: [{ ...base.visibleTurnItems[0]!, item: subagentItem }],
      });
      return (result.activities[0]?.payload as { statusLabel?: string }).statusLabel;
    };
    expect(label({ waitingOn: "question" })).toBe("Needs answer");
    expect(label({ waitingOn: "approval" })).toBe("Needs approval");
    // An MC that does not say keeps the approval wording.
    expect(label({})).toBe("Needs approval");
  });

  it("leaves what the MC sent the agent for itself out of the user's messages", () => {
    const base = projection();
    const message = (id: string, fields: Record<string, unknown>) => ({
      id,
      threadId,
      runId: null,
      nodeId: null,
      role: "user",
      text: `<delegated_task_result taskId="task:1">${id}</delegated_task_result>`,
      attachments: [],
      streaming: false,
      createdAt: now,
      updatedAt: now,
      createdBy: "system",
      creationSource: "server",
      ...fields,
    });
    const notification = {
      source: { kind: "delegated_task", taskIds: ["task:1"] },
      outcome: "completed",
      summary: "Tax tests finished",
    };
    const result = presentTuiThread({
      ...base,
      messages: [
        message("typed", {
          createdBy: "user",
          creationSource: "web",
          text: "Add tax",
        }),
        message("result", { notification }),
        // A thread stored before the MC put the notification on the message.
        message("stored", {
          delegatedCompletion: { taskId: "task:1", status: "completed" },
        }),
        // A wake-up stored before the MC put the notification on it.
        message("wake", {
          createdBy: "agent",
          creationSource: "provider",
          providerWake: true,
          text: "Background task completed.",
        }),
        // What the provider's agent wrote is the conversation, its reply included.
        message("reply", {
          role: "assistant",
          createdBy: "agent",
          creationSource: "provider",
          text: "Adding the tax",
        }),
        message("sent", {
          createdBy: "agent",
          creationSource: "provider",
          senderThreadId: "thread:child",
          text: "Done",
        }),
      ],
    } as never);

    expect(result.messages.map((entry) => entry.id as string)).toEqual(["typed", "reply", "sent"]);
  });

  it("says HAL-C2 sent the message that goes on after a usage limit, written as the user's", () => {
    const message = (id: string, fields: Record<string, unknown>) => ({
      id,
      threadId,
      runId: null,
      nodeId: null,
      role: "user",
      text: id,
      attachments: [],
      streaming: false,
      createdAt: now,
      updatedAt: now,
      createdBy: "user",
      creationSource: "web",
      ...fields,
    });
    const result = presentTuiThread({
      ...projection(),
      messages: [
        message("typed", {}),
        // The planner writes as the user from the server too; only a continuation is marked.
        message("planned", { creationSource: "server" }),
        message("continued", {
          creationSource: "server",
          usageLimitContinuationOfRunId: "run:1",
        }),
      ],
    } as never);
    expect(
      result.messages.map((entry) => [
        entry.id as string,
        (entry as { sentByHalC2?: boolean }).sentByHalC2 ?? false,
      ]),
    ).toEqual([
      ["typed", false],
      ["planned", false],
      ["continued", true],
    ]);
  });

  it("says HAL-C2 sent a restart's prompt an older MC stored as an agent's, naming no agent", () => {
    const message = (id: string, fields: object) => ({
      id,
      threadId,
      runId: null,
      role: "user",
      text: id,
      attachments: [],
      streaming: false,
      createdAt: now,
      updatedAt: now,
      createdBy: "agent",
      creationSource: "server",
      ...fields,
    });
    const { messages } = presentTuiThread({
      ...projection(),
      messages: [message("resumed", {}), message("sent", { senderThreadId: "thread:child" })],
    } as never);
    expect(
      messages.map((entry) => (entry as { sentByHalC2?: boolean }).sentByHalC2 ?? false),
    ).toEqual([true, false]);
  });

  it("draws neither a restart's prompt nor a model change with their control characters", () => {
    const run = RunId.make("run-1");
    const notification = {
      source: { kind: "system" },
      outcome: "updated",
      summary: "HAL-C2 restarted and resumed this turn",
    };
    const base = projection();
    const [visible] = base.visibleTurnItems;
    const items = [
      { ...visible!.item, id: "notice", type: "notification", ...notification },
      {
        ...visible!.item,
        id: "typed",
        type: "user_message",
        messageId: "typed",
        selectionChange: "High \u001b[31m→ Low",
      },
    ];
    const message = {
      threadId,
      runId: run,
      role: "user",
      attachments: [],
      streaming: false,
      createdAt: now,
      updatedAt: now,
    };
    const shown = presentTuiThread({
      ...base,
      turnItems: items,
      visibleTurnItems: items.map((item, position) => ({ ...visible!, position, item })),
      messages: [
        { ...message, id: "m1", text: "Continue \u001b]52;c;eA==\u0007here", notification },
        { ...message, id: "typed", text: "Go", createdBy: "user" },
      ],
    } as never);
    const { turnItem } = shown.activities.find((entry) => (entry.id as string) === "notice")!
      .payload as { turnItem: { prompt: string } };
    expect(turnItem.prompt).toStartWith("Continue ");
    const { selectionChange } = shown.messages.at(-1) as { selectionChange?: string };
    expect(selectionChange).toStartWith("High ");
    for (const text of [turnItem.prompt, selectionChange!])
      for (const character of ["\u001b", "\u0007"]) expect(text).not.toContain(character);
  });

  it("opens a pull request's news into what the agent was told of it, not another notice's", () => {
    const run = RunId.make("run-1");
    const base = projection();
    const [visible] = base.visibleTurnItems;
    const notice = (kind: string) => ({
      source: { kind },
      outcome: "updated",
      summary: `News of ${kind}`,
    });
    const item = {
      ...visible!.item,
      id: "notice",
      type: "notification",
      ...notice("pull_request"),
    };
    const message = (id: string, kind: string, text: string) => ({
      id,
      threadId,
      runId: run,
      role: "user",
      text,
      attachments: [],
      streaming: false,
      createdAt: now,
      updatedAt: now,
      notification: notice(kind),
    });
    const shown = presentTuiThread({
      ...base,
      turnItems: [item],
      visibleTurnItems: [{ ...visible!, position: 0, item }],
      messages: [
        message("m1", "system", "HAL-C2 restarted."),
        message("m2", "pull_request", "review-bot wrote:\n> \u001b[31mUse a set\u0007"),
      ],
    } as never);
    const { turnItem } = shown.activities.find((entry) => (entry.id as string) === "notice")!
      .payload as { turnItem: { prompt: string } };
    expect(turnItem.prompt).toBe("review-bot wrote:\n> Use a set");
  });

  it("names the model that answered a run on its replies when it is not the pick", () => {
    const base = projection();
    const run = (id: string, model: string, appliedModel?: string) => ({
      id: RunId.make(id),
      threadId,
      ordinal: 1,
      requestedAt: now,
      startedAt: now,
      completedAt: now,
      userMessageId: `m-${id}`,
      queuePosition: null,
      status: "completed",
      modelSelection: { instanceId: "claudeAgent", model },
      ...(appliedModel ? { appliedModel } : {}),
    });
    const reply = (id: string, runId: string) => ({
      id,
      threadId,
      runId,
      nodeId: null,
      role: "assistant",
      text: id,
      attachments: [],
      streaming: false,
      createdAt: now,
      updatedAt: now,
      createdBy: "agent",
      creationSource: "provider",
    });
    const result = presentTuiThread({
      ...base,
      runs: [
        run("run:alias", "opus", "claude-opus-5-5[1m]"),
        run("run:same", "claude-sonnet-5-5", "claude-sonnet-5-5"),
        run("run:silent", "opus"),
      ],
      messages: [
        reply("alias", "run:alias"),
        reply("same", "run:same"),
        reply("silent", "run:silent"),
      ],
    } as never);

    const served = Object.fromEntries(
      result.messages.map((entry) => [
        entry.id as string,
        (entry as { servedModel?: string }).servedModel ?? null,
      ]),
    );
    expect(served).toEqual({ alias: "claude-opus-5-5", same: null, silent: null });
  });

  it("keeps the background work of a run a held queued message waits behind", () => {
    const base = projection();
    const run = (id: string, ordinal: number, fields: Record<string, unknown>) => ({
      id: RunId.make(id),
      threadId,
      ordinal,
      requestedAt: now,
      startedAt: fields.status === "queued" ? null : now,
      completedAt: fields.status === "queued" ? null : now,
      ...fields,
    });
    // "A" was held; "B" passed it and finished, and "A" moved up behind it.
    const result = presentTuiThread({
      ...base,
      runs: [
        run("run-a", 3, {
          status: "queued",
          queueHeld: true,
          queuePosition: 1,
        }),
        run("run-b", 2, { status: "completed", queuePosition: null }),
      ],
      providerThreads: [
        {
          id: "pt-1",
          pendingBackgroundTasks: [{ taskId: "bg-1", description: "dev server" }],
        },
      ],
    } as never);

    expect((result as TuiThreadExtras).pendingBackgroundTasks).toEqual([
      { taskId: "bg-1", description: "dev server" },
    ]);
  });

  it("shows the turn that ran as the latest after a message queued behind it was cancelled", () => {
    const run = (id: string, ordinal: number, fields: Record<string, unknown>) => ({
      id: RunId.make(id),
      threadId,
      ordinal,
      requestedAt: now,
      completedAt: now,
      queuePosition: null,
      ...fields,
    });
    const result = presentTuiThread({
      ...projection(),
      runs: [
        run("run-ran", 1, { status: "failed", startedAt: now }),
        run("run-cancelled", 2, { status: "cancelled", startedAt: null }),
      ],
    } as never);

    expect(result.latestTurn).toMatchObject({ turnId: "run-ran", state: "error" });
  });

  it("leaves out what the runs of an earlier rewind said and planned", () => {
    const run = (id: string, ordinal: number, status: string) => ({
      id: RunId.make(id),
      threadId,
      ordinal,
      status,
      requestedAt: now,
      startedAt: now,
      completedAt: now,
      queuePosition: null,
    });
    const message = (runId: string | null) => ({
      id: `m-${runId}`,
      threadId,
      runId: runId === null ? null : RunId.make(runId),
      nodeId: null,
      role: "user",
      text: "Go",
      attachments: [],
      streaming: false,
      createdAt: now,
      updatedAt: now,
      createdBy: "user",
      creationSource: "web",
    });
    const plan = (runId: string) => ({
      id: `plan-${runId}`,
      kind: "proposed_plan",
      runId: RunId.make(runId),
      markdown: "# Plan",
      status: "active",
    });
    const result = presentTuiThread({
      ...projection(),
      runs: [run("kept", 1, "completed"), run("rewound", 2, "rolled_back")],
      messages: [message(null), message("kept"), message("rewound")],
      plans: [plan("kept"), plan("rewound")],
    } as never);

    expect(result.messages.map((entry) => entry.id as string)).toEqual(["m-null", "m-kept"]);
    expect(result.proposedPlans.map((entry) => entry.id as string)).toEqual(["plan-kept"]);
  });

  it("offers to skip the compaction on a queued message only while the active run is a bare /compact", () => {
    const base = projection();
    const run = (id: string, fields: Record<string, unknown>) => ({
      id: RunId.make(id),
      threadId,
      ordinal: id === "run-active" ? 1 : 2,
      requestedAt: now,
      startedAt: fields.status === "queued" ? null : now,
      completedAt: null,
      userMessageId: `m-${id}`,
      queuePosition: null,
      ...fields,
    });
    const message = (id: string, runId: string, text: string) => ({
      id,
      threadId,
      runId: RunId.make(runId),
      nodeId: null,
      role: "user",
      text,
      attachments: [],
      streaming: false,
      createdAt: now,
      updatedAt: now,
      createdBy: "user",
      creationSource: "web",
    });
    const queuedOf = (activeText: string) =>
      presentTuiThread({
        ...base,
        runs: [
          run("run-active", { status: "running" }),
          run("run-q", { status: "queued", queuePosition: 1 }),
        ],
        messages: [
          message("m-run-active", "run-active", activeText),
          message("m-run-q", "run-q", "a"),
        ],
      } as never).messages.find((entry) => (entry.id as string) === "m-run-q") as
        | { queued?: TuiQueuedMessage }
        | undefined;

    expect(queuedOf("/compact")?.queued?.compacting).toBe(true);
    expect(queuedOf("/compact keep the tests")?.queued?.compacting).toBeUndefined();
    expect(queuedOf("fix the bug")?.queued?.compacting).toBeUndefined();
  });

  it("names a queued message's mode only while its thread is in another", () => {
    const base = projection();
    const modeOf = (inThread: string, sentIn?: string) => {
      const { messages } = presentTuiThread({
        ...base,
        thread: { ...base.thread, interactionMode: inThread },
        runs: [
          {
            id: RunId.make("run-q"),
            threadId,
            ordinal: 1,
            requestedAt: now,
            startedAt: null,
            completedAt: null,
            status: "queued",
            queuePosition: 1,
            ...(sentIn ? { interactionMode: sentIn } : {}),
          },
        ],
        messages: [
          {
            id: "m-q",
            threadId,
            runId: RunId.make("run-q"),
            nodeId: null,
            role: "user",
            text: "a",
            attachments: [],
            streaming: false,
            createdAt: now,
            updatedAt: now,
            createdBy: "user",
            creationSource: "web",
          },
        ],
      } as never);
      return (messages[0] as { queued?: TuiQueuedMessage }).queued?.mode;
    };

    expect(modeOf("default", "plan")).toBe("plan");
    expect(modeOf("plan", "default")).toBe("default");
    expect(modeOf("plan", "plan")).toBeUndefined();
    // Queued before messages named their mode.
    expect(modeOf("plan")).toBeUndefined();
  });

  it("starts a session at the message whose run started fresh, or that waits to", () => {
    const base = projection();
    const run = (id: string, fields: object) => ({
      id: RunId.make(id),
      threadId,
      userMessageId: `m-${id}`,
      ordinal: 2,
      requestedAt: now,
      startedAt: null,
      completedAt: null,
      status: "completed",
      ...fields,
    });
    const message = (id: string, runId: string, fields: object = {}) => ({
      id,
      threadId,
      runId: RunId.make(runId),
      role: "user",
      createdBy: "user",
      text: "Go on",
      attachments: [],
      streaming: false,
      createdAt: now,
      updatedAt: now,
      ...fields,
    });
    const { messages } = presentTuiThread({
      ...base,
      runs: [
        run("fresh", { freshSession: true }),
        // Asked for one, and the MC started none: nothing came before it.
        run("first", {}),
        run("waiting", { status: "queued", queuePosition: 1 }),
      ],
      messages: [
        message("m-fresh", "fresh", { freshSession: true }),
        message("m-steer", "fresh"),
        message("m-first", "first", { freshSession: true }),
        message("m-waiting", "waiting", { freshSession: true }),
      ],
    } as never);

    expect(
      messages
        .filter((entry) => (entry as { startsSession?: true }).startsSession)
        .map((m) => m.id),
    ).toEqual(["m-fresh", "m-waiting"] as never);
  });

  it("says the queue is held only while a held run waits in it", () => {
    const base = projection();
    const queued = (queueHeld: boolean) => ({
      id: RunId.make("run-q"),
      threadId,
      ordinal: 2,
      requestedAt: now,
      startedAt: null,
      completedAt: null,
      status: "queued",
      queuePosition: 1,
      queueHeld,
    });
    const held = presentTuiThread({ ...base, runs: [queued(true)] } as never);
    const flowing = presentTuiThread({
      ...base,
      runs: [queued(false)],
    } as never);

    expect((held as TuiThreadExtras).queueHeld).toBe(true);
    expect((flowing as TuiThreadExtras).queueHeld).toBeUndefined();
  });

  it("says a run is stopping only while its Stop waits, and when the agent left it unanswered", () => {
    const base = projection();
    const stopOf = (status: string, unresponsiveAt?: string) =>
      (
        presentTuiThread({
          ...base,
          runs: [
            {
              id: RunId.make("run-1"),
              threadId,
              ordinal: 1,
              requestedAt: now,
              startedAt: now,
              completedAt: null,
              status,
              queuePosition: null,
            },
          ],
          turnItems: [
            {
              ...base.turnItems[0]!,
              id: TurnItemId.make("turn-item:run:run-1:signal:interrupt-request"),
              runId: RunId.make("run-1"),
              type: "run_interrupt_request",
              message: "Interrupt requested",
              stoppedBy: "user",
              ...(unresponsiveAt === undefined ? {} : { unresponsiveAt }),
            },
          ],
        } as never) as TuiThreadExtras
      ).runStop;

    expect(stopOf("running")).toEqual({ runId: "run-1", unresponsive: false });
    expect(stopOf("running", "2026-08-11T10:00:15.000Z")).toEqual({
      runId: "run-1",
      unresponsive: true,
    });
    expect(stopOf("interrupted", "2026-08-11T10:00:15.000Z")).toBeUndefined();
  });

  it("says an agent stopped the latest run, unless the user forced it or stopped it", () => {
    const base = projection();
    const signal = (kind: string, fields: object) => ({
      ...base.turnItems[0]!,
      id: TurnItemId.make(`turn-item:run:run-1:signal:${kind}`),
      runId: RunId.make("run-1"),
      type: `run_interrupt_${kind}`,
      ...fields,
    });
    const stopOf = (by: string | null, reason: string, message: string | null) => {
      const run = { id: RunId.make("run-1"), threadId, ordinal: 1, status: "interrupted" };
      const times = { requestedAt: now, startedAt: now, completedAt: now, queuePosition: null };
      const turnItems = [
        ...(by === null ? [] : [signal("request", { message: reason, stoppedBy: by })]),
        ...(message === null ? [] : [signal("result", { message })]),
      ];
      const thread = presentTuiThread({
        ...base,
        runs: [{ ...run, ...times }],
        turnItems,
      } as never);
      const { stoppedBy, stopReason } = thread.latestTurn as Partial<OtherStop>;
      return [stoppedBy, stopReason];
    };
    const unsaid = "Interrupt requested";
    expect(stopOf("agent", "super\nseded", "Stopped by an agent: super\nseded")).toEqual([
      "agent",
      "super seded",
    ]);
    expect(stopOf("agent", unsaid, "Stopped by an agent")).toEqual(["agent", undefined]);
    expect(stopOf("agent", unsaid, "Force stopped by user")).toEqual([undefined, undefined]);
    expect(stopOf("user", unsaid, "Stopped by user")).toEqual([undefined, undefined]);
    // Nobody asked: the provider stopped by itself, in its own words when it gave any.
    expect(stopOf(null, "", "Stopped by the provider")).toEqual(["provider", undefined]);
    expect(stopOf(null, "", "Turn limit\nreached")).toEqual(["provider", "Turn limit reached"]);
    // The request may only be out of what is loaded; and one that never says stays as it was.
    for (const said of [
      "Stopped by user; the agent did not acknowledge cancellation before the interrupt timeout",
      "Force stopped by user",
      "Stopped by an agent: superseded",
      "Run interrupted before provider start",
      null,
    ]) {
      expect(stopOf(null, "", said)).toEqual([undefined, undefined]);
    }
  });

  it("waits for the subagents at the end of the running turn, not for ones it works beside", () => {
    const run = (status: string) => ({ id: "run-1", status });
    const agent = (id: string, status = "running", runId = "run-1") => ({
      type: "subagent",
      subagentId: id,
      status,
      runId,
    });
    const command = { type: "command_execution", status: "running", runId: "run-1" };
    const awaited = (turnItems: object[], status = "running", subagents: object[] = []) =>
      awaitedSubagentsOf({ runs: [run(status)], turnItems, subagents } as never);

    expect(awaited([command, agent("a"), agent("b", "completed"), agent("c", "waiting")])).toBe(2);
    expect(awaited([agent("a"), command])).toBe(0);
    expect(awaited([agent("a", "completed")])).toBe(0);
    expect(awaited([agent("a")], "completed")).toBe(0);
    expect(awaited([agent("old", "running", "run-0")])).toBe(0);
    const wake = (completionWake: string) => [{ id: "a", completionWake }];
    expect(awaited([agent("a")], "running", wake("always"))).toBe(0);
    expect(awaited([agent("a")], "running", wake("settled_only"))).toBe(1);
  });

  it("lists a worker once, and keeps the ids of the other tasks it was given", () => {
    const task = (id: string, childThreadId: string | null, status = "completed") => ({
      id,
      childThreadId,
      status,
      origin: "app_owned",
      driver: "codex",
      providerInstanceId: "codex",
      title: id,
      prompt: "",
      model: null,
      result: null,
      startedAt: null,
      completedAt: null,
      updatedAt: now,
    });
    const subagents = [
      task("first", "w"),
      task("other", "v"),
      task("second", "w"),
      task("follow-up", "w", "running"),
      task("own-1", null),
      task("own-2", null),
    ];
    const shown = presentTuiThread({ ...projection(), subagents } as never) as TuiThreadExtras;
    expect(shown.subagents!.map(({ id, otherTaskIds }) => [id, otherTaskIds])).toEqual([
      ["other", undefined],
      ["follow-up", ["first", "second"]],
      ["own-1", undefined],
      ["own-2", undefined],
    ]);
  });

  describe("a notice's actions", () => {
    const stopNotice = (runStatus: string, title: string | null = null) => {
      const base = projection();
      const run = {
        id: RunId.make("run-1"),
        threadId,
        ordinal: 1,
        requestedAt: now,
        startedAt: now,
        completedAt: null,
        status: runStatus,
        queuePosition: null,
      };
      const item = {
        ...base.turnItems[0]!,
        id: TurnItemId.make("item-notice"),
        type: "system_notice",
        message: "The agent is repeating itself.",
        title,
        pluginId: "loop-guard",
        actions: ["interrupt"],
      } as unknown as OrchestrationV2ThreadProjection["turnItems"][number];
      const projected = {
        ...base,
        runs: [run],
        turnItems: [item],
        visibleTurnItems: [
          {
            position: 0,
            visibility: "local",
            sourceThreadId: threadId,
            sourceItemId: item.id,
            item,
          },
        ],
      } as unknown as OrchestrationV2ThreadProjection;
      return presentTuiThread(projected).activities[0]?.payload as {
        detail?: string;
      };
    };

    it("names the key that stops the turn while the notice's run works", () => {
      expect(stopNotice("running").detail).toBe("Esc stops this turn");
      expect(stopNotice("running", "Loop").detail).toBe(
        "Esc stops this turn · The agent is repeating itself.",
      );
    });

    it("offers nothing once the notice's run has ended", () => {
      expect(stopNotice("completed").detail).toBeUndefined();
      expect(stopNotice("interrupted", "Loop").detail).toBe("The agent is repeating itself.");
    });

    describe("a refused host's Allow", () => {
      const refusals = (...notices: Array<{ id: string; host: string; allowed?: true }>) => {
        const base = projection();
        const turnItems = notices.map(
          (notice) =>
            ({
              ...base.turnItems[0]!,
              id: TurnItemId.make(notice.id),
              type: "system_notice",
              message: `The agent sandbox refused ${notice.host}`,
              sandboxHost: notice.host,
              actions: notice.allowed ? [] : ["allowHost"],
              ...(notice.allowed ? { allowed: true } : {}),
            }) as unknown as OrchestrationV2ThreadProjection["turnItems"][number],
        );
        const projected = {
          ...base,
          runs: [],
          turnItems,
          visibleTurnItems: turnItems.map((item, position) => ({
            position,
            visibility: "local",
            sourceThreadId: threadId,
            sourceItemId: item.id,
            item,
          })),
        } as unknown as OrchestrationV2ThreadProjection;
        const thread = presentTuiThread(projected);
        return {
          allowable: (thread as { allowableHost?: unknown }).allowableHost,
          details: thread.activities.map((a) => (a.payload as { detail?: string }).detail),
        };
      };

      it("offers the latest refusal and names the key on that notice only", () => {
        const shown = refusals({ id: "a", host: "a.test" }, { id: "b", host: "b.test" });
        expect(shown.allowable).toEqual({ itemId: "b", host: "b.test" });
        expect(shown.details).toEqual([undefined, "^X w allows it"]);
      });

      it("offers nothing once the MC marks the host allowed", () => {
        const shown = refusals({ id: "a", host: "a.test", allowed: true });
        expect(shown.allowable).toBeUndefined();
        expect(shown.details).toEqual([undefined]);
      });
    });
  });
});

describe("compactsRun", () => {
  const run = { userMessageId: "m" };
  const compacts = (text: string, attachments: unknown[] = []) =>
    compactsRun(run, [{ id: "m", text, attachments }]);

  it("is true only for a bare /compact, however spaced or cased", () => {
    expect(compacts("/compact")).toBe(true);
    expect(compacts("  /COMPACT \n")).toBe(true);
  });

  it("is false when instructions or an attachment make it a message the provider reads", () => {
    expect(compacts("/compact keep the tests")).toBe(false);
    expect(compacts("/compact", [{ id: "a" }])).toBe(false);
    expect(compacts("/logout")).toBe(false);
  });

  it("is false without a run or before its message is read", () => {
    expect(compactsRun(undefined, [{ id: "m", text: "/compact" }])).toBe(false);
    expect(compactsRun(run, [])).toBe(false);
  });
});

describe("a run that has not started working", () => {
  it.each(["preparing", "queued", "starting"] as const)("says it is %s", (status) => {
    const presented = presentTuiShell({
      schemaVersion: 2,
      snapshotSequence: 1,
      projects: [project],
      threads: [shell({ latestRunId: RunId.make("run-1"), status })],
      archivedThreads: [],
    } as never).threads[0];
    expect(presented?.session?.status).toBe("starting");
    expect(presented?.startingAs).toBe(status);
  });
});

describe("waitsOnBackground", () => {
  const task = (taskId: string, awaited = true) => ({
    taskId,
    taskType: "dynamic_tool",
    ...(awaited ? { awaited: true as const } : {}),
  });
  const row = (over: Record<string, unknown>) =>
    ({
      status: "running",
      lastErrorClass: null,
      pendingBackgroundTasks: [],
      runningBackgroundTasks: [],
      ...over,
    }) as never;

  it("reads Waiting when only awaited work is left", () => {
    const wait = task("wait");
    expect(
      waitsOnBackground(row({ pendingBackgroundTasks: [wait], runningBackgroundTasks: [wait] })),
    ).toBe(true);
  });

  it("reads Waiting while a command that is not awaited runs too, as the desktop does", () => {
    const wait = task("wait");
    const command = { taskId: "cmd", taskType: "command_execution" };
    expect(
      waitsOnBackground(
        row({
          pendingBackgroundTasks: [wait],
          runningBackgroundTasks: [wait, command],
        }),
      ),
    ).toBe(true);
  });

  it("is false with no pending work, and for a usage limit", () => {
    expect(waitsOnBackground(row({}))).toBe(false);
    expect(
      waitsOnBackground(
        row({
          status: "failed",
          lastErrorClass: "usage_limit",
          pendingBackgroundTasks: [task("wait")],
        }),
      ),
    ).toBe(false);
  });

  it("gives the sidebar's thread its waiting and its goal's end from what the MC sends", () => {
    const shown = (over: Partial<OrchestrationV2ThreadShell>) =>
      presentTuiShell({
        schemaVersion: 1,
        snapshotSequence: 1,
        projects: [project],
        threads: [shell(over)],
        archivedThreads: [],
      }).threads[0];
    const waiting = { pendingBackgroundTasks: [task("wait")] };
    expect(shown(waiting)?.waitingOnBackground).toBe(true);
    expect(shown({})).not.toHaveProperty("waitingOnBackground");
    expect(shown({ goalStatus: "blocked" })?.goalStatus).toBe("blocked");
    expect(shown({})).not.toHaveProperty("goalStatus");
    // An older MC says neither what woke the thread nor that a title could not be made.
    const said = { latestRunWokenBy: "monitor", titleFailed: { requestId: "r1" as never } };
    expect(shown(said)).toMatchObject(said);
    for (const field of Object.keys(said)) expect(shown({})).not.toHaveProperty(field);
    expect(
      shown({ ...waiting, status: "failed", lastErrorClass: "usage_limit" }),
    ).not.toHaveProperty("waitingOnBackground");
  });
});

describe("a question's activity", () => {
  it("says how its request ended, whatever its item's status", () => {
    const base = projection();
    const item = {
      ...base.turnItems[0]!,
      id: TurnItemId.make("item-question"),
      type: "user_input_request",
      requestId: "request-1",
      questions: [],
      status: "completed",
    };
    const detail = presentTuiThread({
      ...base,
      runtimeRequests: [{ id: "request-1", status: "cancelled", createdAt: now }],
      turnItems: [item],
      visibleTurnItems: [{ ...base.visibleTurnItems[0]!, item }],
    } as never);
    expect(detail.activities.map((entry) => [entry.kind, entry.payload])).toEqual([
      ["user-input.resolved", expect.objectContaining({ requestStatus: "cancelled" })],
    ]);
  });
});

describe("side chats", () => {
  const ask = (id: string, kind: string) => ({ id, kind, createdAt: now });
  const chat = (id: string, ...asks: ReadonlyArray<ReturnType<typeof ask>>) => ({
    threadId: ThreadId.make(id),
    title: `About ${id}`,
    createdAt: now,
    pendingRuntimeRequests: asks,
  });
  const rows = (...sideChats: ReadonlyArray<ReturnType<typeof chat>>) =>
    withWhatIsAsked(
      presentTuiShell({
        snapshotSequence: 1,
        projects: [project],
        threads: [shell({ sideChats } as never)],
        archivedThreads: [],
      } as never).threads,
    );

  it("are rows of their own, though the MC only names them on their thread's", () => {
    const [thread, quiet, asking] = rows(chat("a"), chat("b", ask("q", "user_input")));
    expect([thread!.id, quiet!.id, asking!.id] as string[]).toEqual(["thread-1", "a", "b"]);
    expect([quiet!, asking!].map(isSideChat)).toEqual([true, true]);
    expect([thread!, quiet!, asking!].filter(isOwnThread)).toEqual([thread!]);
    expect(asking).toMatchObject({ hasPendingUserInput: true, openRequests: [{ kind: "input" }] });
  });

  it("say on their thread's row what they ask, an approval first, and leave it as it is itself", () => {
    const [thread] = rows(
      chat("a", ask("q", "user_input")),
      chat("b", ask("r", "command_execution")),
    );
    expect(thread).toMatchObject({
      sideChatRequest: { threadId: "b", kind: "approval" },
      hasPendingApprovals: false,
      hasPendingUserInput: false,
    });
    expect(thread!.openRequests).toBeUndefined();
  });

  const run = (ordinal: number, status: string, over = {}) => ({
    id: `run-${ordinal}`,
    ordinal,
    status,
    startedAt: now,
    completedAt: now,
    requestedAt: now,
    ...over,
  });
  const read = (runs: ReadonlyArray<object>, over = {}) => {
    const base = projection();
    return presentTuiThread({
      ...base,
      thread: { ...base.thread, ...over },
      runs,
    } as never) as TuiThreadExtras;
  };

  it("count the runs that are their own, not the ones they were made with", () => {
    const side = {
      lineage: { parentThreadId: threadId, relationshipToParent: "fork", sideChat: true },
      forkedFrom: { type: "run", threadId, runId: "run-2" },
    };
    const made = [run(1, "completed"), run(2, "completed")];
    expect(read(made, side).ownRuns).toBe(0);
    expect(read([...made, run(3, "queued", { startedAt: null })], side).ownRuns).toBe(1);
    expect(read([run(1, "running")], { ...side, forkedFrom: null }).ownRuns).toBe(1);
    expect(read(made).ownRuns).toBeUndefined();
  });

  it("know a worktree that is still missing by the runs since the last one that started", () => {
    const waits = (ordinal: number, status: string) =>
      run(ordinal, status, { startedAt: null, workspacePreparation: { type: "worktree" } });
    expect(read([waits(1, "preparing")]).awaitsWorktree).toBe(true);
    expect(read([waits(1, "failed"), run(2, "completed")]).awaitsWorktree).toBeUndefined();
    expect(read([run(1, "completed"), waits(2, "failed")]).awaitsWorktree).toBe(true);
    expect(read([waits(1, "failed")], { worktreePath: "/t" }).awaitsWorktree).toBeUndefined();
  });
});
