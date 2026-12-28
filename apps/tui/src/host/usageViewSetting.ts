import * as NodeFS from "node:fs";
import * as NodePath from "node:path";

/** What the usage page counts, and over how many days (1 is the past 24 hours). */
export interface UsageView {
  readonly metric: "cost" | "tokens";
  readonly days: 1 | 7 | 30 | 90;
  /** The providers left out of every figure, so one that appears later is shown. */
  readonly hidden?: readonly string[];
}

export const USAGE_METRICS: ReadonlyArray<UsageView["metric"]> = ["cost", "tokens"];
export const USAGE_WINDOWS: ReadonlyArray<UsageView["days"]> = [1, 7, 30, 90];

/** The view before the user chooses one: a week of cost. */
export const DEFAULT_USAGE_VIEW: UsageView = { metric: "cost", days: 7 };

/** The view the user last chose on this device, as the desktop keeps its own. */
export interface UsageViewStore {
  readonly load: () => UsageView;
  readonly save: (view: UsageView) => void;
}

/** A stored value read back; anything that is not a choice the page offers is the default. */
export function parseUsageView(value: unknown): UsageView {
  const kept = (value ?? {}) as { metric?: unknown; days?: unknown; hidden?: unknown };
  const hidden = Array.isArray(kept.hidden)
    ? kept.hidden.filter((id): id is string => typeof id === "string")
    : [];
  return {
    metric: USAGE_METRICS.find((metric) => metric === kept.metric) ?? DEFAULT_USAGE_VIEW.metric,
    days: USAGE_WINDOWS.find((days) => days === kept.days) ?? DEFAULT_USAGE_VIEW.days,
    ...(hidden.length > 0 ? { hidden } : {}),
  };
}

export const USAGE_VIEW_FILE = "usage-view.json";

/** Kept only while the client runs (the default, and what tests use). */
export function memoryUsageView(initial: UsageView = DEFAULT_USAGE_VIEW): UsageViewStore {
  let current = initial;
  return {
    load: () => current,
    save: (view) => {
      current = view;
    },
  };
}

/** Kept in a JSON file; a missing or unreadable one is the default view. */
export function fileUsageView(path: string): UsageViewStore {
  return {
    load: () => {
      try {
        return parseUsageView(JSON.parse(NodeFS.readFileSync(path, "utf8")));
      } catch {
        return DEFAULT_USAGE_VIEW;
      }
    },
    save: (view) => {
      try {
        NodeFS.mkdirSync(NodePath.dirname(path), { recursive: true });
        NodeFS.writeFileSync(path, `${JSON.stringify(view)}\n`);
      } catch {
        // The view still holds for this run.
      }
    },
  };
}
