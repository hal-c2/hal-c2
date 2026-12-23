import { describe, expect, it } from "bun:test";

import {
  progressInput,
  columns,
  fieldText,
  groups,
  matches,
  moveCall,
  normal,
  slipText,
  tree,
  type Plan,
  type PlanItem,
} from "./plannerView.ts";

const item = (id: string, fields: Partial<PlanItem> = {}): PlanItem => ({
  id,
  title: id,
  status: "todo",
  ...fields,
});
const titles = (items: ReadonlyArray<PlanItem>) => items.map((each) => each.title);

describe("matches", () => {
  const filter = normal({ id: "v" }).filter;

  it("finds the text in the title, notes, owner and labels, ignoring case", () => {
    const task = item("Rate limits", { notes: "per key", owner: "dana", labels: ["backend"] });
    for (const text of ["LIMITS", "per key", "dana", "backend"])
      expect(matches(task, { ...filter, text })).toBe(true);
    expect(matches(task, { ...filter, text: "docs" })).toBe(false);
  });

  it("hides finished and dropped work when asked to", () => {
    const hideDone = { ...filter, hideDone: true };
    expect(matches(item("a", { status: "done" }), hideDone)).toBe(false);
    expect(matches(item("a", { status: "dropped" }), hideDone)).toBe(false);
    expect(matches(item("a", { status: "doing" }), hideDone)).toBe(true);
  });
});

describe("columns", () => {
  const plan: Plan = {
    items: [item("API"), item("Docs", { status: "dropped" }), item("Web", { status: "doing" })],
  };

  it("puts every task in one column when the board is not grouped", () => {
    const board = normal({ id: "b", layout: "board", groupBy: "none" });
    expect(columns(plan, board).map((column) => [column.label, titles(column.items)])).toEqual([
      ["All tasks", ["API", "Docs", "Web"]],
    ]);
  });

  it("has a column per state, dropped work included unless the filter leaves it out", () => {
    const board = normal({ id: "b", layout: "board", groupBy: "status" });
    expect(columns(plan, board).map((column) => column.label)).toEqual([
      "To do",
      "In progress",
      "Blocked",
      "Done",
      "Dropped",
    ]);
    expect(titles(columns(plan, board)[4]!.items)).toEqual(["Docs"]);
    const open = { ...board, filter: { ...board.filter, statuses: ["todo", "doing"] } };
    expect(columns(plan, open).map((column) => column.label)).not.toContain("Dropped");
  });
});

describe("groups", () => {
  it("groups by parent and by the milestone a task holds up, the ungrouped last", () => {
    const plan: Plan = {
      items: [
        item("API"),
        item("Routes", { parent: "API" }),
        item("Beta", { kind: "milestone", after: ["Routes"] }),
      ],
    };
    const byParent = groups(plan, normal({ id: "v", groupBy: "parent" }));
    expect(byParent.map((group) => [group.label, titles(group.items)])).toEqual([
      ["API", ["Routes"]],
      ["No parent", ["API", "Beta"]],
    ]);
    const byMilestone = groups(plan, normal({ id: "v", groupBy: "milestone" }));
    expect(byMilestone.map((group) => [group.label, titles(group.items)])).toEqual([
      ["Beta", ["Routes", "Beta"]],
      ["No milestone", ["API"]],
    ]);
  });
});

describe("tree", () => {
  it("lists subtasks under their parent, deeper by one", () => {
    const plan: Plan = { items: [item("Routes", { parent: "API", order: 0 }), item("API")] };
    expect(tree(plan, normal({ id: "v" })).map((row) => [row.item.title, row.depth])).toEqual([
      ["API", 0],
      ["Routes", 1],
    ]);
  });
});

describe("fieldText", () => {
  it("writes links, progress and projects as a card shows them", () => {
    const plan: Plan = { projects: [{ id: "api", title: "API server" }] };
    const task = item("a", {
      projectId: "api",
      progress: 40,
      issue: { number: 7 },
      pullRequests: [{ number: 9 }],
      threads: [{}, {}],
    });
    expect(fieldText(plan, task, "project")).toBe("API server");
    expect(fieldText(plan, task, "progress")).toBe("40%");
    expect(fieldText(plan, task, "links")).toBe("#7 · PR #9 · 2 threads");
    const url = "https://git.acme.dev/acme/app/-/merge_requests/9";
    const merge = item("b", { pullRequests: [{ number: 9, url }] });
    expect(fieldText(plan, merge, "links")).toBe("PR !9");
  });
});

describe("moveCall", () => {
  it("changes the field the board is grouped by", () => {
    expect(moveCall("status", item("API"), "todo", "doing")).toEqual({
      method: "updateItem",
      input: { id: "API", fields: { status: "doing" } },
    });
    expect(moveCall("parent", item("Routes"), "API", "")).toEqual({
      method: "updateItem",
      input: { id: "Routes", fields: { parent: null } },
    });
    expect(moveCall("label", item("a", { labels: ["x", "y"] }), "x", "z")).toEqual({
      method: "updateItem",
      input: { id: "a", fields: { labels: ["y", "z"] } },
    });
  });

  it("moves a task from one milestone to another", () => {
    expect(moveCall("milestone", item("API"), "beta", "launch")).toEqual({
      method: "moveToMilestone",
      input: { id: "API", from: "beta", to: "launch" },
    });
  });

  it("is no move to the same column, onto itself, of a milestone or when not grouped", () => {
    expect(moveCall("status", item("API"), "todo", "todo")).toBeNull();
    expect(moveCall("parent", item("API"), "", "API")).toBeNull();
    expect(moveCall("milestone", item("Beta", { kind: "milestone" }), "Beta", "x")).toBeNull();
    expect(moveCall("none", item("API"), "", "x")).toBeNull();
  });
});

describe("progressInput", () => {
  it("sets a whole number from 0 to 100, with or without a percent sign", () => {
    expect(progressInput("0")).toBe(0);
    expect(progressInput(" 80% ")).toBe(80);
    expect(progressInput("100")).toBe(100);
  });

  it("hands the task back to its subtasks when empty", () => {
    expect(progressInput("")).toBeNull();
    expect(progressInput("  ")).toBeNull();
  });

  it("is not a progress past 100, negative or fractional", () => {
    for (const text of ["101", "-1", "50.5", "half"]) expect(progressInput(text)).toBeUndefined();
  });
});

describe("slipText", () => {
  const task = (slip?: number | null) => ({ id: "a", title: "API", status: "todo", slip });

  it("says how many days a task ends before or after its baseline", () => {
    expect(slipText(task(3))).toBe("Ends 3 days after its baseline");
    expect(slipText(task(-3))).toBe("Ends 3 days before its baseline");
    expect(slipText(task(-1))).toBe("Ends 1 day before its baseline");
  });

  it("says nothing without a baseline or when on it", () => {
    for (const slip of [undefined, null, 0]) expect(slipText(task(slip))).toBeNull();
  });
});
