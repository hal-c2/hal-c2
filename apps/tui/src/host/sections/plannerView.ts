// The planner plugin's plan as its views show it: which tasks a view's filter lets
// through, the board's columns, the list's groups and the text of a field. Mirrors
// `plugins/planner/ui/PlannerPage.qml`, whose words the terminal uses.

import { sigil } from "../../linkNames.ts";

export interface PlanItem {
  readonly id: string;
  readonly title: string;
  readonly notes?: string | null;
  readonly kind?: string;
  readonly status: string;
  readonly start?: string | null;
  readonly due?: string | null;
  readonly progress?: number | null;
  readonly derivedProgress?: number | null;
  /** Days its due date moved past its baseline's: negative when it ends before. */
  readonly slip?: number | null | undefined;
  /** The dates it was saved with, to compare against. */
  readonly baseline?: { readonly start?: string | null; readonly due?: string | null } | null;
  readonly parent?: string | null;
  /** A milestone's: the tasks it waits for. */
  readonly after?: ReadonlyArray<string>;
  readonly labels?: ReadonlyArray<string>;
  readonly owner?: string | null;
  readonly projectId?: string | null;
  readonly order?: number | null;
  readonly issue?: { readonly number: number } | null;
  readonly pullRequests?: ReadonlyArray<{ readonly number: number; readonly url?: string | null }>;
  readonly threads?: ReadonlyArray<unknown>;
}

export interface ViewFilter {
  readonly text: string;
  readonly statuses: ReadonlyArray<string>;
  readonly labels: ReadonlyArray<string>;
  readonly projects: ReadonlyArray<string>;
  readonly owners: ReadonlyArray<string>;
  readonly hideDone: boolean;
}

export interface PlanView {
  readonly id: string;
  readonly name: string;
  readonly layout: string;
  readonly filter: ViewFilter;
  readonly groupBy: string;
  readonly sortBy: string;
  readonly zoom: string;
  readonly fields: ReadonlyArray<string>;
  readonly showDependencies: boolean;
  readonly showBaseline: boolean;
}

/** What the plugin publishes on its `plan` topic, as far as the terminal reads it. */
export interface Plan {
  /** The MC's today, `YYYY-MM-DD`. */
  readonly today?: string;
  readonly items?: ReadonlyArray<PlanItem>;
  readonly views?: ReadonlyArray<Partial<PlanView> & { readonly id: string }>;
  readonly projects?: ReadonlyArray<{ readonly id: string; readonly title?: string }>;
  /** What the plan's actions offer; one with a `problem` cannot run. */
  readonly actions?: ReadonlyArray<import("./plannerRuns.ts").PlanAction>;
}

export const STATUSES = ["todo", "doing", "blocked", "done", "dropped"] as const;
export const FIELDS = [
  "status",
  "owner",
  "start",
  "due",
  "progress",
  "labels",
  "project",
  "links",
] as const;

export const LAYOUTS = [
  { value: "gantt", label: "Gantt" },
  { value: "board", label: "Board" },
  { value: "list", label: "List" },
] as const;
export const GROUPINGS = [
  { value: "none", label: "No grouping" },
  { value: "status", label: "By status" },
  { value: "project", label: "By project" },
  { value: "label", label: "By label" },
  { value: "owner", label: "By owner" },
  { value: "parent", label: "By parent" },
  { value: "milestone", label: "By milestone" },
] as const;
export const SORTINGS = [
  { value: "manual", label: "Manual order" },
  { value: "start", label: "By start" },
  { value: "due", label: "By due date" },
  { value: "title", label: "By title" },
  { value: "status", label: "By status" },
  { value: "progress", label: "By progress" },
] as const;
export const ZOOMS = [
  { value: "day", label: "Days" },
  { value: "week", label: "Weeks" },
  { value: "month", label: "Months" },
  { value: "quarter", label: "Quarters" },
] as const;

/** The label of `value` among `choices`, or the value itself. */
export const labelOf = (
  choices: ReadonlyArray<{ readonly value: string; readonly label: string }>,
  value: string,
) => choices.find((choice) => choice.value === value)?.label ?? value;

