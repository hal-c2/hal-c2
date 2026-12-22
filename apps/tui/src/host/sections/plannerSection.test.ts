import { describe, expect, test } from "bun:test";

import type { SectionHost } from "../settingsSections.ts";
import { plannerSection } from "./planner.ts";
import { SLIDE } from "./plannerGantt.ts";

// A host whose `run` call and `runs` topic the test delivers in either order.
function harness() {
  const selected: string[] = [];
  let topic: ((value: unknown) => void) | null = null;
  let reply: ((value: unknown) => void) | null = null;
  const host = {
    client: {
      subscribePluginTopic: (_id: string, name: string, on: (value: unknown) => void) => {
        if (name === "runs") topic = on;
        else
          on({
            views: [{ id: "v", name: "V", layout: "list" }],
            items: [],
            actions: [{ id: "go", label: "Go", scope: "plan" }],
          });
        return () => {};
      },
      mcCall: (_method: string, input: { method: string }) =>
        input.method === "run"
          ? new Promise((resolve) => (reply = resolve))
          : Promise.resolve(undefined),
    },
    refresh: () => {},
    select: (id: string) => selected.push(id),
    status: () => {},
    track: <T>(promise: T) => promise,
  } as unknown as SectionHost;
  const section = plannerSection(host);
  section.open?.({});
  return {
    section,
    selected,
    reply: (value: unknown) => reply?.(value),
    topic: (value: unknown) => topic?.(value),
  };
}

const proposed = {
  id: "r1",
  label: "Go",
  status: "proposed",
  itemIds: [],
  changes: [{ op: "remove", itemId: "x" }],
};

describe("starting an action", () => {
  test("the run page survives a reply that beats the runs topic", async () => {
    const h = harness();
    const actions = h.section
      .page()
      .items.find((item) => item.kind === "row" && item.id === "actions");
    if (actions?.kind === "row") actions.run?.();
    const row = h.section
      .page()
      .items.find((item) => item.kind === "row" && item.id === "action:go");
    if (row?.kind !== "row") throw new Error("no action row");
    row.run?.();
    h.reply({ run: { id: "r1" } });
    await Promise.resolve();
    await Promise.resolve();
    // Not published yet: the page waits instead of falling back to the plan.
    expect(h.section.page().title).toBe("Run");
    h.topic({ runs: [proposed] });
    expect(h.section.page().title).toBe("Run · Go");
    // A proposal has an apply row, so that is what it selects.
    expect(h.selected.at(-1)).toBe("apply");
  });

  test("a run with nothing to apply selects discard", async () => {
    const h = harness();
    const actions = h.section
      .page()
      .items.find((item) => item.kind === "row" && item.id === "actions");
    if (actions?.kind === "row") actions.run?.();
    h.topic({ runs: [{ ...proposed, status: "queued", changes: [] }] });
    const row = h.section
      .page()
      .items.find((item) => item.kind === "row" && item.id === "action:go");
    if (row?.kind !== "row") throw new Error("no action row");
    row.run?.();
    h.reply({ run: { id: "r1" } });
    await Promise.resolve();
    await Promise.resolve();
    expect(h.selected.at(-1)).toBe("discard");
  });
});

// A gantt long enough that the window has room to slide, opened on today.
function gantt() {
  const plan = {
    today: "2026-10-20",
    views: [
      { id: "w", name: "W", layout: "gantt", zoom: "week" },
      { id: "m", name: "M", layout: "gantt", zoom: "month" },
      { id: "w2", name: "W2", layout: "gantt", zoom: "week" },
    ],
    items: [
      { id: "t", title: "T", kind: "task", status: "todo", after: [], start: "2026-01-05" },
      { id: "u", title: "U", kind: "task", status: "todo", after: [], due: "2027-08-30" },
    ],
    actions: [],
  };
  const section = plannerSection({
    client: {
      subscribePluginTopic: (_id: string, name: string, on: (value: unknown) => void) => {
        if (name !== "runs") on(plan);
        return () => {};
      },
      mcCall: () => Promise.resolve(undefined),
    },
    refresh: () => {},
    select: () => {},
    status: () => {},
    track: <T>(promise: T) => promise,
  } as unknown as SectionHost);
  section.open?.({});
  const row = (id: string) => {
    const found = section.page().items.find((item) => item.kind === "row" && item.id === id);
    if (found?.kind !== "row") throw new Error(`no row ${id}`);
    found.run?.();
  };
  const range = () => {
    const note = section.page().items.find((item) => item.kind === "note");
    const shown =
      note?.kind === "note" ? /^Showing (\S+) to (\S+) of (\S+) to (\S+)/.exec(note.text) : null;
    if (!shown) throw new Error("no range note");
    return { from: shown[1]!, to: shown[2]!, first: shown[3]!, last: shown[4]! };
  };
  const slide = (action: "section.scrollLeft" | "section.scrollRight") =>
    section.dispatch?.(action, {});
  // The client paints the page before any key reaches it.
  range();
  return { section, row, range, slide };
}

