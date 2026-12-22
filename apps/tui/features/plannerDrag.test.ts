// Dragging a planner bar with the mouse, against the shell and the planner scenarios' fake MC:
// what `planning/planner.feature` leaves out (`sections/plannerGantt.ts` for the arithmetic).
import { afterEach, describe, expect, test } from "bun:test";

import { matchStep } from "./steps.ts";
import { statusText } from "./support/gitWorld.ts";
import { fillField, mc, sectionState } from "./support/settingsWorld.ts";
import { barOnScreen, zoomToDays } from "./support/steps/planner-gantt.steps.ts";
import {
  add,
  callsTo,
  itemNamed,
  openTask,
  openView,
  planner,
  type PlannerWorld,
  walkTo,
} from "./support/steps/planner.steps.ts";
import { pressKey, settle, snapshot } from "./support/world.ts";

const cleanups: Array<() => unknown> = [];
afterEach(async () => {
  for (const cleanup of cleanups.splice(0).toReversed()) await cleanup();
});

/** The Timeline at a cell a day, on a terminal wide enough for the whole window. */
async function timeline(tasks: Record<string, Record<string, unknown>>, scopes?: string[]) {
  const ctx = { tags: [], cleanups, columns: 140 } as unknown as PlannerWorld;
  const running = matchStep('an MC running the plugin "planner"')!;
  await running.fn(ctx, ...running.args);
  for (const [title, extra] of Object.entries(tasks)) add(ctx, title, extra);
  if (scopes) mc(ctx).sessionScopes = scopes;
  await openView(ctx, "Timeline");
  await zoomToDays(ctx);
  return ctx;
}

const press = async (ctx: PlannerWorld, x: number, y: number) => {
  await ctx.app!.mockMouse.pressDown(x, y);
  await settle(ctx);
};
/** Move the held button, as a terminal reports it: a cell at a time. */
const moveTo = async (ctx: PlannerWorld, x: number, y: number) => {
  await ctx.app!.mockMouse.moveTo(x, y);
  await settle(ctx);
};
const release = async (ctx: PlannerWorld, x: number, y: number) => {
  await ctx.app!.mockMouse.release(x, y);
  await settle(ctx);
};
const drag = async (ctx: PlannerWorld, from: number, to: number, y: number) => {
  await press(ctx, from, y);
  await moveTo(ctx, to, y);
  await release(ctx, to, y);
};
const saved = (ctx: PlannerWorld) => callsTo(ctx, "updateItem").map((call) => call.input.fields);
const API = { start: "2026-10-21", due: "2026-10-30" };