export function statusLabel(status: string): string {
  switch (status) {
    case "todo":
      return "To do";
    case "doing":
      return "In progress";
    case "blocked":
      return "Blocked";
    case "done":
      return "Done";
    case "dropped":
      return "Dropped";
    default:
      return status;
  }
}

export function fieldLabel(field: string): string {
  switch (field) {
    case "title":
      return "Task";
    case "status":
      return "Status";
    case "owner":
      return "Owner";
    case "start":
      return "Start";
    case "due":
      return "Due";
    case "progress":
      return "Progress";
    case "labels":
      return "Labels";
    case "project":
      return "Project";
    case "links":
      return "Links";
    default:
      return field;
  }
}

/** A saved view with every field present, as the page compares and edits it. */
export function normal(view: Partial<PlanView> & { readonly id: string }): PlanView {
  const filter: Partial<ViewFilter> = view.filter ?? {};
  return {
    id: view.id,
    name: view.name ?? "",
    layout: view.layout ?? "gantt",
    filter: {
      text: filter.text ?? "",
      statuses: filter.statuses ?? [],
      labels: filter.labels ?? [],
      projects: filter.projects ?? [],
      owners: filter.owners ?? [],
      hideDone: filter.hideDone === true,
    },
    groupBy: view.groupBy ?? "none",
    sortBy: view.sortBy ?? "manual",
    zoom: view.zoom ?? "week",
    fields: view.fields ?? [],
    showDependencies: view.showDependencies !== false,
    showBaseline: view.showBaseline === true,
  };
}

export const sameView = (a: PlanView | null, b: PlanView | null) =>
  JSON.stringify(a) === JSON.stringify(b);

const projectTitle = (plan: Plan, id: string) =>
  plan.projects?.find((project) => project.id === id)?.title ?? id;

/**
 * The progress the user typed, as `updateItem` takes it: empty hands the task back to its
 * subtasks (`null`), a whole number from 0 to 100 sets it, anything else is not a progress.
 */
export function progressInput(text: string): number | null | undefined {
  const trimmed = text.trim().replace(/%$/, "");
  if (trimmed === "") return null;
  if (!/^\d+$/.test(trimmed)) return undefined;
  const value = Number(trimmed);
  return value <= 100 ? value : undefined;
}

/** A field of `item` as a list row or a card shows it. */
export function fieldText(plan: Plan, item: PlanItem, field: string): string {
  switch (field) {
    case "status":
      return statusLabel(item.status);
    case "progress":
      return `${item.derivedProgress ?? item.progress ?? 0}%`;
    case "project":
      return item.projectId ? projectTitle(plan, item.projectId) : "";
    case "labels":
      return (item.labels ?? []).join(", ");
    case "links": {
      const parts: string[] = [];
      if (item.issue) parts.push(`#${item.issue.number}`);
      for (const pull of item.pullRequests ?? []) parts.push(`PR ${sigil(pull.url)}${pull.number}`);
      const threads = (item.threads ?? []).length;
      if (threads > 0) parts.push(threads === 1 ? "1 thread" : `${threads} threads`);
      return parts.join(" · ");
    }
    case "title":
      return item.title;
    case "owner":
      return item.owner ?? "";
    case "start":
      return item.start ?? "";
    case "due":
      return item.due ?? "";
    default:
      return "";
  }
}

/** Whether a view's filter lets `item` through. */
export function matches(item: PlanItem, filter: ViewFilter): boolean {
  const text = filter.text.trim().toLowerCase();
  if (text !== "") {
    const words = [item.title, item.notes ?? "", item.owner ?? "", (item.labels ?? []).join(" ")]
      .join(" ")
      .toLowerCase();
    if (!words.includes(text)) return false;
  }
  if (filter.statuses.length > 0 && !filter.statuses.includes(item.status)) return false;
  if (filter.hideDone && (item.status === "done" || item.status === "dropped")) return false;
  if (
    filter.labels.length > 0 &&
    !(item.labels ?? []).some((label) => filter.labels.includes(label))
  )
    return false;
  if (filter.projects.length > 0 && !filter.projects.includes(item.projectId ?? "")) return false;
  if (filter.owners.length > 0 && !filter.owners.includes(item.owner ?? "")) return false;
  return true;
}

