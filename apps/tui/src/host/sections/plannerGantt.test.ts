import { expect, test } from "bun:test";

import { chartOf, clampLeft, gantt, rangeText, startCell, WINDOW } from "./plannerGantt.ts";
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
