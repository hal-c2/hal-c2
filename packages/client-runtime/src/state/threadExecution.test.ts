import {
  TurnItemId,
  NodeId,
  MessageId,
  RunId,
  ProviderDriverKind,
  ProviderInstanceId,
  ProviderSessionId,
  type OrchestrationV2ProviderSession,
  type OrchestrationV2RunStatus,
} from "@hal-c2/contracts";
import * as DateTime from "effect/DateTime";
import { describe, expect, it } from "bun:test";

import { v2Projection } from "./orchestrationV2TestFixtures.ts";
import {
  deriveLatestThreadRun,
  deriveThreadActivityRun,
  deriveThreadRuntime,
  latestUnheldRun,
  threadRuntimeHasInterruptibleRun,
} from "./threadExecution.ts";
import { threadRuntimeCanArchive, type ThreadRuntimeSummary } from "./models.ts";

const now = DateTime.makeUnsafe("2026-07-28T10:00:00.000Z");

function run(id: string, ordinal: number, status: OrchestrationV2RunStatus) {
  return {
    id: RunId.make(id),
    threadId: v2Projection.thread.id,
    ordinal,
    providerInstanceId: v2Projection.thread.providerInstanceId,
    modelSelection: v2Projection.thread.modelSelection,
    providerThreadId: null,
    userMessageId: MessageId.make(`message-${id}`),
    rootNodeId: null,
    activeAttemptId: null,
    status,
    requestedAt: now,
    startedAt: status === "queued" ? null : now,
    completedAt: null,
    checkpointId: null,
    contextHandoffId: null,
  };
}