const statusRank = (status: string) => (STATUSES as ReadonlyArray<string>).indexOf(status);

function compare(a: PlanItem, b: PlanItem, sortBy: string): number {
  const text = (x: string | null | undefined, y: string | null | undefined) =>
    (x ?? "￿").localeCompare(y ?? "￿");
  switch (sortBy) {
    case "start":
      return text(a.start ?? a.due, b.start ?? b.due);
    case "due":
      return text(a.due, b.due);
    case "title":
      return a.title.localeCompare(b.title);
    case "status":
      return statusRank(a.status) - statusRank(b.status);
    case "progress":
      return (b.derivedProgress ?? b.progress ?? 0) - (a.derivedProgress ?? a.progress ?? 0);
    default:
      return (a.order ?? 0) - (b.order ?? 0);
  }
}

/** The tasks a view shows, in its order. */
export const shown = (plan: Plan, view: PlanView): PlanItem[] =>
  (plan.items ?? [])
    .filter((item) => matches(item, view.filter))
    .toSorted((a, b) => compare(a, b, view.sortBy));

/** A column of the board or a group of the list; `value` is what a task moved to it gets. */
export interface Group {
  readonly value: string;
  readonly label: string;
  readonly items: ReadonlyArray<PlanItem>;
}

function groupsOf(plan: Plan, item: PlanItem, groupBy: string) {
  const none = (label: string) => [{ key: "", label, rank: 99 }];
  switch (groupBy) {
    case "status":
      return [{ key: item.status, label: statusLabel(item.status), rank: statusRank(item.status) }];
    case "project":
      return item.projectId
        ? [{ key: item.projectId, label: projectTitle(plan, item.projectId), rank: 0 }]
        : none("No project");
    case "label":
      return (item.labels ?? []).length > 0
        ? item.labels!.map((label) => ({ key: label, label, rank: 0 }))
        : none("No label");
    case "owner":
      return item.owner ? [{ key: item.owner, label: item.owner, rank: 0 }] : none("No owner");
    case "parent": {
      const parent = plan.items?.find((each) => each.id === item.parent);
      return parent ? [{ key: parent.id, label: parent.title, rank: 0 }] : none("No parent");
    }
    case "milestone": {
      const milestone =
        item.kind === "milestone"
          ? item
          : plan.items?.find(
              (each) => each.kind === "milestone" && (each.after ?? []).includes(item.id),
            );
      return milestone
        ? [{ key: milestone.id, label: milestone.title, rank: 0 }]
        : none("No milestone");
    }
    default:
      return none("");
  }
}

/** The groups of the tasks a view shows under its grouping, the ungrouped last. */
export function groups(plan: Plan, view: PlanView): Group[] {
  const found = new Map<
    string,
    { value: string; label: string; rank: number; items: PlanItem[] }
  >();
  for (const item of shown(plan, view)) {
    for (const group of groupsOf(plan, item, view.groupBy)) {
      const known = found.get(group.key) ?? { value: group.key, ...group, items: [] };
      known.items.push(item);
      found.set(group.key, known);
    }
  }
  return [...found.values()]
    .toSorted((a, b) => a.rank - b.rank || a.label.localeCompare(b.label))
    .map(({ value, label, items }) => ({ value, label, items }));
}

/**
 * The board's columns: one for every task when not grouped, a column per state
 * (dropped work whenever the filter lets it through) by status, else the groups.
 */
export function columns(plan: Plan, view: PlanView): Group[] {
  if (view.groupBy === "none") return [{ value: "", label: "All tasks", items: shown(plan, view) }];
  if (view.groupBy !== "status") return groups(plan, view);
  const statuses =
    view.filter.statuses.length === 0 || view.filter.statuses.includes("dropped")
      ? STATUSES
      : STATUSES.slice(0, 4);
  const items = shown(plan, view);
  return statuses.map((status) => ({
    value: status,
    label: statusLabel(status),
    items: items.filter((item) => item.status === status),
  }));
}

