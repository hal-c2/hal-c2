// What the MC records of a thread's subagents, read for the rows that show them. The MC
// decides a subagent's state; nothing here works it out from times or messages.
import {
  isOrchestrationV2WorkActive,
  type OrchestrationV2Subagent,
  type OrchestrationV2TurnItem,
} from "@hal-c2/contracts";

import { subagentStateKey, subagentStateWord } from "./agentStates.ts";

type Task = Pick<OrchestrationV2Subagent, "id" | "childThreadId" | "status">;
type NotificationItem = Extract<OrchestrationV2TurnItem, { type: "notification" }>;

/**
 * The tasks with each worker listed once. A follow-up to a worker that ended is a task of its
 * own in the same thread, so the worker is the task at work, else the last one recorded.
 */
export function onePerWorker<T extends Task>(tasks: ReadonlyArray<T>): ReadonlyArray<T> {
  const current = new Map<string, T>();
  for (const task of tasks) {
    if (task.childThreadId === null) continue;
    const known = current.get(task.childThreadId);
    if (known && isOrchestrationV2WorkActive(known.status)) continue;
    current.set(task.childThreadId, task);
  }
  return tasks.filter(
    (task) => task.childThreadId === null || current.get(task.childThreadId) === task,
  );
}

/** When a subagent worked: `startedAt`, or since it was resumed, after the spans before that. */
export interface WorkedTimes {
  readonly status: OrchestrationV2Subagent["status"];
  readonly startedAt: string | null;
  readonly completedAt: string | null;
  readonly updatedAt: string;
  readonly resumedAt?: string | null;
  readonly workedSpans?: ReadonlyArray<{ readonly from: string | null; readonly to: string }>;
}

const ms = (iso: string | null | undefined) => (iso ? Date.parse(iso) : Number.NaN);

/**
 * How long a subagent has worked, without the time it sat ended before it was resumed. Null
 * for one still queued: it has not started, whatever time its record carries.
 */
export function workedMs(agent: WorkedTimes, nowMs: number): number | null {
  if (agent.status === "pending") return null;
  const from = ms(agent.resumedAt ?? agent.startedAt);
  const until = isOrchestrationV2WorkActive(agent.status)
    ? nowMs
    : ms(agent.completedAt ?? agent.updatedAt);
  if (!Number.isFinite(from) || !Number.isFinite(until)) return null;
  const before = (agent.workedSpans ?? []).reduce((sum, span) => {
    const worked = ms(span.to) - ms(span.from);
    return Number.isFinite(worked) ? sum + Math.max(0, worked) : sum;
  }, 0);
  return before + Math.max(0, until - from);
}

/**
 * The row of a notification that a task failed or was stopped, once its worker is at work
 * again: resumed in place, or continued with a task of its own. Null while the news stands.
 */
export function resumedNotification(
  item: NotificationItem,
  projection: {
    readonly subagents: ReadonlyArray<OrchestrationV2Subagent>;
    readonly turnItems: ReadonlyArray<OrchestrationV2TurnItem>;
  },
) {
  if (item.source.kind !== "delegated_task") return null;
  if (item.outcome !== "failed" && item.outcome !== "cancelled") return null;
  const { taskIds } = item.source;
  const told = projection.subagents.find((task) => taskIds.includes(task.id));
  const worker = item.workerThreadId ?? told?.childThreadId ?? null;
  const active = projection.subagents.find(
    (task) =>
      isOrchestrationV2WorkActive(task.status) &&
      (taskIds.includes(task.id) || (worker !== null && task.childThreadId === worker)),
  );
  if (!active) return null;
  // Its row in this thread says what it waits on, where the task only says that it waits.
  const row = projection.turnItems.findLast(
    (entry) => entry.type === "subagent" && entry.subagentId === active.id,
  );
  const state =
    row?.type === "subagent" && isOrchestrationV2WorkActive(row.status)
      ? subagentStateKey(row.status, row.waitingOn)
      : subagentStateKey(active.status);
  return {
    title: item.workerTitle?.trim() || active.title?.trim() || "Subagent",
    detail: active.progress ?? undefined,
    state,
    statusLabel: subagentStateWord(state),
    childThreadId: worker ?? active.childThreadId,
  };
}
