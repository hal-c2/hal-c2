// What the MC records of a thread's subagents, read for the rows that show them. The MC
// decides a subagent's state; nothing here works it out from times or messages.
import {
  isOrchestrationV2WorkActive,
  type OrchestrationV2Subagent,
  type OrchestrationV2SubagentWorkflow,
  type OrchestrationV2ThreadProjection,
  type OrchestrationV2TurnItem,
} from "@hal-c2/contracts";
import type { PendingBackgroundWorkTask } from "@hal-c2/shared/orchestrationV2PendingBackgroundWork";
import * as DateTime from "effect/DateTime";

import { subagentStateKey, subagentStateWord } from "./agentStates.ts";
import { printable, visibleControls } from "./controlCharacters.ts";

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

/** The other tasks the worker of `task` was given in its thread, which `onePerWorker` leaves out. */
export function otherTasksOf(
  task: Task,
  tasks: ReadonlyArray<Task>,
): { readonly otherTaskIds?: ReadonlyArray<string> } {
  const { id: own, childThreadId } = task;
  const others = tasks.filter((other) => other.childThreadId === childThreadId && other.id !== own);
  return childThreadId === null || others.length === 0
    ? {}
    : { otherTaskIds: others.map(({ id }) => id) };
}

type SubagentItem = Extract<OrchestrationV2TurnItem, { type: "subagent" }>;

/**
 * The projection with every subagent among its `subagents`. The MC keeps a record of the ones
 * it can open or stop; what a provider ran inside itself (Pi's) may have only its row, which
 * then says all there is to list.
 */
export function withSubagentsOfRows<
  T extends Pick<OrchestrationV2ThreadProjection, "subagents" | "turnItems" | "runs">,
