import {
  latestRootProviderFailure,
  threadErrorSummary,
} from "@hal-c2/shared/orchestrationV2ThreadError";
import type { OrchestrationV2ThreadProjection } from "@hal-c2/contracts";
import {
  derivePendingBackgroundWork,
  holdingBackgroundWork,
} from "@hal-c2/shared/orchestrationV2PendingBackgroundWork";
import * as DateTime from "effect/DateTime";

import {
  threadRuntimeIsActive,
  type ThreadRunSummary,
  type ThreadRuntimeSummary,
} from "./models.ts";

const ACTIVITY_RUN_STATUSES = new Set(["preparing", "starting", "running", "waiting"]);
const INTERRUPTIBLE_RUN_STATUSES = new Set(["preparing", "starting", "running"]);

function latestMatchingRun(
  projection: OrchestrationV2ThreadProjection,
  predicate: (run: OrchestrationV2ThreadProjection["runs"][number]) => boolean,
): OrchestrationV2ThreadProjection["runs"][number] | null {
  // `>=`: of equal ordinals (legacy runs stored without one) the newest made wins,
  // as the MC's pick does; `runs` are in the order they were made.
  return projection.runs.reduce<OrchestrationV2ThreadProjection["runs"][number] | null>(
    (latest, candidate) =>
      predicate(candidate) && (latest === null || candidate.ordinal >= latest.ordinal)
        ? candidate
        : latest,
    null,
  );
}

function summarizeThreadRun(
  projection: OrchestrationV2ThreadProjection,
  run: OrchestrationV2ThreadProjection["runs"][number],
): ThreadRunSummary {
  return {
    runId: run.id,
    status: run.status,
    requestedAt: DateTime.formatIso(run.requestedAt),
    startedAt: run.startedAt === null ? null : DateTime.formatIso(run.startedAt),
    completedAt: run.completedAt === null ? null : DateTime.formatIso(run.completedAt),
    assistantMessageId:
      projection.messages.findLast(
        (message) => message.runId === run.id && message.role === "assistant",
      )?.id ?? null,
    ...(run.cutOffBy === undefined ? {} : { cutOffBy: run.cutOffBy }),
    ...(run.sourcePlanRef === undefined ? {} : { sourcePlanRef: run.sourcePlanRef }),
  };
}

/**
 * The run with the highest ordinal, passing over runs that did none of the work: held for
 * the user and never started (still queued, or cancelled while held), since a run that
 * passed a held queue is numbered below the held run it passed, and any other cancelled
 * before it started, unless the thread has no other. Nor is a compaction the MC started for an
 * idle thread the thread's own work, unless it failed. As the MC's
 * `HalC2.Projection.Shell.latest_run/1`.
 */
export function latestUnheldRun(
  projection: OrchestrationV2ThreadProjection,
): OrchestrationV2ThreadProjection["runs"][number] | null {
  const unheld = (run: OrchestrationV2ThreadProjection["runs"][number]) =>
    !((run.status === "queued" || run.status === "cancelled") && run.queueHeld);
  const compactions = new Set(
    projection.messages.flatMap((message) => (message.idleCompaction ? [message.id] : [])),
  );
  const quiet = (run: OrchestrationV2ThreadProjection["runs"][number]) =>
    run.status !== "failed" && compactions.has(run.userMessageId);
  return (
    latestMatchingRun(
      projection,
      (run) =>
        unheld(run) && !quiet(run) && !(run.status === "cancelled" && run.startedAt === null),
    ) ?? latestMatchingRun(projection, unheld)
  );
}

/** The thread's latest run, as `latestUnheldRun`. */
export function deriveLatestThreadRun(
  projection: OrchestrationV2ThreadProjection,
): ThreadRunSummary | null {
  const run = latestUnheldRun(projection);
  return run === null ? null : summarizeThreadRun(projection, run);
}

/**
 * Returns the run that owns live provider work, falling back to the latest run
 * (`latestUnheldRun`) once the thread is idle. A newer queued run must not make an older executing
 * run look settled in clients that render per-run activity.
 */
export function deriveThreadActivityRun(
  projection: OrchestrationV2ThreadProjection,
): ThreadRunSummary | null {
  const run =
    latestMatchingRun(projection, (candidate) => ACTIVITY_RUN_STATUSES.has(candidate.status)) ??
    latestUnheldRun(projection);
  return run === null ? null : summarizeThreadRun(projection, run);
}

export function deriveThreadRuntime(
  projection: OrchestrationV2ThreadProjection,
): ThreadRuntimeSummary | null {
  const latestRun = deriveLatestThreadRun(projection);
  const latestRunProjection = latestUnheldRun(projection);
  const activityRun = deriveThreadActivityRun(projection);
  const providerSession = projection.providerSessions.findLast(
    (session) => session.providerInstanceId === projection.thread.providerInstanceId,
  );
  // The error is the latest run's: after a switch, the new provider's older session error must
  // not supersede it (a usage limit keeps its class), as in the MC's shell row.
  const errorInstanceId =
    latestRunProjection?.providerInstanceId ?? projection.thread.providerInstanceId;
  const errorSession = projection.providerSessions.findLast(
    (session) => session.providerInstanceId === errorInstanceId,
  );
  if (latestRun === null && projection.thread.activeProviderThreadId === null) return null;
  const activeRunId =
    latestMatchingRun(projection, (run) => INTERRUPTIBLE_RUN_STATUSES.has(run.status))?.id ?? null;
  // Only what holds the thread, as on its row in the thread list: a dev server left running
  // does not hide how the run ended.
  const hasPendingBackgroundTasks =
    holdingBackgroundWork(
      derivePendingBackgroundWork({
        latestRun: latestRunProjection,
        providerThreads: projection.providerThreads,
        turnItems: projection.turnItems,
        activeProviderThreadId: projection.thread.activeProviderThreadId,
        runs: projection.runs,
      }),
    ).length > 0;
  return {
    status: hasPendingBackgroundTasks ? "idle" : (activityRun?.status ?? "idle"),
    activeRunId,
    activityStartedAt:
      activityRun !== null && ACTIVITY_RUN_STATUSES.has(activityRun.status)
        ? (activityRun.startedAt ?? activityRun.requestedAt)
        : null,
    providerInstanceId: projection.thread.providerInstanceId,
    providerName: providerSession?.driver ?? null,
    ...threadErrorSummary(
      latestRootProviderFailure(latestRunProjection, projection.turnItems),
      errorSession?.lastError ?? null,
    ),
    updatedAt: DateTime.formatIso(projection.updatedAt),
  };
}

export function threadRuntimeHasInterruptibleRun(
  runtime: ThreadRuntimeSummary | null | undefined,
): boolean {
  return (
    threadRuntimeIsActive(runtime) &&
    runtime?.activeRunId !== null &&
    runtime?.activeRunId !== undefined
  );
}
