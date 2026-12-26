import type {
  OrchestrationV2PendingBackgroundTask,
  OrchestrationV2ProviderThread,
  OrchestrationV2Run,
  OrchestrationV2TurnItem,
} from "@hal-c2/contracts";
import { isOrchestrationV2WorkActive } from "@hal-c2/contracts";

const BACKGROUND_TURN_ITEM_TYPES = new Set<OrchestrationV2TurnItem["type"]>([
  "command_execution",
  "dynamic_tool",
  "subagent",
]);

/**
 * Run statuses that allow a pending-background roster to surface.
 * Includes `waiting`: a successful turn persists as waiting until checkpoint
 * capture flips it to completed, and waiting is only set from completed.
 * Excludes `rolled_back`: the provider-thread roster is not run-tied, so a
 * rolled-back latest run must fail the gate entirely (not only item filter).
 */
const SETTLED_FOR_BACKGROUND_WAIT_RUN_STATUSES = new Set<OrchestrationV2Run["status"]>([
  "cancelled",
  "completed",
  "failed",
  "interrupted",
  "waiting",
]);

/** Commands and monitors, as items and as roster task types: they hold only when awaited. */
const HOLDS_WHEN_AWAITED = new Set([
  "command_execution",
  "dynamic_tool",
  "local_bash",
  "monitor",
  "command",
]);

const LONGEST_DESCRIPTION = 200;
const graphemes = new Intl.Segmenter();

export type PendingBackgroundWorkTask = OrchestrationV2PendingBackgroundTask;

type PendingBackgroundWorkRun = Pick<OrchestrationV2Run, "id" | "ordinal" | "status">;

type PendingBackgroundWorkProviderThread = Pick<
  OrchestrationV2ProviderThread,
  "id" | "pendingBackgroundTasks"
>;

type PendingBackgroundWorkTurnItem = {
  readonly id: OrchestrationV2TurnItem["id"] | string;
  readonly type: OrchestrationV2TurnItem["type"];
  readonly status: OrchestrationV2TurnItem["status"];
  readonly title: string | null;
  /** When present and the run is rolled_back, the item is abandoned, not pending. */
  readonly runId?: OrchestrationV2Run["id"] | string | null;
  readonly nativeItemRef?: {
    readonly nativeId: string | null;
  } | null;
  readonly input?: unknown;
  readonly prompt?: string | undefined;
  readonly toolName?: string | null | undefined;
  readonly awaited?: boolean | undefined;
};

function isLatestRunSettledForBackgroundWait(
  latestRun: PendingBackgroundWorkRun | null | undefined,
): boolean {
  if (latestRun === undefined || latestRun === null) {
    return false;
  }
  return SETTLED_FOR_BACKGROUND_WAIT_RUN_STATUSES.has(latestRun.status);
}

function inputField(input: unknown, key: string): unknown {
  return input === null || typeof input !== "object" ? undefined : Reflect.get(input, key);
}

/** A monitor by name (Grok's say what they watch in it), or by running as long as its session. */
function isMonitor(item: PendingBackgroundWorkTurnItem): boolean {
  return (
    item.type === "dynamic_tool" &&
    (item.toolName === "Monitor" ||
      item.toolName?.startsWith("Monitor: ") === true ||
      inputField(item.input, "persistent") === true)
  );
}

function cut(line: string): string {
  if (line.length <= LONGEST_DESCRIPTION) return line;
  let kept = 0;
  for (const { index } of graphemes.segment(line)) {
    if (kept === LONGEST_DESCRIPTION) return line.slice(0, index);
    kept += 1;
  }
  return line;
}

// A description is one line, the first that says anything: a subagent's
// prompt or a heredoc command is many, and clients show it in a single row.
// A long one is cut there.
function firstLine(value: unknown): string | undefined {
  if (typeof value !== "string") return undefined;
  for (const line of value.split(/\r\n|\n|\r/)) {
    const trimmed = line.trim();
    if (trimmed.length > 0) return cut(trimmed);
  }
  return undefined;
}

function descriptionFromTurnItem(item: PendingBackgroundWorkTurnItem): string | undefined {
  const title = firstLine(item.title);
  if (title !== undefined) return title;
  if (item.type === "command_execution") return firstLine(item.input);
  if (item.type === "dynamic_tool") {
    const watched = isMonitor(item) ? firstLine(inputField(item.input, "description")) : undefined;
    return watched ?? firstLine(item.toolName);
  }
  if (item.type === "subagent") return firstLine(item.prompt);
  return undefined;
}

function nativeTaskIdFromTurnItem(item: PendingBackgroundWorkTurnItem): string {
  const nativeId = item.nativeItemRef?.nativeId;
  if (typeof nativeId === "string" && nativeId.length > 0) {
    return nativeId;
  }
  return String(item.id);
}

