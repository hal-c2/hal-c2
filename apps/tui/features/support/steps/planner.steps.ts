// The planner plugin's page in the terminal: its "Planner…" palette command opens the plan
// of a machine that runs the plugin, shown the way its saved views say (`sections/planner.ts`).
// The plugin's own proofs are the MC's; this plays its `plan` topic and the calls the page
// makes (`updateItem`, `moveToMilestone`, `saveView`).
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { scm } from "../gitWorld.ts";
import { connected, fillField, linkMachine, mc, pageText, sectionState } from "../settingsWorld.ts";
import { idFromKey } from "../../../src/host/sidebarState.ts";
import { shell, thread } from "../fakeClient.ts";
import { listedRow, selectThread as clickThread } from "../threadUi.ts";
import { findObject, pressKey, settle, snapshot, type World } from "../world.ts";
import { command, pick } from "./slice-repository.steps.ts";

interface Item {
  id: string;
  projectId?: string | null;
  title: string;
  kind: "task" | "milestone";
  status: string;
  parent: string | null;
  after: string[];
  labels: string[];
  owner: string | null;
  start: string | null;
  due: string | null;
  order: number;
  /** Days past its baseline, as the MC counts it. */
  slip?: number;
  baseline?: { start?: string | null; due?: string | null } | null;
}

interface View {
  id: string;
  name: string;
  layout: string;
  filter: Record<string, unknown>;
  groupBy: string;
  sortBy: string;
  zoom: string;
  fields: string[];
  showDependencies: boolean;
  showBaseline: boolean;
}

interface Action {
  id: string;
  label: string;
  scope: "item" | "plan";
  kind: string;
  apply: string;
  problem?: string;
}

interface Change {
  id: string;
  op: string;
  itemId?: string;
  fields?: Record<string, unknown>;
}

interface Run {
  id: string;
  action: string;
  label: string;
  kind: string;
  status: string;
  itemIds: string[];
  summary: string | null;
  health: string | null;
  error: string | null;
  changes: Change[];
  queuedAt: string;
  /** The thread the run works in, once the shell lists it. */
  threadId?: string;
}

interface Planner {
  items: Item[];
  views: View[];
  /** The actions as the plugin ships them (`flows/actions.json`). */
  actions: Action[];
  runs: Run[];
  /** The actions as the settings read them, by id, with the prompts the canvas holds. */
  stored: Record<string, Record<string, any>>;
  /** What the plugin ships, which an action is reset to. */
  shipped: Record<string, Record<string, any>>;
  /** The plugin's other settings as saved. */
  config: Record<string, unknown>;
  /** The GitHub boards the plugin lists, and each one's date fields by `owner/number`. */
  boards: Array<{ id: string; owner: string; number: number; title: string }>;
  dateFields: Record<string, string[]>;
  /** Whether the MC's Slack bot is connected, and the channels it is in. */
  slack: boolean;
  /** The runs' threads are in the thread list. */
  listThreads: boolean;
  /** Runs that were discarded: their threads stay in the list. */
  gone: Run[];
  /** Answers the next `apply` with a refusal once released. */
  refuseApply: { release: () => void; promise: Promise<void> } | null;
  /** The calls the page made, as `method` and its input. */
  calls: Array<{ method: string; input: any; environment: string }>;
  publish: () => void;
  /** Answers the call a step is holding in flight (`hold`), once the step is done acting. */
  release?: ((error?: Error) => void) | undefined;
}

/** A machine besides this one that also runs the plugin: its tasks and runs. */
interface OtherPlan {
  environment: string;
  items: Item[];
  runs: Run[];
}

export type PlannerWorld = World & { planner?: Planner; others?: OtherPlan[] };

const FILTER = { text: "", statuses: [], labels: [], projects: [], owners: [], hideDone: false };
const view = (id: string, name: string, layout: string, extra: Partial<View> = {}): View => ({
  id,
  name,
  layout,
  filter: FILTER,
  groupBy: "none",
  sortBy: "manual",
  zoom: "week",
  fields: ["status", "owner", "start", "due", "progress"],
  showDependencies: true,
  showBaseline: false,
  ...extra,
});

const ACTIONS: Action[] = [
  { id: "validate", label: "Validate progress", scope: "item", kind: "action", apply: "propose" },
  { id: "reschedule", label: "Reschedule", scope: "plan", kind: "action", apply: "propose" },
  { id: "feedback", label: "Give feedback", scope: "plan", kind: "action", apply: "propose" },
  { id: "breakdown", label: "Break down", scope: "item", kind: "action", apply: "propose" },
  { id: "status", label: "Write status update", scope: "plan", kind: "action", apply: "propose" },
  { id: "work", label: "Start work", scope: "item", kind: "work", apply: "apply" },
];

export const planner = (ctx: PlannerWorld) => {
  expect(ctx.planner, 'an MC running the plugin "planner"').toBeDefined();
  return ctx.planner!;
};
export const itemNamed = (ctx: PlannerWorld, title: string) => {
  const item = planner(ctx).items.find((each) => each.title === title);
  expect(item, `no task "${title}" in the plan`).toBeDefined();
  return item!;
};
const viewNamed = (ctx: PlannerWorld, name: string) => {
  const found = planner(ctx).views.find((each) => each.name === name);
  expect(found, `no view "${name}"`).toBeDefined();
  return found!;
};
export const add = (ctx: PlannerWorld, title: string, extra: Partial<Item> = {}) => {
  const state = planner(ctx);
  const known = state.items.find((each) => each.title === title);
  if (known) Object.assign(known, extra);
  else
    state.items.push({
      id: title.replaceAll(" ", "-").toLowerCase(),
      title,
      kind: "task",
      status: "todo",
      parent: null,
      after: [],
      labels: [],
      owner: null,
      start: null,
      due: null,
      order: state.items.length,
      ...extra,
    });
  state.publish();
};

