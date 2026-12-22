// The planner's actions and runs as the plugin publishes them (`plan.actions`, the `runs`
// topic), in the words the Planner page uses: what an action offers, where a run is, and
// what a proposal's change does. Pure, so the section only lays them out.
import type { PlanItem } from "./plannerView.ts";

export interface PlanAction {
  readonly id: string;
  readonly label: string;
  readonly scope: "item" | "plan";
  readonly kind?: string;
  readonly apply?: string;
  /** Why the action cannot run (it has no prompt); the page offers it disabled. */
  readonly problem?: string;
}

export interface RunChange {
  readonly id?: string;
  readonly op: string;
  readonly itemId?: string;
  readonly fields?: Record<string, unknown>;
  readonly reason?: string;
  readonly dismissed?: boolean;
}

export interface Run {
  readonly id: string;
  readonly label: string;
  readonly kind?: string;
  readonly status: string;
  readonly itemIds: ReadonlyArray<string>;
  readonly summary?: string | null;
  readonly health?: string | null;
  readonly error?: string | null;
  readonly changes?: ReadonlyArray<RunChange>;
  readonly queuedAt?: string;
}

const STATUS_LABELS: Record<string, string> = {
  queued: "Queued",
  running: "Running",
  failed: "Failed",
  proposed: "Waiting for you",
  applied: "Applied",
  done: "Done",
};

/** The actions a task or the plan can start: `item` ones on a task, `plan` ones on the plan. */
export const actionsFor = (actions: ReadonlyArray<PlanAction> | undefined, scope: string) =>
  (actions ?? []).filter((action) => action.scope === scope);

export const keptChanges = (run: Run) => (run.changes ?? []).filter((change) => !change.dismissed);

/** What a proposal still holds once dismissed changes are left out, or where the run is. */
export function runLabel(run: Run): string {
  if (run.status !== "proposed") return STATUS_LABELS[run.status] ?? run.status;
  const kept = keptChanges(run).length;
  if (kept === 0 && run.health) return "Status update";
  return kept === 1 ? "1 change" : `${kept} changes`;
}

/** A run can be applied while it proposes something: changes, or only a status update. */
export const canApply = (run: Run) =>
  run.status === "proposed" && (keptChanges(run).length > 0 || Boolean(run.health));

export const HEALTHS: Record<string, string> = {
  "on-track": "On track",
  "at-risk": "At risk",
  "off-track": "Off track",
};

/** The titles of the tasks a run acts on, from the plan of the MC that ran it. */
export const runTasks = (run: Run, items: ReadonlyArray<PlanItem> | undefined) =>
  run.itemIds.map((id) => items?.find((item) => item.id === id)?.title ?? id);

const show = (items: ReadonlyArray<PlanItem> | undefined, value: unknown) =>
  Array.isArray(value)
    ? value.map((id) => items?.find((item) => item.id === id)?.title ?? String(id)).join(", ")
    : String(value ?? "—");

/** What a change a run proposes does, in a line, naming the tasks of the run's own MC. */
export function changeText(change: RunChange, items: ReadonlyArray<PlanItem> | undefined): string {
  const item = items?.find((each) => each.id === change.itemId);
  const title = item?.title ?? change.itemId ?? "";
  const fields = change.fields ?? {};
  switch (change.op) {
    case "add":
      return `Add ${String(fields.title ?? "")}`;
    case "remove":
      return `Remove ${title}`;
    case "link": {
      const ref = (fields.pullRequest ?? fields.issue ?? {}) as {
        repository?: string;
        number?: number;
        url?: string;
      };
      // GitLab writes a merge request `!12`, known by its link, as the MC does.
      const mark = /\/-\/merge_requests\/\d+(?:[/?#]|$)/u.test(ref.url ?? "") ? "!" : "#";
      return `Link ${title} to ${ref.repository ?? ""}${mark}${ref.number ?? ""}`;
    }
    default: {
      const record = (item ?? {}) as unknown as Record<string, unknown>;
      const parts = Object.keys(fields).map(
        (key) => `${key} ${show(items, record[key])} → ${show(items, fields[key])}`,
      );
      return `${title}: ${parts.join(", ")}`;
    }
  }
}

/** The ids of runs in `before` that `after` no longer holds the same: gone, or proposing otherwise. */
export function changedRuns(before: ReadonlyArray<Run>, after: ReadonlyArray<Run>): string[] {
  const proposal = (run: Run) => JSON.stringify([run.changes ?? [], run.health ?? null]);
  return before
    .filter((old) => {
      const now = after.find((run) => run.id === old.id);
      return now === undefined || proposal(now) !== proposal(old);
    })
    .map((run) => run.id);
}

/**
 * Applies in flight, by run: an answer only lands on the run it applied, so a refusal of
 * one run never shows on another the user has opened since. Keyed by whatever names a
 * run on its machine.
 */
export function applyTracker() {
  const waiting = new Set<string>();
  const refused = new Map<string, string>();
  return {
    applying: (key: string) => waiting.has(key),
    refusal: (key: string) => refused.get(key) ?? null,
    start(key: string) {
      waiting.add(key);
      refused.delete(key);
    },
    answer(key: string, error: string | null) {
      waiting.delete(key);
      if (error === null) refused.delete(key);
      else refused.set(key, error);
    },
    /** A run that changed (or went) has no old problem to show. */
    forget(key: string) {
      refused.delete(key);
    },
  };
}
