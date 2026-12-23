import { expect, test } from "bun:test";

import {
  cellOf,
  chartOf,
  clampLeft,
  dayOf,
  dragDates,
  dragKind,
  gantt,
  rangeText,
  startCell,
  WINDOW,
} from "./plannerGantt.ts";
import { pullRequestRef } from "./plannerView.ts";

const item = (id: string, extra: Record<string, unknown> = {}) =>
  ({ id, title: id, kind: "task", status: "todo", after: [], ...extra }) as any;

test("the chart reaches back to a distant baseline but draws only a window", () => {
  const plan = {
    today: "2026-10-20",
    items: [item("a", { kind: "milestone", due: "2026-10-20", baseline: { due: "2026-04-03" } })],
  } as any;
  const chart = chartOf(plan, "week");
  expect(chart.first).toBeLessThanOrEqual(Date.parse("2026-04-03") / 86_400_000);
  const drawn = gantt(plan, plan.items, { zoom: "week", dependencies: true, left: 0 });
  expect(drawn.lines[0]!.text.length).toBeLessThan(40 + WINDOW);
});

test("the window stays inside the chart", () => {
  const plan = {
    today: "2026-10-20",
    items: [item("a", { start: "2026-10-21", due: "2026-10-30" })],
  } as any;
  const chart = chartOf(plan, "day");
  expect(clampLeft(chart, -5)).toBe(0);
  expect(clampLeft(chart, 99999)).toBe(Math.max(0, chart.cells - WINDOW));
  expect(startCell(plan, chart)).toBeGreaterThanOrEqual(0);
});

test("pull request references", () => {
  expect(pullRequestRef("acme/other#12")).toMatchObject({ repository: "acme/other", number: 12 });
  expect(pullRequestRef("https://github.example.com:8443/acme/other/pull/12/files")).toMatchObject({
    repository: "acme/other",
    number: 12,
  });
  for (const bad of [
    "https://x.com/a/b/issues/1",
    "https://x.com/a/b/pull/012",
    "acme/..#12",
    "ftp://x.com/a/b/pull/1",
  ])
    expect(pullRequestRef(bad)).toBeNull();
});

test("the legend names every mark the chart draws", () => {
  const plan = { today: "2026-10-20", items: [item("a", { due: "2026-10-30" })] } as any;
  const legend = rangeText(chartOf(plan, "week"), 0);
  for (const mark of [
    "█ done",
    "▒ to do",
    "░ proposed",
    "◆ milestone",
    "▼ today",
    "┐┊└─► waits for",
  ])
    expect(legend).toContain(mark);
});

test("a press drags the end from a bar's last cell, the whole bar elsewhere", () => {
  const task = item("a", { start: "2026-10-21", due: "2026-10-30" });
  const chart = chartOf({ today: "2026-10-20", items: [task] } as any, "day");
  const from = cellOf(chart, dayOf("2026-10-21")!);
  const to = cellOf(chart, dayOf("2026-10-30")!);
  expect(dragKind(chart, task, from - 1)).toBeNull();
  expect(dragKind(chart, task, from)).toBe("move");
  expect(dragKind(chart, task, to - 1)).toBe("move");
  expect(dragKind(chart, task, to)).toBe("end");
  expect(dragKind(chart, task, to + 1)).toBeNull();
  // One cell, one date or a milestone: there is no end to drag apart from the bar.
  for (const other of [
    item("b", { start: "2026-10-21", due: "2026-10-21" }),
    item("c", { due: "2026-10-21" }),
    item("d", { start: "2026-10-21" }),
    item("e", { kind: "milestone", start: "2026-10-01", due: "2026-10-21" }),
  ])
    expect(dragKind(chart, other, from)).toBe("move");
});

test("a drag shifts the dates a task has, and an end never to before its start", () => {
  const task = item("a", { start: "2026-10-21", due: "2026-10-30" });
  expect(dragDates(task, "move", 7)).toEqual({ start: "2026-10-28", due: "2026-11-06" });
  expect(dragDates(task, "end", 4)).toEqual({ due: "2026-11-03" });
  expect(dragDates(task, "end", -60)).toEqual({ due: "2026-10-21" });
  expect(dragDates(item("b", { due: "2026-10-21" }), "move", -1)).toEqual({ due: "2026-10-20" });
  expect(dragDates(item("c", { start: "2026-10-21" }), "move", 1)).toEqual({ start: "2026-10-22" });
  expect(dragDates(item("d", { kind: "milestone", due: "2026-10-21" }), "move", 2)).toEqual({
    due: "2026-10-23",
  });
  // Nothing to save.
  expect(dragDates(task, "move", 0)).toBeNull();
  expect(dragDates(item("e", { start: "2026-10-21", due: "2026-10-21" }), "end", -3)).toBeNull();
  expect(dragDates(item("f", { due: "2026-10-21" }), "end", 3)).toBeNull();
});

test("a bar moves by the cells dragged at every zoom, on the chart it was drawn on", () => {
  const task = item("a", { start: "2026-10-21", due: "2026-10-30" });
  const plan = { today: "2026-10-20", items: [task] } as any;
  for (const zoom of ["day", "week", "month", "quarter"])
    for (const cells of [-9, -1, 1, 9]) {
      const chart = chartOf(plan, zoom);
      const moved = { ...task, ...dragDates(task, "move", cells * chart.cell) };
      const after = chartOf({ ...plan, items: [moved] }, zoom, [], chart.first);
      // The grid holds, so the start is exactly `cells` from where it was on screen.
      expect(
        cellOf(after, dayOf(moved.start)!) -
          cellOf(after, chart.first) -
          cellOf(chart, dayOf(task.start)!),
      ).toBe(cells);
      expect(after.first).toBeLessThanOrEqual(dayOf(moved.start)! - 14);
    }
});