step('an MC running the plugin "planner"', (ctx: PlannerWorld) => {
  scm(ctx);
  const state: Planner = {
    items: [],
    actions: structuredClone(ACTIONS),
    runs: [],
    stored: {},
    shipped: {},
    config: { model: "", defaultProject: "", concurrency: 2, pollMinutes: 10 },
    boards: [],
    dateFields: {},
    slack: false,
    listThreads: false,
    gone: [],
    refuseApply: null,
    calls: [],
    // The views a new plan starts with (`Plan.default_views/0`).
    views: [
      view("timeline", "Timeline", "gantt"),
      view("board", "Board", "board", { groupBy: "status" }),
      view("list", "All tasks", "list"),
    ],
    publish: () => {
      mc(ctx).emitPluginTopic("", "planner", "plan", {
        items: structuredClone(state.items),
        views: structuredClone(state.views),
        actions: structuredClone(state.actions),
        projects: [{ id: "api", title: "api", repository: "acme/api" }],
        today: "2026-10-20",
      });
      mc(ctx).emitPluginTopic("", "planner", "runs", { runs: structuredClone(state.runs) });
      publishThreads(ctx, state);
    },
  };
  ctx.planner = state;
  for (const action of ACTIONS) {
    state.shipped[action.id] = { ...action, prompt: `The plugin's prompt for ${action.label}.` };
    state.stored[action.id] = structuredClone(state.shipped[action.id]!);
  }
  state.publish();
  mc(ctx).on(
    "plugins.saveSettings",
    (payload: { id: string; settings: Record<string, unknown> }) => {
      state.calls.push({ method: "saveSettings", input: payload.settings, environment: "" });
      Object.assign(state.config, payload.settings);
      return {};
    },
  );
  mc(ctx).pluginsOf = () => [
    {
      id: "planner",
      enabled: true,
      status: "running",
      revision: "1",
      contributes: {
        threadKinds: ["action", "work"].map((kind) => ({
          kind,
          label: kind === "work" ? "Task" : "Planner",
          rowMark: "ui/PlannerRowMark.ljos",
          header: "ui/PlannerHeader.ljos",
        })),
      },
    },
  ];
  mc(ctx).on("plugins.call", async (payload: { id: string; method: string; input: any }) => {
    expect(payload.id).toBe("planner");
    const { method, input } = payload;
    state.calls.push({ method, input, environment: "" });
    const item = state.items.find((each) => each.id === input.id);
    switch (method) {
      case "updateItem":
        if (!item) throw new Error(`There is no task ${input.id}.`);
        Object.assign(item, input.fields);
        break;
      case "moveToMilestone":
        if (!item) throw new Error(`There is no task ${input.id}.`);
        for (const milestone of state.items) {
          if (milestone.id === input.from)
            milestone.after = milestone.after.filter((id) => id !== input.id);
          if (milestone.id === input.to && !milestone.after.includes(input.id))
            milestone.after = [...milestone.after, input.id];
        }
        break;
      case "link":
        return {};
      case "dismissChange": {
        const run = state.runs.find((each) => each.id === input.runId);
        const change = run?.changes.find((each) => each.id === input.changeId);
        if (!change) throw new Error(`There is no change ${input.changeId}.`);
        (change as Change & { dismissed?: boolean }).dismissed = input.dismissed;
        state.publish();
        return {};
      }
      case "saveView":
        state.views = state.views.map((each) => (each.id === input.view.id ? input.view : each));
        state.publish();
        return { view: input.view };
      case "run": {
        const action = state.actions.find((each) => each.id === input.action)!;
        if (action.problem) throw new Error(action.problem);
        const run: Run = {
          id: `r${state.runs.length + 1}`,
          action: action.id,
          label: action.label,
          kind: action.kind,
          status: "queued",
          itemIds: input.itemIds,
          summary: null,
          health: null,
          error: null,
          changes: [],
          queuedAt: `2026-10-20T10:00:0${state.runs.length}Z`,
          threadId: `t-run-r${state.runs.length + 1}`,
        };
        state.runs.unshift(run);
        state.publish();
        return { run: structuredClone(run) };
      }
      case "settings":
        return {
          settings: structuredClone(state.config),
          actions: structuredClone(state.stored),
          defaultActions: structuredClone(state.shipped),
          providers: [],
          projects: [{ id: "api", title: "api", repository: "acme/api" }],
          repositories: [],
          slackChannels: state.slack
            ? [
                { id: "C1", name: "planning" },
                { id: "C2", name: "releases" },
              ]
            : [],
          slackConnected: state.slack,
        };
      case "boards":
        return { boards: structuredClone(state.boards), problems: [] };
      case "boardFields": {
        const fields = state.dateFields[input.board];
        if (!fields) throw new Error(`${input.board} was not found.`);
        return { dateFields: [...fields] };
      }
      case "saveActions": {
        for (const id of input.reset) state.stored[id] = structuredClone(state.shipped[id]!);
        for (const [id, changes] of Object.entries<any>(input.actions)) {
          if (changes === null) delete state.stored[id];
          else state.stored[id] = { ...state.stored[id], ...changes };
        }
        return {};
      }
      case "apply":
      case "discard": {
        const run = state.runs.find((each) => each.id === input.runId);
        if (!run) throw new Error(`There is no run ${input.runId}.`);
        if (method === "apply" && state.refuseApply) {
          await state.refuseApply.promise;
          throw new Error(`The run of ${run.label} cannot be applied.`);
        }
        if (method === "discard") {
          state.runs = state.runs.filter((each) => each !== run);
          state.gone.push(run);
        } else {
          if (run.status !== "proposed")
            throw new Error(`The run of ${run.label} is ${run.status}; it proposes nothing.`);
          for (const change of run.changes) {
            const target = state.items.find((each) => each.id === change.itemId);
            if (target) Object.assign(target, change.fields);
          }
          run.status = "applied";
        }
        state.publish();
        return { run: structuredClone(run) };
      }
      default:
        throw new Error(`the planner fake has no ${method}`);
    }
    state.publish();
    return { item: structuredClone(item) };
  });
});

// The page: walk the selection with ↑/↓ as a user would, to the row `wanted` picks.
type Row = { readonly id: string; readonly text: string };
export async function walkTo(ctx: World, wanted: (row: Row) => boolean, what: string) {
  await settle(ctx);
  const selected = () => sectionState(ctx).rows.find((row) => row.selected);
  for (const key of ["Down", "Up"]) {
    for (let guard = 0; guard < 200; guard += 1) {
      const row = selected();
      if (row && wanted(row)) return;
      const before = sectionState(ctx).selectedId;
      await pressKey(ctx, key);
      await settle(ctx);
      if (sectionState(ctx).selectedId === before) break;
    }
  }
  throw new Error(`no ${what} on the page:\n${pageText(ctx)}`);
}
const isTask = (title: string) => (row: Row) =>
  row.id.startsWith("task:") && row.text.trim().split(/\s{2,}/)[0] === title;
const isLabelled = (label: string) => (row: Row) => row.text.trim().split(/\s{2,}/)[0] === label;
const taskRows = (ctx: World) =>
  sectionState(ctx)
    .rows.filter((row) => row.id.startsWith("task:"))
    .map((row) => row.text.trim());

export async function choose(ctx: World, label: string) {
  // A label as wide as its column has one space before its value, not two.
  await walkTo(
    ctx,
    (row) => isLabelled(label)(row) || row.text.trim().startsWith(`${label} `),
    `row "${label}"`,
  );
  await pressKey(ctx, "Enter");
  await settle(ctx);
}

/** "the user opens {string}" (files.steps.ts) opens a planner view by name when a plan is seeded. */
export function plannerViewOpener(ctx: PlannerWorld, name: string) {
  return ctx.planner ? () => openView(ctx, name) : undefined;
}

/** The palette's "Planner…", then the view picked from the page's list of views. */
export async function openView(ctx: PlannerWorld, name: string) {
  planner(ctx);
  if (!ctx.host || sectionState(ctx)?.id !== "planner") await command(ctx, "Planner…");
  expect(sectionState(ctx).id).toBe("planner");
  await walkTo(ctx, (row) => row.id === `view:${viewNamed(ctx, name).id}`, `view "${name}"`);
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(sectionState(ctx).rows.find((row) => row.selected)?.text).toContain("shown");
}

export async function openTask(ctx: PlannerWorld, title: string) {
  await walkTo(ctx, isTask(title), `task "${title}"`);
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(sectionState(ctx).title).toBe(`Planner · ${title}`);
}

/** The task titles of the page from the group row `label` up to the next group. */
const groupLines = (ctx: World, label: string) => {
  const lines = sectionState(ctx).lines;
  const start = lines.findIndex((line) => /^\s*[▾▸] /.test(line) && line.includes(` ${label} (`));
  expect(start, `no group "${label}" on the page:\n${lines.join("\n")}`).toBeGreaterThanOrEqual(0);
  const end = lines.findIndex((line, at) => at > start && /^\s*[▾▸] /.test(line));
  return lines
    .slice(start + 1, end < 0 ? undefined : end)
    .map((line) => line.trim().split(/\s{2,}/)[0]);
};

