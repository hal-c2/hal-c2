// The planner's threads in the terminal: where each run is, shown in the thread list's mark and
// in the header above the conversation. The desktop and the phone draw these with Ljós parts
// (plugins/planner/ui/PlannerRowMark.ljos, PlannerHeader.ljos), which the terminal cannot
// build, so this follows the plugin's `threads` topic itself, in the same words. Held apart
// from `pluginParts.ts`, which hands it the topic, the apply call and the thread now open.
import { applyTracker } from "./sections/plannerRuns.ts";

/** One thread's run as the plugin's `threads` topic has it, by thread id. */
export interface ThreadRun {
  readonly runId: string;
  readonly kind?: string;
  readonly label?: string;
  readonly status?: string;
  /** The titles of the tasks the run acts on. */
  readonly items?: ReadonlyArray<string>;
  /** The changes the run proposes that the user has not dismissed. */
  readonly changes?: number;
  readonly health?: string | null;
  /** The task a work thread follows in the plan. */
  readonly itemId?: string | null;
}

interface PlanTask {
  readonly id: string;
  readonly title: string;
  readonly status?: string;
  readonly progress?: number;
  readonly derivedProgress?: number;
}

/** Published under `plannerHeader` while the open thread is a planner's. */
export interface TuiPlannerHeader {
  readonly title: string;
  /** A work thread's task, "In progress · 40% done"; empty otherwise. */
  readonly task: string;
  readonly status: string;
  /** The apply action's label; empty when the run proposes nothing to apply. */
  readonly apply: string;
  readonly problem: string;
}

export interface PlannerThreadsPort {
  /** Follow a topic of the plugin on this MC; returns how to stop. */
  readonly watch: (topic: string, onValue: (value: unknown) => void) => () => void;
  readonly call: (method: string, input: unknown, done: (error: string | null) => void) => void;
  /** The marks of the rows changed. */
  readonly marksChanged: () => void;
  /** The header is what `header` says now (null for none). */
  readonly headerChanged: (header: TuiPlannerHeader | null) => void;
}

const TASK_STATUS: Record<string, string> = {
  todo: "To do",
  doing: "In progress",
  blocked: "Blocked",
  done: "Done",
  dropped: "Dropped",
};

/** The row's mark: where the run is, or what it proposes; the kind's name once the run is gone. */
export function rowMark(run: ThreadRun | undefined, threadKind: string | undefined): string {
  const work = (run?.kind ?? threadKind) === "work";
  const changes = run?.changes ?? 0;
  switch (run?.status ?? "") {
    case "queued":
      return "Queued";
    case "running":
      return work ? "Working" : "Running";
    case "failed":
      return "Failed";
    case "proposed":
      if (changes === 0 && run?.health) return "Status update";
      return changes === 1 ? "1 change" : `${changes} changes`;
    case "applied":
      return "Applied";
    case "done":
      return "Done";
    default:
      return work ? "Task" : "Planner";
  }
}

function statusText(run: ThreadRun): string {
  const work = run.kind === "work";
  const changes = run.changes ?? 0;
  switch (run.status) {
    case "queued":
      return "Waiting for a free agent";
    case "running":
      return work ? "The agent is working on it" : "The agent is running";
    case "failed":
      return "Failed";
    case "proposed":
      if (changes === 0 && run.health) return "Proposes a status update";
      return changes === 1 ? "Proposes 1 change" : `Proposes ${changes} changes`;
    case "applied":
      return "Applied";
    case "done":
      return "Done";
    default:
      return "";
  }
}

export function createPlannerThreads(port: PlannerThreadsPort) {
  let runs: Readonly<Record<string, ThreadRun>> = {};
  let open: string | null = null;
  let plan: ReadonlyArray<PlanTask> | null = null;
  let stopPlan: (() => void) | null = null;
  const applies = applyTracker();
  let published = "null";
  // A disposed planner no longer owns the shared header; an apply answered after it
  // was disposed must not write over the one a new planner shows.
  let disposed = false;

  const run = () => (open === null ? undefined : runs[open]);
  const task = () => {
    const current = run();
    return current?.kind === "work" && plan !== null
      ? (plan.find((each) => each.id === current.itemId) ?? null)
      : null;
  };

  const header = (): TuiPlannerHeader | null => {
    const current = run();
    if (!current) return null;
    const work = current.kind === "work";
    const found = task();
    const on = work ? "" : (current.items ?? []).join(", ");
    const key = current.runId;
    return {
      title: work ? (found?.title ?? (current.items ?? []).join(", ")) : (current.label ?? ""),
      task: found
        ? `${TASK_STATUS[found.status ?? ""] ?? ""} · ${found.derivedProgress ?? found.progress ?? 0}% done`
        : "",
      status: [on, statusText(current)].filter((part) => part.length > 0).join(" · "),
      apply: current.status === "proposed" ? (applies.applying(key) ? "Applying…" : "Apply") : "",
      problem: applies.refusal(key) ?? "",
    };
  };

  const publish = () => {
    if (disposed) return;
    const next = header();
    const json = JSON.stringify(next);
    if (json === published) return;
    published = json;
    port.headerChanged(next);
  };

  /** The plan is followed only while the open thread works on a task. */
  const followPlan = () => {
    const wanted = run()?.kind === "work";
    if (wanted && !stopPlan) {
      stopPlan = port.watch("plan", (value) => {
        plan = ((value as { items?: PlanTask[] } | null)?.items ?? null) as PlanTask[] | null;
        publish();
      });
    } else if (!wanted && stopPlan) {
      stopPlan();
      stopPlan = null;
      plan = null;
    }
  };

  const stopThreads = port.watch("threads", (value) => {
    const before = run();
    runs = (value ?? {}) as Record<string, ThreadRun>;
    const now = run();
    // A run that moved on, or went, has no old refusal to show.
    if (before && (before.runId !== now?.runId || before.status !== now?.status)) {
      applies.forget(before.runId);
    }
    followPlan();
    port.marksChanged();
    publish();
  });

  return {
    markOf: (threadId: string, threadKind: string | undefined) =>
      rowMark(runs[threadId], threadKind),
    /** The thread now open (null for none, or not a planner's): its header follows. */
    show: (threadId: string | null) => {
      open = threadId;
      followPlan();
      publish();
    },
    /** Apply the open thread's run; an answer lands only on the run it applied. */
    apply: () => {
      const current = run();
      if (current?.status !== "proposed") return false;
      const key = current.runId;
      if (applies.applying(key)) return true;
      applies.start(key);
      publish();
      port.call("apply", { runId: key }, (error) => {
        applies.answer(key, error);
        publish();
      });
      return true;
    },
    /** Whether the open thread's run can be applied now. */
    canApply: () => run()?.status === "proposed" && !applies.applying(run()!.runId),
    dispose: () => {
      disposed = true;
      stopThreads();
      stopPlan?.();
    },
  };
}
