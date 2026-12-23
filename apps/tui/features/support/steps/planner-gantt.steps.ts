// The planner's Gantt chart in the terminal (`sections/plannerGantt.ts`): a text chart, one row
// a task, bars over a date axis, ◆ for a dated milestone and │/▼ for today. A bar is dragged
// with the mouse: by its last cell its end, else the whole task (planning/planner.feature).
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { fillField, pageText, sectionState } from "../settingsWorld.ts";
import { statusText } from "../gitWorld.ts";
import { pressKey, settle, snapshot } from "../world.ts";
import {
  add,
  addRun,
  callsTo,
  choose,
  itemNamed,
  openPlanner,
  openView,
  planner,
  walkTo,
  type PlannerWorld,
} from "./planner.steps.ts";

const DAY = 86_400_000;
const shift = (date: string, days: number) =>
  new Date(Date.parse(date) + days * DAY).toISOString().slice(0, 10);

/** The chart's line for a task: from its title to the end of the row. */
const lineOf = (ctx: PlannerWorld, title: string) => {
  const line = sectionState(ctx).lines.find((each) => each.trim().startsWith(`${title} `));
  expect(line, `no line for "${title}" on the page:\n${pageText(ctx)}`).toBeDefined();
  return line!;
};
const barOf = (line: string) => line.slice(line.indexOf("  ") + 2);

step(
  "the plan has the milestone {string} due {int} days after its baseline",
  (ctx: PlannerWorld, title: string, days: number) => {
    const due = "2026-10-20";
    add(ctx, title, {
      kind: "milestone",
      due,
      baseline: { due: shift(due, -days) },
    });
  },
);
step("the chart reaches back to the baseline of {string}", (ctx: PlannerWorld, title: string) => {
  const baseline = itemNamed(ctx, title).baseline!.due!;
  const range = /of (\d{4}-\d\d-\d\d) to (\d{4}-\d\d-\d\d)/.exec(pageText(ctx));
  expect(range, `no range on the page:\n${pageText(ctx)}`).not.toBeNull();
  expect(range![1]! <= baseline).toBe(true);
  // Reaching back far is not drawing it all: the page holds one window of cells.
  expect(barOf(lineOf(ctx, title)).length).toBeLessThanOrEqual(70);
});

step(
  /^the plan has "([^"]*)" from "([^"]*)" to "([^"]*)", "([^"]*)" waiting for it, and the milestone "([^"]*)"$/,
  (
    ctx: PlannerWorld,
    first: string,
    start: string,
    due: string,
    second: string,
    milestone: string,
  ) => {
    add(ctx, first, { start, due });
    add(ctx, second, {
      start: shift(due, 6),
      due: shift(due, 10),
      after: [itemNamed(ctx, first).id],
    });
    add(ctx, milestone, { kind: "milestone", due: shift(due, 14) });
  },
);
step(
  "{string} and {string} are bars on the timeline with an arrow from {string} to {string}",
  (ctx: PlannerWorld, first: string, second: string, from: string, to: string) => {
    for (const title of [first, second]) expect(lineOf(ctx, title)).toMatch(/[█▒]/);
    expect(lineOf(ctx, from)).toContain("┐");
    expect(lineOf(ctx, to)).toContain("►");
  },
);
step("{string} is a milestone marker and today is marked", (ctx: PlannerWorld, title: string) => {
  expect(lineOf(ctx, title)).toContain("◆");
  expect(pageText(ctx)).toContain("▼");
});

step("the plan has the milestone {string} without a due date", (ctx: PlannerWorld, title: string) =>
  add(ctx, title, { kind: "milestone", due: null }),
);
step("{string} is listed with no marker on the timeline", (ctx: PlannerWorld, title: string) => {
  expect(barOf(lineOf(ctx, title))).not.toContain("◆");
});

step(
  "the plan has {string} from {string} to {string}",
  (ctx: PlannerWorld, title: string, start: string, due: string) => add(ctx, title, { start, due }),
);
/** Where the task's bar is on screen: its row, and the columns of its first and last cell. */
export async function barOnScreen(ctx: PlannerWorld, title: string) {
  const screen = await snapshot(ctx);
  const rows = screen.split("\n");
  const y = rows.findIndex((row) => row.includes(`${title.padEnd(26)}`));
  expect(y, `no chart line for "${title}" on screen:\n${screen}`).toBeGreaterThanOrEqual(0);
  const cells = rows[y]!.indexOf(title.padEnd(26)) + 26;
  const bar = /[█▒]+|◆/.exec(rows[y]!.slice(cells));
  expect(bar, `no bar of "${title}" on screen:\n${screen}`).not.toBeNull();
  const first = cells + bar!.index;
  return { y, first, last: first + bar![0].length - 1 };
}

export async function drag(ctx: PlannerWorld, y: number, from: number, to: number) {
  await ctx.app!.mockMouse.drag(from, y, to, y);
  await settle(ctx);
}