step(/^the plan has "([^"]*)"$/, (ctx: PlannerWorld, title: string) => add(ctx, title));
step("the plan has {string} not started", (ctx: PlannerWorld, title: string) =>
  add(ctx, title, { status: "todo" }),
);
step("the plan has {string} dropped", (ctx: PlannerWorld, title: string) =>
  add(ctx, title, { status: "dropped" }),
);
step(
  "the plan has {string} not started and {string} dropped",
  (ctx: PlannerWorld, first: string, second: string) => {
    add(ctx, first, { status: "todo" });
    add(ctx, second, { status: "dropped" });
  },
);
step(
  "the plan has {string} under {string} and {string} under {string}",
  (ctx: PlannerWorld, child: string, parent: string, other: string, otherParent: string) => {
    add(ctx, parent);
    add(ctx, otherParent);
    add(ctx, child, { parent: itemNamed(ctx, parent).id });
    add(ctx, other, { parent: itemNamed(ctx, otherParent).id });
  },
);
step(
  "the milestones {string} and {string}, with {string} waiting for {string}",
  (ctx: PlannerWorld, first: string, second: string, waiting: string, task: string) => {
    add(ctx, task);
    add(ctx, first, { kind: "milestone" });
    add(ctx, second, { kind: "milestone" });
    add(ctx, waiting, { after: [itemNamed(ctx, task).id] });
  },
);
step("the {string} is grouped by {string}", (ctx: PlannerWorld, name: string, groupBy: string) => {
  viewNamed(ctx, name).groupBy = groupBy;
  planner(ctx).publish();
});
step("the view {string} shows the owner and the due date", (ctx: PlannerWorld, name: string) => {
  viewNamed(ctx, name).fields = ["owner", "due"];
  add(ctx, "Rate limits", { owner: "dana", due: "2026-10-30" });
  add(ctx, "Docs", { owner: "eli", due: "2026-11-06" });
});
step("the view {string} shows every field", (ctx: PlannerWorld, name: string) => {
  viewNamed(ctx, name).fields = ["status", "owner", "start", "due", "progress", "labels", "links"];
  add(ctx, "Rate limits", { owner: "dana", due: "2026-10-30", labels: ["api"] });
});

// ←/→ slide the list's wide lines; the › at the right edge says there is more. The header
// is the line of column names, which slides with the rows (its first column leaves first).
const listHeader = (ctx: World) =>
  sectionState(ctx).lines.find((line) =>
    /^ {2}[‹ ].*\b(Task|Status|Owner|Start|Due|Progress|Labels|Links)\b/.test(line),
  )!;
step("the user scrolls the list sideways to its end", async (ctx: PlannerWorld) => {
  await openView(ctx, "All tasks");
  const header = () => listHeader(ctx);
  expect(header(), "the list fits the pane").toContain("›");
  for (let guard = 0; guard < 50 && header().includes("›"); guard += 1) {
    await pressKey(ctx, "Right");
    await settle(ctx);
  }
});
step("the column of the last field is shown", (ctx: PlannerWorld) => {
  const lines = sectionState(ctx).lines;
  const header = listHeader(ctx);
  expect(header, `no list header:\n${lines.join("\n")}`).toBeDefined();
  expect(header).toContain("Links");
  expect(header).toContain("‹");
  expect(header).not.toContain("›");
  expect(sectionState(ctx).hint).toContain("←/→");
});

step("the user is on the view {string}", async (ctx: PlannerWorld, name: string) => {
  // A plan in use: one task the filter below finds and one it does not.
  if (planner(ctx).items.length === 0) {
    add(ctx, "Rate limits");
    add(ctx, "Docs");
  }
  await openView(ctx, name);
});

step(
  "the user switches to the {string} tab with the view {string}",
  async (ctx: PlannerWorld, tab: string, name: string) => {
    expect(tab).toBe("Planner");
    await openView(ctx, name);
  },
);

// The board's keyboard drag: the task's panel moves it to another column.
step(
  "the user drags {string} to {string} on the {string}",
  async (ctx: PlannerWorld, title: string, column: string, name: string) => {
    await openView(ctx, name);
    await openTask(ctx, title);
    await walkTo(
      ctx,
      (row) => row.id.startsWith("move:") && isLabelled(column)(row),
      `"${column}" under Move to`,
    );
    await pressKey(ctx, "Enter");
    await settle(ctx);
  },
);

step("{string} is in progress", (ctx: PlannerWorld, title: string) => {
  expect(itemNamed(ctx, title).status).toBe("doing");
  expect(groupLines(ctx, "In progress")).toContain(title);
  // The moved card keeps the selection in its new column.
  expect(sectionState(ctx).selectedId).toBe(`task:doing:${itemNamed(ctx, title).id}`);
});
step(
  "{string} is under {string} on the board",
  (ctx: PlannerWorld, title: string, column: string) => {
    expect(groupLines(ctx, column)).toContain(title);
  },
);
step("{string} is moved under {string}", (ctx: PlannerWorld, child: string, parent: string) => {
  expect(itemNamed(ctx, child).parent).toBe(itemNamed(ctx, parent).id);
  expect(groupLines(ctx, parent)).toContain(child);
});
step(
  "{string} waits for {string} and {string} no longer does",
  (ctx: PlannerWorld, to: string, task: string, from: string) => {
    const id = itemNamed(ctx, task).id;
    expect(itemNamed(ctx, to).after).toContain(id);
    expect(itemNamed(ctx, from).after).not.toContain(id);
    expect(groupLines(ctx, to)).toContain(task);
  },
);
step(
  "{string} and {string} are in the one column of the board",
  (ctx: PlannerWorld, first: string, second: string) => {
    const groups = sectionState(ctx).lines.filter((line) => /^\s*[▾▸] /.test(line));
    expect(groups).toEqual(["  ▾ All tasks (2)"]);
    const column = groupLines(ctx, "All tasks");
    expect(column).toEqual([first, second]);
  },
);

step("each task's owner and due date are columns of the list", (ctx: PlannerWorld) => {
  const lines = sectionState(ctx).lines;
  const header = lines.find((line) => line.trim().startsWith("Task"))!;
  expect(header, `no list header:\n${lines.join("\n")}`).toBeDefined();
  const owner = header.indexOf("Owner");
  const due = header.indexOf("Due");
  expect(owner).toBeGreaterThan(0);
  expect(due).toBeGreaterThan(owner);
  for (const item of planner(ctx).items) {
    const line = lines.find((each) => each.trim().startsWith(item.title))!;
    expect(line.slice(owner).startsWith(item.owner!)).toBe(true);
    expect(line.slice(due).startsWith(item.due!)).toBe(true);
  }
});

step("the user groups it by project, zooms to months and saves it", async (ctx: PlannerWorld) => {
  await choose(ctx, "Edit view…");
  await choose(ctx, "Group by");
  await choose(ctx, "By project");
  await choose(ctx, "Zoom");
  await choose(ctx, "Months");
  await choose(ctx, "Save view");
});
step(
  "{string} is grouped by project at months on every client",
  (ctx: PlannerWorld, name: string) => {
    // Saved on the MC, which every client follows; the page has nothing unsaved.
    const saved = viewNamed(ctx, name);
    expect([saved.groupBy, saved.zoom]).toEqual(["project", "month"]);
    expect(sectionState(ctx).title).toBe(`Edit view · ${name}`);
    expect(pageText(ctx)).not.toContain("Save view");
  },
);