describe("dragging a bar", () => {
  test("previews where it will land and saves once, on release", async () => {
    const ctx = await timeline({ API });
    const before = await barOnScreen(ctx, "API");
    await press(ctx, before.first + 2, before.y);
    for (const step of [3, 4, 5]) await moveTo(ctx, before.first + step, before.y);
    expect(await barOnScreen(ctx, "API")).toMatchObject({
      first: before.first + 3,
      last: before.last + 3,
    });
    expect(saved(ctx)).toEqual([]);
    await release(ctx, before.first + 5, before.y);
    expect(saved(ctx)).toEqual([{ start: "2026-10-24", due: "2026-11-02" }]);
  });

  test("Escape or a release where it started saves nothing", async () => {
    const ctx = await timeline({ API });
    const before = await barOnScreen(ctx, "API");
    await press(ctx, before.first, before.y);
    await moveTo(ctx, before.first + 4, before.y);
    await pressKey(ctx, "Escape");
    await settle(ctx);
    expect(await barOnScreen(ctx, "API")).toEqual(before);
    await release(ctx, before.first + 4, before.y);
    // Escape ended the drag and nothing else: the chart is still up.
    expect(sectionState(ctx).title).toStartWith("Planner");
    await press(ctx, before.first, before.y);
    await moveTo(ctx, before.first + 4, before.y);
    await moveTo(ctx, before.first, before.y);
    await release(ctx, before.first, before.y);
    expect(saved(ctx)).toEqual([]);
    expect(await barOnScreen(ctx, "API")).toEqual(before);
    expect(sectionState(ctx).title).not.toBe("Planner · API");
  });

  test("a click that does not move opens the task, on the bar and off it", async () => {
    for (const offset of [2, -30]) {
      const ctx = await timeline({ API });
      const bar = await barOnScreen(ctx, "API");
      await press(ctx, bar.first + offset, bar.y);
      await release(ctx, bar.first + offset, bar.y);
      expect(sectionState(ctx).title).toBe("Planner · API");
      expect(saved(ctx)).toEqual([]);
      for (const cleanup of cleanups.splice(0).toReversed()) await cleanup();
    }
  });

  test("another button does not drag: it opens the task, as a click does", async () => {
    const ctx = await timeline({ API });
    const bar = await barOnScreen(ctx, "API");
    await ctx.app!.mockMouse.pressDown(bar.first, bar.y, 2);
    await settle(ctx);
    expect(sectionState(ctx).title).toBe("Planner · API");
    expect(saved(ctx)).toEqual([]);
  });

  test("a click still runs a row on a page with nothing to drag", async () => {
    const ctx = await timeline({ API });
    await openView(ctx, "Board");
    const lines = (await snapshot(ctx)).split("\n");
    const y = lines.findIndex((line) => line.includes("API"));
    await press(ctx, lines[y]!.indexOf("API"), y);
    expect(sectionState(ctx).draggable).toBe(false);
    expect(sectionState(ctx).title).toBe("Planner · API");
  });

  test("the end drag stops at the start", async () => {
    const ctx = await timeline({ API });
    const bar = await barOnScreen(ctx, "API");
    await drag(ctx, bar.last, bar.first - 6, bar.y);
    expect(saved(ctx)).toEqual([{ due: "2026-10-21" }]);
  });

  test("a one-cell bar is moved", async () => {
    const ctx = await timeline({ Day: { start: "2026-10-21", due: "2026-10-21" } });
    const bar = await barOnScreen(ctx, "Day");
    expect(bar.first).toBe(bar.last);
    await drag(ctx, bar.first, bar.first + 2, bar.y);
    expect(saved(ctx)).toEqual([{ start: "2026-10-23", due: "2026-10-23" }]);
  });

  test("a task with one date, and a milestone, move the date they have", async () => {
    const ctx = await timeline({
      Due: { due: "2026-10-22" },
      Start: { start: "2026-10-24" },
      Beta: { kind: "milestone", due: "2026-10-26" },
    });
    for (const title of ["Due", "Start", "Beta"]) {
      const bar = await barOnScreen(ctx, title);
      await drag(ctx, bar.first, bar.first + 1, bar.y);
    }
    expect(saved(ctx)).toEqual([
      { due: "2026-10-23" },
      { start: "2026-10-25" },
      { due: "2026-10-27" },
    ]);
  });

  test("a bar cut off by the window's edge is moved from its last cell in view", async () => {
    const ctx = await timeline({ Long: { start: "2026-10-21", due: "2027-03-01" } });
    const bar = await barOnScreen(ctx, "Long");
    await drag(ctx, bar.last, bar.last - 2, bar.y);
    expect(saved(ctx)).toEqual([{ start: "2026-10-19", due: "2027-02-27" }]);
  });

  test("the window stays put when the drag moves the chart's earliest date", async () => {
    const ctx = await timeline({ API });
    const axis = () => sectionState(ctx).lines.find((line) => line.includes("Task"))!;
    const shown = axis();
    const bar = await barOnScreen(ctx, "API");
    await drag(ctx, bar.first, bar.first - 6, bar.y);
    expect(axis()).toBe(shown);
    expect((await barOnScreen(ctx, "API")).first).toBe(bar.first - 6);
  });

  test("a drag that leaves the chart is still followed", async () => {
    const ctx = await timeline({ API, Other: API });
    const bar = await barOnScreen(ctx, "API");
    await press(ctx, bar.first + 3, bar.y);
    // Down onto another row, then out over the sidebar, then released there.
    await moveTo(ctx, bar.first + 4, bar.y + 1);
    await moveTo(ctx, 2, bar.y + 3);
    await release(ctx, 2, bar.y + 3);
    expect(callsTo(ctx, "updateItem").map((call) => call.input.id)).toEqual([
      itemNamed(ctx, "API").id,
    ]);
  });

  test("a save the MC refuses puts the bar back and says why", async () => {
    const ctx = await timeline({ API });
    const before = await barOnScreen(ctx, "API");
    // An MC that keeps the save waiting, then refuses it.
    let refuse!: (error: Error) => void;
    mc(ctx).on("plugins.call", () => new Promise((_, reject) => (refuse = reject)));
    ctx.held = 1;
    await drag(ctx, before.first, before.first + 5, before.y);
    // Still where it was dropped while the MC has not answered.
    expect((await barOnScreen(ctx, "API")).first).toBe(before.first + 5);
    refuse(new Error("The plan is locked."));
    ctx.held = 0;
    await settle(ctx);
    expect(await barOnScreen(ctx, "API")).toEqual(before);
    expect(statusText(ctx)).toContain("The plan is locked.");
  });

  test("a session that may only read drags nothing", async () => {
    const ctx = await timeline({ API }, ["orchestration:read"]);
    const before = await barOnScreen(ctx, "API");
    await press(ctx, before.first, before.y);
    for (const step of [3, 4, 5]) await moveTo(ctx, before.first + step, before.y);
    expect(await barOnScreen(ctx, "API")).toEqual(before);
    // Told once, when the drag ends, not at every cell of it.
    expect(statusText(ctx)).not.toContain("only read");
    await release(ctx, before.first + 5, before.y);
    expect(saved(ctx)).toEqual([]);
    expect(statusText(ctx)).toContain("only read");
  });

  test("a task changed elsewhere mid-drag takes the drag from its new dates", async () => {
    const ctx = await timeline({ API });
    const bar = await barOnScreen(ctx, "API");
    await press(ctx, bar.first, bar.y);
    await moveTo(ctx, bar.first + 2, bar.y);
    Object.assign(itemNamed(ctx, "API"), { start: "2026-10-27", due: "2026-10-31" });
    planner(ctx).publish();
    await settle(ctx);
    // The preview follows: the new dates, two days on.
    expect(await barOnScreen(ctx, "API")).toMatchObject({
      first: bar.first + 8,
      last: bar.first + 12,
    });
    await release(ctx, bar.first + 2, bar.y);
    expect(saved(ctx)).toEqual([{ start: "2026-10-29", due: "2026-11-02" }]);
  });

  test("a task removed mid-drag is not saved", async () => {
    const ctx = await timeline({ API, Other: API });
    const bar = await barOnScreen(ctx, "API");
    await press(ctx, bar.first, bar.y);
    await moveTo(ctx, bar.first + 2, bar.y);
    planner(ctx).items = planner(ctx).items.filter((item) => item.title !== "API");
    planner(ctx).publish();
    await settle(ctx);
    await release(ctx, bar.first + 2, bar.y);
    expect(saved(ctx)).toEqual([]);
    expect(statusText(ctx)).toContain("gone");
  });
});

describe("the same from the keyboard", () => {
  for (const [row, dates] of [
    ["shift:later", { start: "2026-10-28", due: "2026-11-06" }],
    ["shift:earlier", { start: "2026-10-14", due: "2026-10-23" }],
  ] as const)
    test(`the task's ${row} row moves the bar a week`, async () => {
      const ctx = await timeline({ API });
      await openTask(ctx, "API");
      await walkTo(ctx, (each) => each.id === row, row);
      await pressKey(ctx, "Enter");
      await settle(ctx);
      expect(saved(ctx)).toEqual([dates]);
      expect(itemNamed(ctx, "API")).toMatchObject(dates);
    });

  test("the task's Due row moves the end alone", async () => {
    const ctx = await timeline({ API });
    await openTask(ctx, "API");
    await walkTo(ctx, (each) => each.id === "due", "the Due row");
    await pressKey(ctx, "Enter");
    await fillField(ctx, "2026-11-03");
    expect(saved(ctx)).toEqual([{ due: "2026-11-03" }]);
    expect(itemNamed(ctx, "API")).toMatchObject({ start: "2026-10-21", due: "2026-11-03" });
  });
});
