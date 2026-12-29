import {
  isOrchestrationV2WorkActive,
  type OrchestrationV2ProviderThread,
  type OrchestrationV2Run,
  type OrchestrationV2ThreadProjection,
  type OrchestrationV2TurnItem,
} from "@hal-c2/contracts";
import * as DateTime from "effect/DateTime";

const ACTIVE_RUNS = new Set<OrchestrationV2Run["status"]>([
  "queued",
  "preparing",
  "starting",
  "running",
  "waiting",
]);

/**
 * What the MC says ended while the client's copy of the thread (`held`) still shows it
 * running: a Stop asks the MC for the thread, and the copy takes these from the answer.
 * Only an end is taken. The answer may be older than what the thread's stream delivered
 * since, so nothing in it can start, change or remove work the copy shows running, and a
 * provider thread's background work counts only from a copy at least as new as the held one.
 */
export function endedOnMc(
  held: OrchestrationV2ThreadProjection,
  mc: OrchestrationV2ThreadProjection,
): {
  readonly runs: ReadonlyArray<OrchestrationV2Run>;
  readonly turnItems: ReadonlyArray<OrchestrationV2TurnItem>;
  readonly providerThreads: ReadonlyArray<OrchestrationV2ProviderThread>;
} {
  const runs = new Map(mc.runs.map((run) => [run.id, run]));
  const items = new Map(mc.turnItems.map((item) => [item.id, item]));
  const providerThreads = new Map(mc.providerThreads.map((thread) => [thread.id, thread]));
  return {
    runs: held.runs.flatMap((run) => {
      const theirs = ACTIVE_RUNS.has(run.status) ? runs.get(run.id) : undefined;
      return theirs !== undefined && !ACTIVE_RUNS.has(theirs.status) ? [theirs] : [];
    }),
    turnItems: held.turnItems.flatMap((item) => {
      const theirs = isOrchestrationV2WorkActive(item.status) ? items.get(item.id) : undefined;
      return theirs !== undefined && !isOrchestrationV2WorkActive(theirs.status) ? [theirs] : [];
    }),
    providerThreads: held.providerThreads.flatMap((thread) => {
      const theirs = providerThreads.get(thread.id);
      if (theirs === undefined || DateTime.isLessThan(theirs.updatedAt, thread.updatedAt)) {
        return [];
      }
      const still = new Set((theirs.pendingBackgroundTasks ?? []).map((task) => task.taskId));
      const pending = thread.pendingBackgroundTasks ?? [];
      const kept = pending.filter((task) => still.has(task.taskId));
      return kept.length < pending.length ? [{ ...thread, pendingBackgroundTasks: kept }] : [];
    }),
  };
}