step("the user types {string} in the filter", async (ctx: PlannerWorld, text: string) => {
  await choose(ctx, "Filter");
  await fillField(ctx, text);
});
step("only tasks matching {string} are shown", (ctx: PlannerWorld, text: string) => {
  const shown = taskRows(ctx);
  expect(shown.length).toBeGreaterThan(0);
  for (const row of shown) expect(row.toLowerCase()).toContain(text.toLowerCase());
  expect(planner(ctx).items.some((item) => !item.title.toLowerCase().includes(text))).toBe(true);
});
step(
  "{string} is marked as changed until it is saved or reverted",
  async (ctx: PlannerWorld, name: string) => {
    const filtered = taskRows(ctx);
    expect(pageText(ctx)).toContain(`${name} (changed)`);
    // Reverted: every task again, nothing changed.
    await choose(ctx, "Revert");
    expect(pageText(ctx)).not.toContain(`${name} (changed)`);
    expect(taskRows(ctx).length).toBe(planner(ctx).items.length);
    // Filtered again and saved: the MC keeps the filter, and nothing is changed.
    const text = viewNamed(ctx, name).filter.text;
    expect(text).toBe("");
    await choose(ctx, "Filter");
    await fillField(ctx, "limits");
    expect(pageText(ctx)).toContain(`${name} (changed)`);
    await choose(ctx, "Save view");
    expect(viewNamed(ctx, name).filter.text).toBe("limits");
    expect(pageText(ctx)).not.toContain(`${name} (changed)`);
    expect(taskRows(ctx)).toEqual(filtered);
  },
);

step(
  "the user tabs from the view {string} to {string} and presses Enter",
  async (ctx: PlannerWorld, from: string, to: string) => {
    expect(sectionState(ctx).selectedId).toBe(`view:${viewNamed(ctx, from).id}`);
    await pressKey(ctx, "Down");
    await settle(ctx);
    expect(sectionState(ctx).selectedId).toBe(`view:${viewNamed(ctx, to).id}`);
    await pressKey(ctx, "Enter");
    await settle(ctx);
  },
);
step("the planner shows the view {string}", (ctx: PlannerWorld, name: string) => {
  const row = sectionState(ctx).rows.find((each) => each.id === `view:${viewNamed(ctx, name).id}`);
  expect(row?.text).toContain("shown");
  expect(sectionState(ctx).lines).toContain(name);
});

step(
  "the user focuses {string} on {string} and presses Enter",
  async (ctx: PlannerWorld, title: string, name: string) => {
    await openView(ctx, name);
    await openTask(ctx, title);
  },
);
step(
  "the panel of {string} is open and {string} is marked as focused",
  async (ctx: PlannerWorld, title: string) => {
    expect(sectionState(ctx).title).toBe(`Planner · ${title}`);
    expect(pageText(ctx)).toContain("Status");
    // Back on the view, the task it came from keeps the selection.
    await pressKey(ctx, "Esc");
    await settle(ctx);
    const selected = sectionState(ctx).rows.find((row) => row.selected);
    expect(selected && isTask(title)(selected)).toBe(true);
  },
);

step(
  "the user focuses the group {string} on {string} and presses Space",
  async (ctx: PlannerWorld, group: string, name: string) => {
    await openView(ctx, name);
    await walkTo(
      ctx,
      (row) => row.id.startsWith("group:") && row.text.includes(` ${group} (`),
      `group "${group}"`,
    );
    await pressKey(ctx, "Space");
    await settle(ctx);
  },
);
step(
  "{string} is hidden until the user presses Space again",
  async (ctx: PlannerWorld, title: string) => {
    expect(taskRows(ctx).some((row) => row.startsWith(title))).toBe(false);
    await pressKey(ctx, "Space");
    await settle(ctx);
    expect(taskRows(ctx).some((row) => row.startsWith(title))).toBe(true);
  },
);

step(
  "the user opens {string} and sets its owner to {string} and its due date to {string}",
  async (ctx: PlannerWorld, title: string, owner: string, due: string) => {
    await openView(ctx, "All tasks");
    await openTask(ctx, title);
    await choose(ctx, "Owner");
    await fillField(ctx, owner);
    await choose(ctx, "Due");
    await fillField(ctx, due);
  },
);
step(
  "{string} is owned by {string} and due {string}",
  (ctx: PlannerWorld, title: string, owner: string, due: string) => {
    const item = itemNamed(ctx, title);
    expect([item.owner, item.due]).toEqual([owner, due]);
    // The panel shows what the MC now has.
    expect(pageText(ctx)).toContain(owner);
    expect(pageText(ctx)).toContain(due);
  },
);

// --- actions and runs (planning/planner.feature, "Agents act on the plan through actions") ---

/** The planner page of this machine, opened from the palette when it is not already. */
export async function openPlanner(ctx: PlannerWorld) {
  planner(ctx);
  if (!ctx.host || sectionState(ctx)?.id !== "planner") await command(ctx, "Planner…");
  expect(sectionState(ctx).id).toBe("planner");
}

export const callsTo = (ctx: PlannerWorld, method: string) =>
  planner(ctx).calls.filter((call) => call.method === method);

step("the canvas left {string} without a prompt", (ctx: PlannerWorld, label: string) => {
  const action = planner(ctx).actions.find((each) => each.label === label);
  expect(action, `no action "${label}"`).toBeDefined();
  action!.problem = `${label} has no prompt; give it one in the planner's settings or on its Actions flow.`;
  planner(ctx).publish();
});

step("the user opens the actions of the plan", async (ctx: PlannerWorld) => {
  await openPlanner(ctx);
  await choose(ctx, "Actions on the plan…");
  expect(sectionState(ctx).title).toBe("Actions · the plan");
});

step(
  "{string} is shown but cannot be picked, saying it has no prompt",
  async (ctx: PlannerWorld, label: string) => {
    expect(pageText(ctx)).toContain(`${label} has no prompt`);
    // Enter on it starts nothing: the plugin would refuse, and the page never asks.
    await walkTo(ctx, isLabelled(label), `action "${label}"`);
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(callsTo(ctx, "run")).toEqual([]);
    expect(sectionState(ctx).title).toBe("Actions · the plan");
    // The others still start.
    await walkTo(ctx, isLabelled("Give feedback"), 'action "Give feedback"');
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(callsTo(ctx, "run").map((call) => call.input.action)).toEqual(["feedback"]);
  },
);