describe("thread execution presentation", () => {
  it("derives the current root failure without inheriting errors from children or previous runs", () => {
    const failed = { ...run("limited", 1, "failed"), rootNodeId: NodeId.make("root") };
    const item = {
      id: TurnItemId.make("limit-error"),
      threadId: v2Projection.thread.id,
      runId: failed.id,
      nodeId: failed.rootNodeId,
      providerThreadId: null,
      providerTurnId: null,
      nativeItemRef: null,
      parentItemId: null,
      ordinal: 1,
      type: "error" as const,
      status: "failed" as const,
      title: "Usage limit reached",
      startedAt: now,
      completedAt: now,
      updatedAt: now,
      failure: {
        class: "usage_limit" as const,
        message: "Plan limit reached",
        code: "usageLimitExceeded",
        retryable: null,
      },
    };
    const projection = { ...v2Projection, runs: [failed], turnItems: [item] };
    expect(deriveThreadRuntime(projection)).toMatchObject({
      lastError: "Plan limit reached",
      lastErrorClass: "usage_limit",
    });
    expect(
      deriveThreadRuntime({
        ...projection,
        turnItems: [{ ...item, nodeId: NodeId.make("child") }],
      }),
    ).toMatchObject({ lastError: null, lastErrorClass: null });
    expect(
      deriveThreadRuntime({
        ...projection,
        runs: [{ ...failed, rootNodeId: NodeId.make("new-root") }],
      }),
    ).toMatchObject({ lastError: null, lastErrorClass: null });
    expect(
      deriveThreadRuntime({ ...projection, runs: [failed, run("new", 2, "running")] }),
    ).toMatchObject({ status: "running", lastError: null, lastErrorClass: null });

    // A switch to a provider whose session failed earlier leaves the run's limit standing.
    const otherInstance = ProviderInstanceId.make("codex-work");
    const crashed = {
      id: ProviderSessionId.make("session-crashed"),
      driver: ProviderDriverKind.make("codex"),
      providerInstanceId: v2Projection.thread.providerInstanceId,
      status: "error" as const,
      cwd: "/repo",
      model: null,
      capabilities: {} as OrchestrationV2ProviderSession["capabilities"],
      createdAt: now,
      updatedAt: now,
      lastError: "Session crashed",
    };
    expect(
      deriveThreadRuntime({
        ...projection,
        runs: [{ ...failed, providerInstanceId: otherInstance }],
        providerSessions: [crashed],
      }),
    ).toMatchObject({ lastError: "Plan limit reached", lastErrorClass: "usage_limit" });
    expect(deriveThreadRuntime({ ...projection, providerSessions: [crashed] })).toMatchObject({
      lastError: "Session crashed",
      lastErrorClass: null,
    });
  });

  it("keeps live activity attached to an executing run when a newer run is queued", () => {
    const runningRun = run("run-running", 1, "running");
    const queuedRun = run("run-queued", 2, "queued");
    const projection = { ...v2Projection, runs: [queuedRun, runningRun], updatedAt: now };

    expect(deriveLatestThreadRun(projection)?.runId).toBe(queuedRun.id);
    expect(deriveThreadActivityRun(projection)).toMatchObject({
      runId: runningRun.id,
      status: "running",
    });

    const runtime = deriveThreadRuntime(projection);
    expect(runtime).toMatchObject({
      status: "running",
      activeRunId: runningRun.id,
    });
    expect(threadRuntimeHasInterruptibleRun(runtime)).toBe(true);
  });

  it("passes over a held queued run that the latest run passed", () => {
    // A held message that a newer one passed is numbered above the run that passed it.
    const passed = run("run-passed", 2, "completed");
    const held = { ...run("run-held", 3, "queued"), queueHeld: true };
    const queued = run("run-queued", 3, "queued");
    const heldPassed = { ...v2Projection, runs: [held, passed], updatedAt: now };

    expect(latestUnheldRun(heldPassed)?.id).toBe(passed.id);
    expect(deriveLatestThreadRun(heldPassed)?.runId).toBe(passed.id);
    expect(deriveThreadActivityRun(heldPassed)?.runId).toBe(passed.id);
    // Cancelled while held, it never started and is still passed over.
    const cancelledHeld = { ...run("run-cancelled-held", 3, "cancelled"), queueHeld: true };
    expect(latestUnheldRun({ ...v2Projection, runs: [cancelledHeld, passed] })?.id).toBe(passed.id);
    // A queue that is not held was sent after the latest run, and is latest.
    expect(latestUnheldRun({ ...v2Projection, runs: [queued, passed] })?.id).toBe(queued.id);
    // Equal ordinals (legacy runs stored without one): the newest made wins.
    const older = run("run-older", 0, "completed");
    const newer = run("run-newer", 0, "completed");
    expect(latestUnheldRun({ ...v2Projection, runs: [older, newer] })?.id).toBe(newer.id);
  });

  it("passes over a run cancelled before it started, unless there is no other", () => {
    const limited = run("run-limited", 1, "failed");
    const cancelled = { ...run("run-cancelled", 2, "cancelled"), startedAt: null };
    const both = { ...v2Projection, runs: [limited, cancelled], updatedAt: now };

    expect(latestUnheldRun(both)?.id).toBe(limited.id);
    expect(deriveLatestThreadRun(both)).toMatchObject({ runId: limited.id, status: "failed" });
    expect(deriveThreadActivityRun(both)?.runId).toBe(limited.id);
    // One cancelled while it worked is how the thread was left.
    const stopped = run("run-stopped", 2, "cancelled");
    expect(latestUnheldRun({ ...v2Projection, runs: [limited, stopped] })?.id).toBe(stopped.id);
    expect(latestUnheldRun({ ...v2Projection, runs: [cancelled] })?.id).toBe(cancelled.id);
  });

  it("does not expose a queued-only run as interruptible", () => {
    const queuedRun = run("run-queued", 1, "queued");
    const projection = { ...v2Projection, runs: [queuedRun], updatedAt: now };

    expect(deriveThreadActivityRun(projection)).toMatchObject({
      runId: queuedRun.id,
      status: "queued",
    });

    const runtime = deriveThreadRuntime(projection);
    expect(runtime).toMatchObject({
      status: "queued",
      activeRunId: null,
    });
    expect(threadRuntimeHasInterruptibleRun(runtime)).toBe(false);
  });

  it("keeps checkpoint-wait activity visible without exposing a non-functional interrupt", () => {
    const waitingRun = run("run-waiting", 1, "waiting");
    const projection = { ...v2Projection, runs: [waitingRun], updatedAt: now };

    expect(deriveThreadActivityRun(projection)).toMatchObject({
      runId: waitingRun.id,
      status: "waiting",
    });

    const runtime = deriveThreadRuntime(projection);
    expect(runtime).toMatchObject({
      status: "waiting",
      activeRunId: null,
    });
    expect(threadRuntimeHasInterruptibleRun(runtime)).toBe(false);
  });

  it("does not expose a stale active run after the runtime parks at idle", () => {
    const runtime = {
      status: "idle" as const,
      activeRunId: RunId.make("run-stale"),
      providerInstanceId: v2Projection.thread.providerInstanceId,
      providerName: null,
      lastError: null,
      updatedAt: DateTime.formatIso(now),
    };

    expect(threadRuntimeHasInterruptibleRun(runtime)).toBe(false);
  });

  it.each(["preparing", "starting"] as const)("keeps an active %s run interruptible", (status) => {
    const runtime = {
      status,
      activeRunId: RunId.make(`run-${status}`),
      providerInstanceId: v2Projection.thread.providerInstanceId,
      providerName: null,
      lastError: null,
      updatedAt: DateTime.formatIso(now),
    };

    expect(threadRuntimeHasInterruptibleRun(runtime)).toBe(true);
  });
});

describe("threadRuntimeCanArchive", () => {
  const runtime = (
    status: ThreadRuntimeSummary["status"],
    activeRunId: ThreadRuntimeSummary["activeRunId"],
  ): ThreadRuntimeSummary => ({
    status,
    activeRunId,
    providerInstanceId: v2Projection.thread.providerInstanceId,
    providerName: null,
    lastError: null,
    updatedAt: DateTime.formatIso(now),
  });

  it.each(["preparing", "starting", "running"] as const)(
    "blocks archive while a provider is %s",
    (status) => {
      expect(threadRuntimeCanArchive(runtime(status, RunId.make(`run-${status}`)))).toBe(false);
    },
  );

  it("only blocks a queued runtime when a provider run remains attached", () => {
    expect(threadRuntimeCanArchive(runtime("queued", RunId.make("run-queued")))).toBe(false);
    expect(threadRuntimeCanArchive(runtime("queued", null))).toBe(true);
  });

  it("allows waiting and idle threads", () => {
    expect(threadRuntimeCanArchive(runtime("waiting", RunId.make("run-finished")))).toBe(true);
    expect(threadRuntimeCanArchive(runtime("idle", null))).toBe(true);
  });
});