>(projection: T): T {
  const recorded = new Set<string>(projection.subagents.map((agent) => agent.id));
  const rewound = new Set<string | null>(
    projection.runs.flatMap((run) => (run.status === "rolled_back" ? [run.id] : [])),
  );
  // One that has several rows is listed once, where it first came, as its latest row has it.
  const rows = new Map<string, SubagentItem>();
  for (const item of projection.turnItems)
    if (
      item.type === "subagent" &&
      item.origin === "provider_native" &&
      !recorded.has(item.subagentId) &&
      !rewound.has(item.runId)
    )
      rows.set(item.subagentId, item);
  if (rows.size === 0) return projection;
  const listed = [...rows.values()].map((row): OrchestrationV2Subagent => ({
    id: row.subagentId,
    threadId: row.threadId,
    runId: row.runId,
    parentNodeId: row.subagentId,
    origin: row.origin,
    createdBy: "agent",
    driver: row.driver,
    providerInstanceId: row.providerInstanceId,
    providerThreadId: row.providerThreadId,
    childThreadId: row.childThreadId,
    nativeTaskRef: null,
    prompt: row.prompt,
    title: row.title,
    model: null,
    status: row.status,
    ...(row.progress === undefined ? {} : { progress: row.progress }),
    result: row.result,
    startedAt: row.startedAt,
    completedAt: row.completedAt,
    updatedAt: row.updatedAt,
  }));
  return { ...projection, subagents: [...projection.subagents, ...listed] };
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

/** The MC's result for a subagent that ended without one. */
const PLACEHOLDER = /^Child task ended with status\b/i;

/** The most of a report that is read: a preview is a few lines of its start. */
const PREVIEW_START = 2_000;

/** A code span, kept for what it holds, or an image or link, whose address may hold parentheses. */
const SPAN_OR_LINK =
  /`([^`\n]*)`|!\[\]\([^()\s]*\)|!?\[([^\]]+)\]\((?:\\.|[^\\()]|\((?:\\.|[^\\()])*\))*\)/g;

/**
 * What a subagent reported, for a preview: its words on one line, an image as its description
 * and a link as its label. Empty when it reported nothing of its own.
 */
export function subagentPreview(report: string | null | undefined): string {
  const start =
    report
      ?.trim()
      .slice(0, PREVIEW_START)
      .replace(/[\uD800-\uDBFF]$/, "") ?? "";
  if (PLACEHOLDER.test(start)) return "";
  const labels = (text: string) =>
    text.replace(SPAN_OR_LINK, (_, code?: string, label?: string) => code ?? label ?? "");
  // A linked image is a link in a link's label.
  const words = /\[!\[/.test(start) ? labels(labels(start)) : labels(start);
  return words
    .replace(/^[ \t]*[-*][ \t]+/gm, "")
    .replace(/\s+/g, " ")
    .trim();
}

/** What a stop asks for: the run of its own thread, or the one task of the provider's run. */
export type SubagentStop =
  | { readonly kind: "thread"; readonly threadId: string }
  | { readonly kind: "task"; readonly runId: string };

/**
 * How the user stops a subagent, or null when nothing stops it alone. Only Claude can end one
 * task of its run, so another provider's subagent ends with its turn.
 */
export function subagentStop(
  task: Pick<
    OrchestrationV2Subagent,
    "origin" | "driver" | "childThreadId" | "nativeTaskRef" | "runId"
  >,
): SubagentStop | null {
  if (task.origin === "app_owned") {
    return task.childThreadId === null ? null : { kind: "thread", threadId: task.childThreadId };
  }
  return task.driver === "claudeAgent" && task.nativeTaskRef !== null && task.runId !== null
    ? { kind: "task", runId: task.runId }
    : null;
}

type WorkflowAgent = OrchestrationV2SubagentWorkflow["agents"][number];

const memberEnded = (agent: WorkflowAgent) => agent.state !== "queued" && agent.state !== "running";

/** "Find 2/3 · Verify 0/2": how many of each phase's members have ended. */
export function phaseCounts(workflow: OrchestrationV2SubagentWorkflow): string {
  const count = (title: string, agents: ReadonlyArray<WorkflowAgent>) =>
    agents.length === 0 ? title : `${title} ${agents.filter(memberEnded).length}/${agents.length}`;
  if (workflow.phases.length === 0) {
    return workflow.agents.length === 0 ? "" : count("Members", workflow.agents);
  }
  return workflow.phases
    .toSorted((a, b) => a.index - b.index)
    .map((phase) =>
      count(
        phase.title,
        workflow.agents.filter((agent) => agent.phaseIndex === phase.index),
      ),
    )
    .join(" · ");
}

/** What a workflow's member says beside its status, as the workflow recorded it. */
export interface WorkflowMember {
  readonly phase: string | null;
  readonly effort: string | null;
  readonly speed: string | null;
  readonly toolCalls: number | null;
  readonly totalTokens: number | null;
  /** How long it waited for a slot, once it has started. */
  readonly waitedMs: number | null;
}

/** A workflow's members, listed by phase. They have no run of their own to stop. */
export function workflowMembers<
  T extends {
    readonly id: string;
    readonly driver: string;
    readonly updatedAt: string;
    readonly workflow?: OrchestrationV2SubagentWorkflow;
  },
>(owner: T) {
  const { workflow } = owner;
  if (!workflow) return [];
  const at = (epochMs: number | undefined) =>
    epochMs === undefined ? null : new Date(epochMs).toISOString();
  const phases = new Map(workflow.phases.map((phase) => [phase.index, phase.title]));
  return workflow.agents
    .toSorted(
      (a, b) => (a.phaseIndex ?? Infinity) - (b.phaseIndex ?? Infinity) || a.index - b.index,
    )
    .map((agent) => ({
      id: `${owner.id}:member:${agent.index}`,
      childThreadId: agent.childThreadId ?? null,
      title: agent.label,
      prompt: agent.label,
      driver: owner.driver,
      model: agent.model ?? null,
      status: agent.state === "queued" ? ("pending" as const) : agent.state,
      progress: null,
      result: null,
      startedAt: at(agent.startedAt),
      completedAt: at(agent.completedAt),
      updatedAt: at(agent.completedAt) ?? owner.updatedAt,
      stop: null,
      member: {
        phase:
          agent.phaseTitle ??
          (agent.phaseIndex === undefined ? null : (phases.get(agent.phaseIndex) ?? null)),
        effort: agent.effort ?? null,
        speed: agent.speed ?? null,
        toolCalls: agent.toolCalls ?? null,
        totalTokens: agent.totalTokens ?? null,
        waitedMs:
          agent.state === "queued" || agent.startedAt === undefined || agent.queuedAt === undefined
            ? null
            : Math.max(0, agent.startedAt - agent.queuedAt),
      } satisfies WorkflowMember,
    }));
}

/**
 * Background work, with the listed subagent it is when it is one. Any other has what the call
 * that launched it says, once that call is loaded: when it began, the command it runs, whether
 * that has printed anything (`getCommandOutput`), and the listed subagent that started it.
 */
export type TuiBackgroundTask = PendingBackgroundWorkTask & {
  readonly subagentId?: string;
  readonly launchId?: string;
  readonly startedAt?: string;
  readonly command?: string;
  readonly printed?: true;
  readonly startedBy?: string;
};

/** Whether background work goes by this turn item, or by the provider's id for it. */
export const isLaunchOf = (
  taskId: string,
  item: { readonly id?: unknown; readonly nativeItemRef?: unknown },
): boolean =>
  item.id === taskId ||
  (item.nativeItemRef as { readonly nativeId?: unknown } | null | undefined)?.nativeId === taskId;

/** The whole command a call runs; a monitor has it in its input. */
function launchedCommand(item: OrchestrationV2TurnItem): string | null {
  const input = "input" in item ? item.input : null;
  const command =
    item.type === "dynamic_tool"
      ? (input as { readonly command?: unknown } | null)?.command
      : input;
  return typeof command === "string" && command.trim() !== "" ? visibleControls(command) : null;
}

/** Finds what is behind each background task, by the turn item or the provider's id it runs as. */
export function namedBackgroundTasks(
  tasks: ReadonlyArray<PendingBackgroundWorkTask>,
  projection: {
    readonly subagents: ReadonlyArray<OrchestrationV2Subagent>;
    readonly turnItems: ReadonlyArray<OrchestrationV2TurnItem>;
  },
): ReadonlyArray<TuiBackgroundTask> {
  if (tasks.length === 0) return tasks;
  const listed = onePerWorker(projection.subagents);
  const shownAs = (known: OrchestrationV2Subagent | undefined) =>
    known &&
    listed.find(
      (agent) =>
        agent.id === known.id ||
        (agent.childThreadId !== null && agent.childThreadId === known.childThreadId),
    );
  // The MC gives what a subagent left running the subagent's row as its parent.
  const starterOf = ({ parentItemId }: OrchestrationV2TurnItem) => {
    const card = parentItemId && projection.turnItems.findLast((item) => item.id === parentItemId);
    return card && card.type === "subagent"
      ? shownAs(projection.subagents.find((agent) => agent.id === card.subagentId))
      : undefined;
  };
  return tasks.map((raw) => {
    const task =
      raw.description === undefined ? raw : { ...raw, description: printable(raw.description) };
    const row = projection.turnItems.findLast((item) => isLaunchOf(task.taskId, item));
    const known = projection.subagents.find(
      (agent) =>
        (row?.type === "subagent" && row.subagentId === agent.id) ||
        agent.nativeTaskRef?.nativeId === task.taskId,
    );
    const shown = shownAs(known);
    if (shown) return { ...task, subagentId: shown.id };
    if (!row || row.type === "subagent") return task;
    const command = launchedCommand(row);
    const starter = starterOf(row);
    return {
      ...task,
      launchId: row.id,
      ...(row.startedAt ? { startedAt: DateTime.formatIso(row.startedAt) } : {}),
      ...(command === null ? {} : { command }),
      ...(row.type === "command_execution" && (row.outputSize ?? 0) > 0 ? { printed: true } : {}),
      ...(starter ? { startedBy: starter.id } : {}),
    };
  });
}

/** The subagents `tasks` wait on, each once, or null when anything else is waited on too. */
export function awaitedWorkers<T extends { readonly id: string }>(
  tasks: ReadonlyArray<TuiBackgroundTask>,
  subagents: ReadonlyArray<T>,
): ReadonlyArray<T> | null {
  const ids = new Set(tasks.map((task) => task.subagentId));
  const workers = subagents.filter((agent) => ids.has(agent.id));
  return workers.length > 0 && workers.length === ids.size ? workers : null;
}