step(
  "a second MC also runs {string}, whose run of {string} proposes moving its own {string}",
  (ctx: PlannerWorld, plugin: string, label: string, title: string) => {
    expect(plugin).toBe("planner");
    planner(ctx);
    const link = linkMachine(ctx, "Studio");
    const item: Item = {
      id: title.toLowerCase(),
      title,
      kind: "task",
      status: "todo",
      parent: null,
      after: [],
      labels: [],
      owner: null,
      start: "2026-10-20",
      due: "2026-10-30",
      order: 0,
    };
    const run: Run = {
      id: "r-studio",
      action: "validate",
      label,
      kind: "action",
      status: "proposed",
      itemIds: [item.id],
      summary: "It slips a week.",
      health: null,
      error: null,
      changes: [{ id: "c1", op: "update", itemId: item.id, fields: { due: "2026-11-06" } }],
      queuedAt: "2026-10-20T10:00:00Z",
    };
    (ctx.others ??= []).push({ environment: link.id, items: [item], runs: [run] });
    mc(ctx).emitPluginTopic(link.id, "planner", "plan", {
      items: [item],
      views: planner(ctx).views,
      actions: ACTIONS,
      projects: [],
      today: "2026-10-20",
    });
    mc(ctx).emitPluginTopic(link.id, "planner", "runs", { runs: [run] });
  },
);

step("the user opens that MC's run on the {string} tab", async (ctx: PlannerWorld, tab: string) => {
  expect(tab).toBe("Planner");
  await connected(ctx);
  await command(ctx, "Planner…");
  // Two machines run the plugin: the palette asks which one's plan.
  await pick(ctx, "Studio");
  expect(sectionState(ctx).id).toBe("planner");
  await choose(ctx, "Runs…");
});

step("the run is listed with that MC's name and {string}", (ctx: PlannerWorld, title: string) => {
  expect(sectionState(ctx).title).toBe("Planner runs · Studio");
  const row = sectionState(ctx).rows.find((each) => each.id === "run:r-studio");
  expect(row, `no run on the page:\n${pageText(ctx)}`).toBeDefined();
  expect(row!.text).toContain("Validate progress");
  expect(row!.text).toContain(title);
});

step("its change names {string}", async (ctx: PlannerWorld, title: string) => {
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(sectionState(ctx).title).toBe("Run · Validate progress");
  expect(pageText(ctx)).toContain(`${title}: due 2026-10-30 → 2026-11-06`);
});

// --- the settings (planning/planner.feature, "The settings ...") ---

/** The settings of "planner" when a plan is seeded: its page's Settings…, not the plugins page. */
export function plannerSettingsOpener(ctx: PlannerWorld, id: string) {
  return ctx.planner && id === "planner" ? () => openSettings(ctx) : undefined;
}

async function openSettings(ctx: PlannerWorld) {
  await openPlanner(ctx);
  await choose(ctx, "Settings…");
  expect(sectionState(ctx).title).toBe("Planner settings");
}
step("the user opens the planner's settings", (ctx: PlannerWorld) => openSettings(ctx));

/** One action's page of the settings, opened from the list and left again by `edit`. */
async function inAction(ctx: PlannerWorld, label: string, edit: () => Promise<void>) {
  await choose(ctx, label);
  expect(sectionState(ctx).title).toBe(`Action · ${label}`);
  await edit();
  await pressKey(ctx, "Escape");
  await settle(ctx);
  expect(sectionState(ctx).title).toBe("Planner settings");
}
const setPrompt = (ctx: PlannerWorld, label: string, text: string) =>
  inAction(ctx, label, async () => {
    await choose(ctx, "Prompt");
    await fillField(ctx, text);
  });

const SAVED = (ctx: PlannerWorld) => callsTo(ctx, "saveActions").map((call) => call.input);

step(
  "the user changes the prompt of {string} and resets {string}",
  async (ctx: PlannerWorld, changed: string, reset: string) => {
    await setPrompt(ctx, changed, "Move everything a week.");
    await inAction(ctx, reset, async () => {
      await choose(ctx, "Prompt");
      await fillField(ctx, "Something else.");
      await choose(ctx, "Reset to the plugin's");
    });
  },
);

step(
  "the prompt of {string} is saved as changed and {string} as the plugin's",
  async (ctx: PlannerWorld, changed: string, reset: string) => {
    await choose(ctx, "Save settings");
    const id = (label: string) => planner(ctx).actions.find((each) => each.label === label)!.id;
    expect(SAVED(ctx)).toEqual([
      {
        actions: {
          [id(changed)]: { prompt: "Move everything a week." },
          [id(reset)]: { ...planner(ctx).shipped[id(reset)], builtin: true, overrides: [] },
        },
        reset: [id(reset)],
      },
    ]);
  },
);

step(
  "the canvas changes the prompt of {string}, then the user changes its label in the settings and saves",
  async (ctx: PlannerWorld, label: string) => {
    const id = planner(ctx).actions.find((each) => each.label === label)!.id;
    planner(ctx).stored[id]!.prompt = "The canvas's prompt.";
    await inAction(ctx, label, async () => {
      await choose(ctx, "Label");
      await fillField(ctx, "Move it");
    });
    await choose(ctx, "Save settings");
  },
);

step(
  "{string} is labelled {string} with the canvas's prompt",
  async (ctx: PlannerWorld, label: string, now: string) => {
    const id = planner(ctx).actions.find((each) => each.label === label)!.id;
    // Only the label was sent, so the canvas's prompt was not overwritten.
    expect(SAVED(ctx)).toEqual([{ actions: { [id]: { label: now } }, reset: [] }]);
    expect(planner(ctx).stored[id]).toMatchObject({ label: now, prompt: "The canvas's prompt." });
    // The read-back shows both.
    await choose(ctx, now);
    expect(pageText(ctx)).toContain("The canvas's prompt.");
    await pressKey(ctx, "Escape");
    await settle(ctx);
  },
);

/**
 * Holds the plugin's reply to its next call of `method` (after it took effect) until
 * `release`: a save answered but not yet read back, or a save not yet answered. Resolves
 * once the call is in flight.
 */
async function hold(
  ctx: PlannerWorld,
  method: "settings" | "saveActions",
  act: () => Promise<void>,
) {
  const held = mc(ctx).hold(
    "plugins.call",
    (payload: { method: string }) => payload.method === method,
  );
  planner(ctx).release = held.release;
  // As `settle` has it: a request left unanswered is not waited for.
  ctx.held = (ctx.held ?? 0) + 1;
  await act();
  await held.arrived;
  await settle(ctx);
}

/** Lets the held call answer (or fail), and the page take the answer. */
async function release(ctx: PlannerWorld, error?: Error) {
  planner(ctx).release?.(error);
  planner(ctx).release = undefined;
  ctx.held = (ctx.held ?? 1) - 1;
  await settle(ctx);
}

const idOf = (ctx: PlannerWorld, label: string) =>
  planner(ctx).actions.find((each) => each.label === label)!.id;

step(
  "the canvas changes the prompt of {string}, then the user changes its label and saves, then changes it again before the settings are read back",
  async (ctx: PlannerWorld, label: string) => {
    planner(ctx).stored[idOf(ctx, label)]!.prompt = "The canvas's prompt.";
    await hold(ctx, "settings", async () => {
      await inAction(ctx, label, async () => {
        await choose(ctx, "Label");
        await fillField(ctx, "Move it");
      });
      await choose(ctx, "Save settings");
    });
    // The list already shows the label the user just saved.
    await inAction(ctx, "Move it", async () => {
      await choose(ctx, "Label");
      await fillField(ctx, "Move it later");
    });
  },
);

step(
  "saving again labels it {string} and keeps the canvas's prompt",
  async (ctx: PlannerWorld, now: string) => {
    await release(ctx);
    await choose(ctx, "Save settings");
    const id = idOf(ctx, "Reschedule");
    expect(SAVED(ctx).at(-1)).toEqual({ actions: { [id]: { label: now } }, reset: [] });
    expect(planner(ctx).stored[id]).toMatchObject({
      label: now,
      prompt: "The canvas's prompt.",
    });
  },
);