/** Sets the open view to a cell a day, so that a drag counts days. */
export async function zoomToDays(ctx: PlannerWorld) {
  await choose(ctx, "Edit view…");
  await choose(ctx, "Zoom");
  await choose(ctx, "Days");
  await pressKey(ctx, "Escape");
  await settle(ctx);
}

step(
  "the user drags the bar of {string} one week later on the {string}",
  async (ctx: PlannerWorld, title: string, view: string) => {
    await openView(ctx, view);
    await zoomToDays(ctx);
    const bar = await barOnScreen(ctx, title);
    await drag(ctx, bar.y, bar.first, bar.first + 7);
    expect(callsTo(ctx, "updateItem")).toHaveLength(1);
  },
);
step(
  "{string} is moved to {string} to {string}",
  (ctx: PlannerWorld, title: string, start: string, due: string) => {
    const item = itemNamed(ctx, title);
    expect([item.start, item.due]).toEqual([start, due]);
  },
);
step(
  "the user drags the end of the bar of {string} to {string}",
  async (ctx: PlannerWorld, title: string, date: string) => {
    await openView(ctx, "Timeline");
    await zoomToDays(ctx);
    const item = itemNamed(ctx, title);
    const { start } = item;
    const bar = await barOnScreen(ctx, title);
    const days = (Date.parse(date) - Date.parse(item.due!)) / DAY;
    await drag(ctx, bar.y, bar.last, bar.last + days);
    // The end alone was dragged.
    expect(itemNamed(ctx, title).start).toBe(start);
    expect(callsTo(ctx, "updateItem").map((call) => call.input.fields)).toEqual([{ due: date }]);
  },
);
step("{string} ends on {string}", (ctx: PlannerWorld, title: string, date: string) => {
  expect(itemNamed(ctx, title).due).toBe(date);
});

step(
  "the run of {string} proposes moving {string} to end on {string}",
  async (ctx: PlannerWorld, label: string, title: string, due: string) => {
    if (!planner(ctx).items.some((each) => each.title === title))
      add(ctx, title, { start: "2026-10-21", due: "2026-10-30" });
    const run = addRun(ctx, label, [title], "proposed");
    run.changes = [{ id: "c1", op: "update", itemId: itemNamed(ctx, title).id, fields: { due } }];
    planner(ctx).publish();
    await settle(ctx);
  },
);
step("the user opens the run on the {string} tab", async (ctx: PlannerWorld, tab: string) => {
  expect(tab).toBe("Planner");
  await openPlanner(ctx);
  await choose(ctx, "Runs…");
  await walkTo(ctx, (row) => row.id.startsWith("run:"), "a run");
  await pressKey(ctx, "Enter");
  await settle(ctx);
});
step(
  "the bar {string} would have is drawn beside its current one",
  (ctx: PlannerWorld, title: string) => {
    const lines = sectionState(ctx).lines;
    const at = lines.findIndex((each) => each.trim().startsWith(`${title} `));
    expect(at, `no bar of "${title}":\n${pageText(ctx)}`).toBeGreaterThanOrEqual(0);
    expect(lines[at]).toMatch(/[█▒]/);
    expect(lines[at + 1]).toContain("would be");
    expect(lines[at + 1]).toContain("░");
  },
);
step("the run list counts only the changes the user keeps", (ctx: PlannerWorld) => {
  expect(sectionState(ctx).rows.find((row) => row.id === "state")?.text).toContain("1 change");
});
step("the user can dismiss the change, apply the run or discard it", async (ctx: PlannerWorld) => {
  const ids = sectionState(ctx).rows.map((row) => row.id);
  expect(ids).toContain("apply");
  expect(ids).toContain("discard");
  await walkTo(ctx, (row) => row.id === "change:c1", "the change");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(callsTo(ctx, "dismissChange")).toHaveLength(1);
  // Dismissed, the run proposes nothing and the chart no longer draws it.
  expect(sectionState(ctx).rows.find((row) => row.id === "state")?.text).not.toContain("1 change");
  expect(pageText(ctx)).not.toContain("would be");
});

step("the user links it to {string}", async (ctx: PlannerWorld, text: string) => {
  await choose(ctx, "Link a pull request…");
  await fillField(ctx, text);
});
step(
  /^the MC is asked to link "([^"]*)" to #(\d+) of "([^"]*)" at "([^"]*)"$/,
  (ctx: PlannerWorld, title: string, number: string, repository: string, url: string) => {
    const [call] = callsTo(ctx, "link");
    expect(call?.input).toEqual({
      itemId: itemNamed(ctx, title).id,
      pullRequest: { repository, number: Number(number), url },
    });
  },
);
step("the user enters {string} to link", async (ctx: PlannerWorld, text: string) => {
  await choose(ctx, "Link a pull request…");
  if (text !== "") await ctx.app!.typeText(text);
});
step("the user presses Enter in the link field", async (ctx: PlannerWorld) => {
  await pressKey(ctx, "Enter");
  await settle(ctx);
});
step("the pull request cannot be linked", (ctx: PlannerWorld) => {
  expect(callsTo(ctx, "link")).toHaveLength(0);
  expect(statusText(ctx)).toContain("cannot be linked");
});
