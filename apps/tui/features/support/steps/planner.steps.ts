// The planner plugin's page in the terminal: its "Planner…" palette command opens the plan
// of a machine that runs the plugin, shown the way its saved views say (`sections/planner.ts`).
// The plugin's own proofs are the MC's; this plays its `plan` topic and the calls the page
// makes (`updateItem`, `moveToMilestone`, `saveView`).
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { scm } from "../gitWorld.ts";
import { fillField, mc, pageText, sectionState } from "../settingsWorld.ts";
import { pressKey, settle, type World } from "../world.ts";
import { command } from "./slice-repository.steps.ts";

interface Item {
  id: string;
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

interface Planner {
  items: Item[];
  views: View[];
  publish: () => void;
}

type PlannerWorld = World & { planner?: Planner };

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

const planner = (ctx: PlannerWorld) => {
  expect(ctx.planner, 'an MC running the plugin "planner"').toBeDefined();
  return ctx.planner!;
};
const itemNamed = (ctx: PlannerWorld, title: string) => {
  const item = planner(ctx).items.find((each) => each.title === title);
  expect(item, `no task "${title}" in the plan`).toBeDefined();
  return item!;
};
const viewNamed = (ctx: PlannerWorld, name: string) => {
  const found = planner(ctx).views.find((each) => each.name === name);
  expect(found, `no view "${name}"`).toBeDefined();
  return found!;
};
const add = (ctx: PlannerWorld, title: string, extra: Partial<Item> = {}) => {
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
    // The views a new plan starts with (`Plan.default_views/0`).
    views: [
      view("timeline", "Timeline", "gantt"),
      view("board", "Board", "board", { groupBy: "status" }),
      view("list", "All tasks", "list"),
    ],
    publish: () =>
      mc(ctx).emitPluginTopic("", "planner", "plan", {
        items: structuredClone(state.items),
        views: structuredClone(state.views),
        projects: [{ id: "api", title: "api", repository: "acme/api" }],
        today: "2026-10-20",
      }),
  };
  ctx.planner = state;
  state.publish();
  mc(ctx).pluginsOf = () => [{ id: "planner", enabled: true, status: "running" }];
  mc(ctx).on("plugins.call", (payload: { id: string; method: string; input: any }) => {
    expect(payload.id).toBe("planner");
    const { method, input } = payload;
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
      case "saveView":
        state.views = state.views.map((each) => (each.id === input.view.id ? input.view : each));
        state.publish();
        return { view: input.view };
      default:
        throw new Error(`the planner fake has no ${method}`);
    }
    state.publish();
    return { item: structuredClone(item) };
  });
});

// The page: walk the selection with ↑/↓ as a user would, to the row `wanted` picks.
type Row = { readonly id: string; readonly text: string };
async function walkTo(ctx: World, wanted: (row: Row) => boolean, what: string) {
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

async function choose(ctx: World, label: string) {
  await walkTo(ctx, isLabelled(label), `row "${label}"`);
  await pressKey(ctx, "Enter");
  await settle(ctx);
}

/** "the user opens {string}" (files.steps.ts) opens a planner view by name when a plan is seeded. */
export function plannerViewOpener(ctx: PlannerWorld, name: string) {
  return ctx.planner ? () => openView(ctx, name) : undefined;
}

/** The palette's "Planner…", then the view picked from the page's list of views. */
async function openView(ctx: PlannerWorld, name: string) {
  planner(ctx);
  if (!ctx.host || sectionState(ctx)?.id !== "planner") await command(ctx, "Planner…");
  expect(sectionState(ctx).id).toBe("planner");
  await walkTo(ctx, (row) => row.id === `view:${viewNamed(ctx, name).id}`, `view "${name}"`);
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(sectionState(ctx).rows.find((row) => row.selected)?.text).toContain("shown");
}

async function openTask(ctx: PlannerWorld, title: string) {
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