step(
  "the user resets {string}, changes its prompt and saves, then resets it again before the save is answered",
  async (ctx: PlannerWorld, label: string) => {
    const reset = () =>
      inAction(ctx, label, async () => {
        await choose(ctx, "Reset to the plugin's");
      });
    await reset();
    await setPrompt(ctx, label, "Mine.");
    await hold(ctx, "saveActions", () => choose(ctx, "Save settings"));
    await reset();
  },
);

step("saving again resets {string}", async (ctx: PlannerWorld, label: string) => {
  await release(ctx);
  await choose(ctx, "Save settings");
  expect(SAVED(ctx).at(-1)).toMatchObject({ reset: [idOf(ctx, label)] });
});

step(
  "the user changes the prompt of {string} and saves, then changes it again before the settings are read back",
  async (ctx: PlannerWorld, label: string) => {
    await hold(ctx, "settings", async () => {
      await setPrompt(ctx, label, "First.");
      await choose(ctx, "Save settings");
    });
    await setPrompt(ctx, label, "Second.");
  },
);

/** The action's page shows `text` as its prompt, and the settings offer to save it. */
async function leftToSave(ctx: PlannerWorld, label: string, text: string) {
  await release(ctx);
  await choose(ctx, label);
  expect(pageText(ctx)).toContain(text);
  await pressKey(ctx, "Escape");
  await settle(ctx);
  expect(pageText(ctx)).toContain("Save settings");
}

step(
  "the prompt of {string} holds the second change, left to save",
  (ctx: PlannerWorld, label: string) => leftToSave(ctx, label, "Second."),
);

const PLUGIN_PROMPT = (label: string) => `The plugin's prompt for ${label}.`;

step(
  "the user saves a change to the prompt of {string}, then undoes it and tries to save again before the settings are read back",
  async (ctx: PlannerWorld, label: string) => {
    await hold(ctx, "settings", async () => {
      await setPrompt(ctx, label, "First.");
      await choose(ctx, "Save settings");
    });
    await setPrompt(ctx, label, PLUGIN_PROMPT(label));
    // The read-back is not in: the settings offer no save, so there is none to ask for.
    expect(pageText(ctx)).toContain("Saving…");
    expect(pageText(ctx)).not.toContain("Save settings");
  },
);

step(
  "the user saves a change to the prompt of {string}, then undoes it before a read-back that fails",
  async (ctx: PlannerWorld, label: string) => {
    await hold(ctx, "settings", async () => {
      await setPrompt(ctx, label, "First.");
      await choose(ctx, "Save settings");
    });
    await setPrompt(ctx, label, PLUGIN_PROMPT(label));
    await release(ctx, new Error("offline"));
  },
);

step(
  "the prompt of {string} is the plugin's again, left to save",
  async (ctx: PlannerWorld, label: string) => {
    await leftToSave(ctx, label, PLUGIN_PROMPT(label));
    // Only the first save went out; the undone prompt is waiting for the next.
    expect(SAVED(ctx)).toHaveLength(1);
  },
);

step(
  '"planner" runs its actions on the model {string} in the project {string}',
  (ctx: PlannerWorld, model: string, project: string) => {
    Object.assign(planner(ctx).config, { model, defaultProject: project });
  },
);

step(
  "the planner's model reads {string} and its default project {string}",
  (ctx: PlannerWorld, model: string, project: string) => {
    const rows = sectionState(ctx).rows.map((row) => row.text.replace(/\s+/g, " ").trim());
    expect(rows).toContain(`Model ${model}`);
    expect(rows).toContain(`Default project ${project}`);
  },
);

step(
  "the user types {string} as the actions at once and as the minutes between looks at GitHub",
  async (ctx: PlannerWorld, text: string) => {
    await choose(ctx, "Actions at once");
    await fillField(ctx, text);
    await choose(ctx, "Minutes between looks at GitHub");
    await fillField(ctx, text);
  },
);

step("neither setting is changed", (ctx: PlannerWorld) => {
  const rows = sectionState(ctx).rows.map((row) => row.text.replace(/\s+/g, " ").trim());
  expect(rows).toContain("Actions at once 2");
  expect(rows).toContain("Minutes between looks at GitHub 10");
  expect(pageText(ctx)).not.toContain("Save settings");
});

step(
  "the user changes the prompt of {string}, clears the actions at once and saves",
  async (ctx: PlannerWorld, label: string) => {
    await setPrompt(ctx, label, "Move everything a week.");
    await choose(ctx, "Actions at once");
    await fillField(ctx, "");
    await choose(ctx, "Save settings");
  },
);

step("nothing is saved, and the settings say {string}", (ctx: PlannerWorld, text: string) => {
  expect(SAVED(ctx)).toEqual([]);
  expect(callsTo(ctx, "saveSettings")).toEqual([]);
  expect(pageText(ctx)).toContain(text);
});

step(
  "{string} can only be on a task, while {string} can be on a task or the plan",
  async (ctx: PlannerWorld, work: string, other: string) => {
    await choose(ctx, work);
    // Work is always on one task: its page offers no other choice.
    await choose(ctx, "Acts");
    expect(sectionState(ctx).title).toBe(`Action · ${work}`);
    await pressKey(ctx, "Escape");
    await settle(ctx);
    await choose(ctx, other);
    await choose(ctx, "Acts");
    expect(sectionState(ctx).title).toBe("What it acts on");
    expect(pageText(ctx)).toContain("On a task");
    expect(pageText(ctx)).toContain("On the plan");
  },
);

step(
  "the plan has {string} in the project {string}",
  (ctx: PlannerWorld, title: string, project: string) => add(ctx, title, { projectId: project }),
);
step("the user opens the task {string}", async (ctx: PlannerWorld, title: string) => {
  await openPlanner(ctx);
  await openTask(ctx, title);
});
step("its project reads {string}", (ctx: PlannerWorld, project: string) => {
  const row = sectionState(ctx).rows.find((each) => each.id === "project");
  expect(row?.text.replace(/\s+/g, " ").trim()).toBe(`Project ${project}`);
});

// --- the board, date-field and Slack channel pickers ---

step(
  "{string} has the board {string} {string} with the date fields {string} and {string}",
  (ctx: PlannerWorld, _owner: string, id: string, title: string, start: string, end: string) => {
    planner(ctx).boards.push({
      id,
      owner: id.split("/")[0]!,
      number: Number(id.split("/")[1]),
      title,
    });
    planner(ctx).dateFields[id] = [start, end];
  },
);

step(
  "the user picks the board {string} with {string} and {string} as its dates",
  async (ctx: PlannerWorld, title: string, start: string, end: string) => {
    await choose(ctx, "GitHub Project");
    await choose(ctx, title);
    await choose(ctx, "Start date field");
    await choose(ctx, start);
    await choose(ctx, "Target date field");
    await choose(ctx, end);
    await choose(ctx, "Save settings");
  },
);

step(
  "{string} follows the board {string} with {string} and {string} as its dates",
  (ctx: PlannerWorld, _id: string, board: string, start: string, end: string) => {
    Object.assign(planner(ctx).config, { board, startField: start, targetField: end });
  },
);