/**
 * The work still running once a thread's latest run settled, as the MC's
 * `HalC2.Projection.BackgroundWork.derive/1`: the two change together, and their tests
 * hold the same cases in the same order. The MC sends its answer on thread list rows
 * only, so a client showing an open thread derives it here. What of it keeps the thread
 * Working is `holdingBackgroundWork`.
 *
 * Sources:
 * - Provider-thread roster (Claude SDK background tasks)
 * - Active command_execution / dynamic_tool / subagent turn items
 *
 * Gated on latest root run settlement. Dedupes by native task ID. Excludes
 * the roster while any interruptible foreground run remains active. Excludes
 * turn items whose run resolves to `rolled_back` (abandoned work);
 * items with a null or absent run id stay eligible (matches SQL shell path).
 * Does not consult subagent entities (those double-count turn items).
 *
 * With `listDuringActiveRun`, the same sources feed a listing of work that
 * is still running (not the post-settlement wait): while a run is active the
 * roster and the items of other runs stay listed, and only the active run's
 * own items — its foreground work — are dropped.
 */
export function derivePendingBackgroundWork(input: {
  readonly latestRun: PendingBackgroundWorkRun | null | undefined;
  readonly providerThreads: ReadonlyArray<PendingBackgroundWorkProviderThread>;
  readonly turnItems: ReadonlyArray<PendingBackgroundWorkTurnItem>;
  readonly activeProviderThreadId?: string | null;
  readonly hasActiveRun?: boolean;
  /**
   * Run rows used to exclude items owned by rolled_back runs. Optional for
   * callers that already filtered (SQL shell path); in-memory callers should
   * pass projection runs so policy cannot drift.
   */
  readonly runs?: ReadonlyArray<PendingBackgroundWorkRun>;
  /** List still-running work while a run is active instead of waiting for settlement. */
  readonly listDuringActiveRun?: boolean;
}): ReadonlyArray<PendingBackgroundWorkTask> {
  const activeRunIds = new Set(
    (input.runs ?? [])
      .filter(
        (run) =>
          run.status === "preparing" || run.status === "starting" || run.status === "running",
      )
      .map((run) => String(run.id)),
  );
  const hasActiveRun = input.hasActiveRun ?? activeRunIds.size > 0;
  const listing = input.listDuringActiveRun === true && hasActiveRun;
  if (hasActiveRun && !listing) {
    return [];
  }
  if (!listing && !isLatestRunSettledForBackgroundWait(input.latestRun)) {
    return [];
  }

  const byTaskId = new Map<string, PendingBackgroundWorkTask>();
  const rolledBackRunIds = new Set(
    (input.runs ?? []).filter((run) => run.status === "rolled_back").map((run) => String(run.id)),
  );

  const providerThreads =
    input.activeProviderThreadId === undefined || input.activeProviderThreadId === null
      ? input.providerThreads
      : input.providerThreads.filter((thread) => thread.id === input.activeProviderThreadId);

  for (const providerThread of providerThreads) {
    for (const task of providerThread.pendingBackgroundTasks ?? []) {
      if (task.taskId.length === 0 || byTaskId.has(task.taskId)) {
        continue;
      }
      const description = firstLine(task.description);
      byTaskId.set(task.taskId, {
        taskId: task.taskId,
        ...(description === undefined ? {} : { description }),
        ...(task.taskType === undefined ? {} : { taskType: task.taskType }),
        ...(task.awaited === true ? { awaited: true } : {}),
      });
    }
  }

  for (const item of input.turnItems) {
    if (!BACKGROUND_TURN_ITEM_TYPES.has(item.type)) {
      continue;
    }
    if (!isOrchestrationV2WorkActive(item.status)) {
      continue;
    }
    // Null/absent run id stays eligible; only known rolled_back runs drop.
    const itemRunId = item.runId;
    if (itemRunId !== undefined && itemRunId !== null && rolledBackRunIds.has(String(itemRunId))) {
      continue;
    }
    // While listing during a run, that run's own items are its foreground work.
    if (
      listing &&
      itemRunId !== undefined &&
      itemRunId !== null &&
      activeRunIds.has(String(itemRunId))
    ) {
      continue;
    }

    const taskId = nativeTaskIdFromTurnItem(item);
    if (byTaskId.has(taskId)) {
      continue;
    }

    const description = descriptionFromTurnItem(item);
    byTaskId.set(taskId, {
      taskId,
      ...(description === undefined ? {} : { description }),
      taskType: isMonitor(item) ? "monitor" : item.type,
      ...(item.awaited === true ? { awaited: true } : {}),
    });
  }

  return Array.from(byTaskId.values());
}

/**
 * The tasks that hold a thread Working, as the MC's `BackgroundWork.holding/1`. A command
 * or a monitor is as often a dev server as a wait, so one holds only when the agent
 * marked it as awaited; subagents and other tasks always hold.
 */
export function holdingBackgroundWork(
  tasks: ReadonlyArray<PendingBackgroundWorkTask>,
): ReadonlyArray<PendingBackgroundWorkTask> {
  return tasks.filter(
    (task) =>
      task.awaited === true ||
      task.taskType === undefined ||
      !HOLDS_WHEN_AWAITED.has(task.taskType),
  );
}