/** Not grouped, the list is a tree of subtasks: each task with its depth. */
export function tree(plan: Plan, view: PlanView): Array<{ item: PlanItem; depth: number }> {
  const sorted = shown(plan, view);
  const ids = new Set(sorted.map((item) => item.id));
  const children = new Map<string, PlanItem[]>();
  const roots: PlanItem[] = [];
  for (const item of sorted) {
    if (item.parent && ids.has(item.parent)) {
      children.set(item.parent, [...(children.get(item.parent) ?? []), item]);
    } else roots.push(item);
  }
  const rows: Array<{ item: PlanItem; depth: number }> = [];
  const walk = (item: PlanItem, depth: number) => {
    rows.push({ item, depth });
    if (depth < 32) for (const child of children.get(item.id) ?? []) walk(child, depth + 1);
  };
  for (const root of roots) walk(root, 0);
  return rows;
}

/**
 * The plugin call that moves `item` from column `from` to `to` of a board grouped
 * by `groupBy`, as a card dropped there; null when that is no move.
 */
export function moveCall(
  groupBy: string,
  item: PlanItem,
  from: string,
  to: string,
): { readonly method: string; readonly input: Record<string, unknown> } | null {
  if (from === to) return null;
  const update = (fields: Record<string, unknown>) => ({
    method: "updateItem",
    input: { id: item.id, fields },
  });
  switch (groupBy) {
    case "none":
      return null;
    case "owner":
      return update({ owner: to || null });
    case "project":
      return update({ projectId: to || null });
    case "label": {
      const labels = (item.labels ?? []).filter((label) => label !== from);
      return update({ labels: to && !labels.includes(to) ? [...labels, to] : labels });
    }
    case "parent":
      // A task is no subtask of itself.
      return to === item.id ? null : update({ parent: to || null });
    case "milestone":
      // A milestone is its own column; a task stops holding up one and holds up the other.
      return item.kind === "milestone"
        ? null
        : { method: "moveToMilestone", input: { id: item.id, from: from || null, to: to || null } };
    default:
      return update({ status: to });
  }
}

/** What a task's panel says of its baseline: how many days it ends after or before it. */
export function slipText(item: PlanItem): string | null {
  const slip = item.slip;
  if (typeof slip !== "number" || slip === 0) return null;
  const days = Math.abs(slip);
  return `Ends ${days === 1 ? "1 day" : `${days} days`} ${slip > 0 ? "after" : "before"} its baseline`;
}

/**
 * The pull request a link names, as `owner/name#12` or by its web address, or null when
 * it is none. An address the MC would not keep as it is (an issue's, a number with a
 * leading zero, a port past 65535, a host that is no name) is no pull request here:
 * linking it would quietly link the one on github.com instead. Mirrors `pullRequestRef`
 * in `plugins/planner/ui/PlannerPage.qml`.
 */
export function pullRequestRef(
  text: string,
): { repository: string; number: number; url?: string } | null {
  const given = text.trim();
  // A `.` or `..` owner or name is no repository; the MC would refuse the link.
  const repository = (name: string) =>
    name.split("/").every((part) => part !== "." && part !== "..");
  const named = /^([\w.-]+\/[\w.-]+)#(\d+)$/.exec(given);
  if (named)
    return Number.isSafeInteger(Number(named[2])) && repository(named[1]!)
      ? { repository: named[1]!, number: Number(named[2]) }
      : null;
  const address =
    /^https?:\/\/[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)*\.?(?::(\d+))?\/([\w.-]+\/[\w.-]+)\/pull\/([1-9]\d*)(?:[/?#]\S*)?$/i.exec(
      given,
    );
  if (
    !address ||
    !Number.isSafeInteger(Number(address[3])) ||
    !repository(address[2]!) ||
    (address[1] !== undefined && (Number(address[1]) < 1 || Number(address[1]) > 65535))
  )
    return null;
  return { repository: address[2]!, number: Number(address[3]), url: given };
}