step("the user picks None for the board's start date", async (ctx: PlannerWorld) => {
  await choose(ctx, "Start date field");
  await choose(ctx, "None");
  await choose(ctx, "Save settings");
});

const savedSettings = (ctx: PlannerWorld) => callsTo(ctx, "saveSettings").map((call) => call.input);

step(
  "{string} is saved following {string} with {string} and {string} as its dates",
  (ctx: PlannerWorld, _id: string, board: string, start: string, end: string) => {
    expect(savedSettings(ctx)).toEqual([{ board, startField: start, targetField: end }]);
  },
);

step("{string} is saved with no field for its start date", (ctx: PlannerWorld) => {
  expect(savedSettings(ctx)).toEqual([{ startField: "" }]);
});

step("beside its date fields the settings say {string}", (ctx: PlannerWorld, text: string) => {
  // The page wraps a long line.
  expect(pageText(ctx).replace(/\s+/g, " ")).toContain(
    `The board's date fields could not be read: ${text}`,
  );
});

step(
  "the date fields are typed in as {string} and {string}",
  async (ctx: PlannerWorld, start: string, end: string) => {
    const rows = sectionState(ctx).rows.map((row) => row.text.replace(/\s+/g, " ").trim());
    expect(rows).toContain(`Start date field ${start}`);
    expect(rows).toContain(`Target date field ${end}`);
    // With no list to pick from, the row asks for the name.
    await choose(ctx, "Start date field");
    expect(sectionState(ctx).input).not.toBeNull();
    await pressKey(ctx, "Escape");
    await settle(ctx);
  },
);

step("the MC is connected to Slack", (ctx: PlannerWorld) => {
  planner(ctx).slack = true;
});
// The rule's background; the plan's channels are the same ones.
step("the MC is connected to Slack as the bot {string}", (ctx: PlannerWorld) => {
  planner(ctx).slack = true;
});

step(
  "{string} posts to the Slack channel {string}",
  (ctx: PlannerWorld, _id: string, name: string) => {
    planner(ctx).config.slackChannel = name;
  },
);

step(
  "the channels the bot is in are offered for {string}",
  async (ctx: PlannerWorld, label: string) => {
    // The planner's own channel is the one picked.
    const rows = sectionState(ctx).rows.map((row) => row.text.replace(/\s+/g, " ").trim());
    const wanted = String(planner(ctx).config.slackChannel ?? "None");
    expect(rows).toContain(`${label} ${wanted}`);
    await choose(ctx, label);
    const text = pageText(ctx);
    expect(text).toContain("#planning");
    expect(text).toContain("#releases");
    expect(text).toContain("None");
  },
);

// --- a run's thread: the row mark and the header (planning/planner.feature, "Agents act ...") ---

const PROJECT_THREAD = "p1";

/** What the `threads` topic says of each run's thread, and the thread list when it shows them. */
function publishThreads(ctx: PlannerWorld, state: Planner) {
  const titles = (run: Run) =>
    run.itemIds.map((id) => state.items.find((each) => each.id === id)?.title ?? id);
  const withThread = state.runs.filter((run) => run.threadId);
  const topic: Record<string, unknown> = {};
  for (const run of withThread) {
    topic[run.threadId!] = {
      runId: run.id,
      kind: run.kind,
      label: run.label,
      status: run.status,
      items: titles(run),
      changes: run.changes.length,
      health: run.health,
      itemId: run.kind === "work" ? (run.itemIds[0] ?? null) : null,
    };
  }
  mc(ctx).emitPluginTopic("", "planner", "threads", topic);
  if (!state.listThreads || !ctx.app) return;
  const listed = [...withThread, ...state.gone].map((run) => ({
    id: run.threadId!,
    projectId: PROJECT_THREAD,
    title: run.label,
    updatedAt: "2026-10-20T09:00:00.000Z",
    session: { status: "idle" },
    latestTurn: null,
    plugin: { id: "planner", kind: run.kind, listed: true },
  }));
  ctx.fake!.emitShell(shell(listed as never));
}

/** A run of `label` on `titles` with its thread, as the plugin keeps one. */
export function addRun(ctx: PlannerWorld, label: string, titles: string[], status: string): Run {
  const state = planner(ctx);
  for (const title of titles)
    if (!state.items.some((each) => each.title === title)) add(ctx, title);
  const action = state.actions.find((each) => each.label === label);
  expect(action, `no action "${label}"`).toBeDefined();
  const id = `r${state.runs.length + 1}`;
  const run: Run = {
    id,
    action: action!.id,
    label,
    kind: action!.kind,
    status,
    itemIds: titles.map((title) => itemNamed(ctx, title).id),
    summary: null,
    health: null,
    error: null,
    changes: [],
    queuedAt: `2026-10-20T10:00:0${state.runs.length}Z`,
    threadId: `t-run-${id}`,
  };
  state.runs.push(run);
  return run;
}

const proposeMoving = (ctx: PlannerWorld, label: string, title: string) => {
  const run = addRun(ctx, label, [title], "proposed");
  run.changes = [
    { id: "c1", op: "update", itemId: itemNamed(ctx, title).id, fields: { due: "2026-11-06" } },
  ];
};

/** Open a thread's row; the MC then sends its detail, and the header comes with the conversation. */
async function selectThread(ctx: PlannerWorld, title: string) {
  await clickThread(ctx, title);
  const id = idFromKey(listedRow(ctx, title)!.key) as never;
  ctx.fake!.emitThread({ ...thread(), id, title });
}

/** The shell is up with the threads the planner started. */
async function showThreads(ctx: PlannerWorld) {
  const state = planner(ctx);
  state.listThreads = true;
  await connected(ctx);
  state.publish();
  await settle(ctx);
}

const lastRun = (ctx: PlannerWorld) => {
  const run = planner(ctx).runs.at(-1);
  expect(run, "the plan has no run").toBeDefined();
  return run!;
};

const headerOf = (ctx: PlannerWorld) => ({
  title: String(findObject(ctx, "plannerHeaderTitle").get("text")),
  status: String(findObject(ctx, "plannerHeaderStatus").get("text")),
  apply: findObject(ctx, "plannerHeaderApply"),
  problem: findObject(ctx, "plannerHeaderProblem"),
});

async function openRunThread(ctx: PlannerWorld, run: Run) {
  await showThreads(ctx);
  await selectThread(ctx, run.label);
  await settle(ctx);
}

step(
  "the run of {string} proposes moving {string}",
  async (ctx: PlannerWorld, label: string, title: string) => {
    proposeMoving(ctx, label, title);
    await showThreads(ctx);
  },
);

step("the user opens the run's thread", (ctx: PlannerWorld) => openRunThread(ctx, lastRun(ctx)));

step(
  "the action, the state of its run and the apply action are shown above the conversation",
  async (ctx: PlannerWorld) => {
    const run = lastRun(ctx);
    const header = headerOf(ctx);
    expect(header.title).toBe(run.label);
    expect(header.status).toBe("API · Proposes 1 change");
    expect(header.apply.get("visible")).toBe(true);
    expect(header.apply.get("text")).toContain("Apply");
    const screen = await snapshot(ctx);
    expect(screen).toContain("Reschedule");
    expect(screen).toContain("Proposes 1 change");
  },
);

step(
  "the run of {string} proposes only that the plan is {string}",
  async (ctx: PlannerWorld, label: string, health: string) => {
    const run = addRun(ctx, label, [], "proposed");
    run.summary = "Schema slipped three days.";
    run.health = health;
    await showThreads(ctx);
  },
);