const days = (from: string, to: string) => (Date.parse(to) - Date.parse(from)) / 86_400_000;

describe("sliding the gantt window", () => {
  test("← and → move the window by one slide of cells", () => {
    const g = gantt();
    const start = g.range();
    expect(g.slide("section.scrollRight")).toBe(true);
    const right = g.range();
    // Weeks are two days a cell.
    expect(days(start.from, right.from)).toBe(SLIDE * 2);
    expect(g.slide("section.scrollLeft")).toBe(true);
    expect(g.range().from).toBe(start.from);
    expect(g.slide("section.scrollLeft")).toBe(true);
    expect(days(g.range().from, start.from)).toBe(SLIDE * 2);
  });

  test("the window stops at both edges", () => {
    const g = gantt();
    for (let n = 0; n < 200; n++) g.slide("section.scrollLeft");
    const first = g.range();
    expect(first.from).toBe(first.first);
    g.slide("section.scrollLeft");
    expect(g.range().from).toBe(first.first);
    // Pressing past the edge stored nothing: one → leaves it at once.
    g.slide("section.scrollRight");
    expect(g.range().from).not.toBe(first.first);
    for (let n = 0; n < 200; n++) g.slide("section.scrollLeft");
    for (let n = 0; n < 400; n++) g.slide("section.scrollRight");
    const end = g.range();
    // The last window ends on or past the chart's last day, and more sliding adds nothing.
    expect(Date.parse(end.to)).toBeGreaterThanOrEqual(Date.parse(end.last));
    g.slide("section.scrollRight");
    expect(g.range().from).toBe(end.from);
    // ...and one ← leaves the end at once.
    g.slide("section.scrollLeft");
    expect(g.range().from).not.toBe(end.from);
  });

  test("a zoom change opens the window on today again", () => {
    const g = gantt();
    const opened = g.range();
    for (let n = 0; n < 5; n++) g.slide("section.scrollRight");
    expect(g.range().from).not.toBe(opened.from);
    g.row("edit");
    g.row("zoom");
    g.row("choice:month");
    g.section.back?.();
    const zoomed = g.range();
    // Months: seven days a cell, so a fresh window is not the slid one carried over.
    const fresh = gantt();
    fresh.row("view:m");
    expect(zoomed.from).toBe(fresh.range().from);
  });

  test("another view opens the window on its own start", () => {
    const g = gantt();
    for (let n = 0; n < 5; n++) g.slide("section.scrollRight");
    const slid = g.range().from;
    g.row("view:m");
    const fresh = gantt();
    fresh.row("view:m");
    expect(g.range().from).toBe(fresh.range().from);
    g.row("view:w");
    expect(g.range().from).not.toBe(slid);
    expect(g.range().from).toBe(gantt().range().from);
  });

  test("another view with the same filter, sort, zoom and lines opens on its start too", () => {
    const g = gantt();
    const opened = g.range().from;
    for (let n = 0; n < 5; n++) g.slide("section.scrollRight");
    expect(g.range().from).not.toBe(opened);
    g.row("view:w2");
    expect(g.range().from).toBe(opened);
  });

  test("with a pane, choice, edit page or task open ←/→ are left to the page's own scroll", () => {
    const opens: Array<[string, (g: ReturnType<typeof gantt>) => void]> = [
      ["pane", (g) => g.row("actions")],
      ["edit page", (g) => g.row("edit")],
      [
        "choice",
        (g) => {
          g.row("edit");
          g.row("layout");
        },
      ],
      ["task", (g) => g.row("task::t")],
    ];
    for (const [name, open] of opens) {
      const g = gantt();
      const before = g.range();
      open(g);
      expect([name, g.slide("section.scrollRight")]).toEqual([name, false]);
      expect([name, g.slide("section.scrollLeft")]).toEqual([name, false]);
      while (g.section.back?.() === true);
      expect([name, g.range().from]).toEqual([name, before.from]);
    }
  });
});