step(
  "the run can be applied from its thread and from the {string} tab",
  async (ctx: PlannerWorld, tab: string) => {
    expect(tab).toBe("Planner");
    const header = headerOf(ctx);
    expect(header.status).toBe("Proposes a status update");
    expect(header.apply.get("visible")).toBe(true);
    // The Planner page lists the run, where Enter opens it and offers to apply it.
    const run = lastRun(ctx);
    await command(ctx, "Planner…");
    await choose(ctx, "Runs…");
    await walkTo(ctx, (row) => row.id === `run:${run.id}`, `run "${run.label}"`);
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(pageText(ctx)).toContain("Apply");
  },
);

step("the run list says it proposes a status update", async (ctx: PlannerWorld) => {
  await pressKey(ctx, "Escape");
  await settle(ctx);
  const row = sectionState(ctx).rows.find((each) => each.id === `run:${lastRun(ctx).id}`);
  expect(row?.text).toContain("Status update");
});

step(
  "the user applies {string} from its thread and opens the thread of {string} before the MC answers",
  async (ctx: PlannerWorld, first: string, second: string) => {
    const state = planner(ctx);
    let release = () => {};
    const promise = new Promise<void>((done) => (release = done));
    state.refuseApply = { release: () => release(), promise };
    const run = state.runs.find((each) => each.label === first)!;
    await openRunThread(ctx, run);
    // As `settle` has it: a request left unanswered is not waited for.
    ctx.held = (ctx.held ?? 0) + 1;
    await command(ctx, "Apply the planner's run");
    expect(headerOf(ctx).apply.get("text")).toContain("Applying");
    await selectThread(ctx, second);
    await settle(ctx);
    expect(headerOf(ctx).title).toBe(second);
  },
);

step("the MC refuses to apply {string}", async (ctx: PlannerWorld, label: string) => {
  expect(planner(ctx).calls.filter((call) => call.method === "apply")).toHaveLength(1);
  expect(label).toBe("Reschedule");
  planner(ctx).refuseApply!.release();
  ctx.held = (ctx.held ?? 1) - 1;
  await settle(ctx);
});

step(
  "the thread of {string} can be applied and shows no problem",
  async (ctx: PlannerWorld, label: string) => {
    const header = headerOf(ctx);
    expect(header.title).toBe(label);
    expect(header.apply.get("visible")).toBe(true);
    expect(header.apply.get("text")).toContain("Apply");
    expect(header.problem.get("visible")).toBe(false);
    // The refusal is still the first run's.
    await selectThread(ctx, "Reschedule");
    await settle(ctx);
    expect(headerOf(ctx).problem.get("text")).toContain("cannot be applied");
  },
);

step("{string} shows its threads in the thread list", async (ctx: PlannerWorld, id: string) => {
  expect(id).toBe("planner");
  await showThreads(ctx);
  // "the user runs" an action of the plan from the page's list of actions.
  (ctx as { runNamed?: (label: string) => Promise<boolean> }).runNamed = async (label) => {
    const action = planner(ctx).actions.find((each) => each.label === label);
    if (!action) return false;
    await openPlanner(ctx);
    await choose(ctx, "Actions on the plan…");
    await choose(ctx, label);
    // The agent started on it.
    const run = planner(ctx).runs[0]!;
    run.status = "running";
    planner(ctx).publish();
    await settle(ctx);
    return true;
  };
});

/** The mark of the row of the thread at the top of the list. */
async function markIs(ctx: PlannerWorld, wanted: string, title?: string) {
  await settle(ctx);
  const screen = await snapshot(ctx);
  const line = screen.split("\n").find((each) => each.includes(`[${wanted}]`));
  expect(line, `no row marked [${wanted}]:\n${screen}`).toBeDefined();
  if (!title) return;
  // Long marks truncate the title in a narrow list: what shows after the mark must be the
  // start of the title, cut by an ellipsis if it does not fit.
  const after = line!.slice(line!.indexOf(`[${wanted}] `) + wanted.length + 3);
  const shown = after.includes("…") ? after.slice(0, after.indexOf("…")) : title;
  expect(shown.length, `no title after [${wanted}]: ${line}`).toBeGreaterThanOrEqual(3);
  expect(title.startsWith(shown) && after.startsWith(shown), line).toBe(true);
}

step(
  "its thread is listed with the planner mark and the state of its run",
  async (ctx: PlannerWorld) => {
    await markIs(ctx, "Running", "Reschedule");
    // The mark follows the run.
    const run = lastRun(ctx);
    run.status = "proposed";
    run.changes = [
      { id: "c1", op: "update", itemId: run.itemIds[0]!, fields: { due: "2026-11-06" } },
    ];
    planner(ctx).publish();
    await markIs(ctx, "1 change", "Reschedule");
  },
);

step("its mark says so when the run proposes only a status update", async (ctx: PlannerWorld) => {
  const run = lastRun(ctx);
  run.status = "proposed";
  run.changes = [];
  run.health = "on-track";
  planner(ctx).publish();
  await markIs(ctx, "Status update", "Reschedule");
});

step("the work on {string} is done", async (ctx: PlannerWorld, title: string) => {
  const run = addRun(ctx, "Start work", [title], "done");
  run.kind = "work";
  planner(ctx).publish();
  await markIs(ctx, "Done");
});

step("its run is discarded", async (ctx: PlannerWorld) => {
  const state = planner(ctx);
  // The thread stays in the list once its run is gone.
  state.gone.push(...state.runs.splice(-1));
  state.publish();
  await settle(ctx);
});

step("its thread is listed with the mark {string}", (ctx: PlannerWorld, mark: string) =>
  markIs(ctx, mark),
);

// A work thread follows its task in the plan, and stops when it no longer shows one.

const planWatches = (ctx: PlannerWorld) =>
  mc(ctx)
    .topicWatchers()
    .filter((key) => key === "/planner/plan").length;

step(
  "the agent works on {string} in its thread, which shows the task above the conversation",
  async (ctx: PlannerWorld, title: string) => {
    const run = addRun(ctx, "Start work", [title], "running");
    run.kind = "work";
    await openRunThread(ctx, run);
    expect(String(findObject(ctx, "plannerHeaderTask").get("text"))).toContain("To do");
    expect(headerOf(ctx).title).toBe(title);
    expect(planWatches(ctx)).toBe(1);
  },
);

step("the user opens the thread of a run of {string}", async (ctx: PlannerWorld, label: string) => {
  const run = addRun(ctx, label, [], "running");
  await openRunThread(ctx, run);
});

step("the work on {string} is discarded", async (ctx: PlannerWorld, title: string) => {
  const state = planner(ctx);
  const id = itemNamed(ctx, title).id;
  const work = state.runs.filter((run) => run.kind === "work" && run.itemIds.includes(id));
  expect(work).toHaveLength(1);
  state.runs = state.runs.filter((run) => !work.includes(run));
  state.gone.push(...work);
  state.publish();
  await settle(ctx);
});

step("the header no longer follows the plan", async (ctx: PlannerWorld) => {
  await settle(ctx);
  expect(planWatches(ctx)).toBe(0);
  // What the plan publishes next draws no new watch of it.
  planner(ctx).publish();
  await settle(ctx);
  expect(planWatches(ctx)).toBe(0);
});
