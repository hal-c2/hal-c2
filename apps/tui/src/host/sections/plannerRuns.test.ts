import { describe, expect, test } from "bun:test";

import {
  actionsFor,
  applyTracker,
  canApply,
  changedRuns,
  changeText,
  runLabel,
  runTasks,
  type Run,
} from "./plannerRuns.ts";

const item = (id: string, title: string, due: string) => ({
  id,
  title,
  status: "todo",
  due,
});

const run = (extra: Partial<Run> = {}): Run => ({
  id: "r1",
  label: "Reschedule",
  status: "proposed",
  itemIds: ["api"],
  changes: [{ op: "update", itemId: "api", fields: { due: "2026-11-06" } }],
  ...extra,
});

describe("runs", () => {
  test("a proposal says how many changes it still holds, or that it is a status update", () => {
    expect(runLabel(run())).toBe("1 change");
    expect(
      runLabel(
        run({
          changes: [
            { op: "remove", itemId: "a" },
            { op: "remove", itemId: "b" },
          ],
        }),
      ),
    ).toBe("2 changes");
    expect(runLabel(run({ changes: [], health: "at-risk" }))).toBe("Status update");
    expect(
      runLabel(
        run({ changes: [{ op: "remove", itemId: "a", dismissed: true }], health: "at-risk" }),
      ),
    ).toBe("Status update");
    expect(runLabel(run({ status: "applied" }))).toBe("Applied");
    expect(runLabel(run({ status: "running" }))).toBe("Working");
  });

  test("a proposal of only a status update can be applied; a run that proposes nothing cannot", () => {
    expect(canApply(run({ changes: [], health: "at-risk" }))).toBe(true);
    expect(canApply(run({ changes: [], health: null }))).toBe(false);
    expect(canApply(run({ status: "running" }))).toBe(false);
  });

  test("a change names the tasks of the MC that ran it", () => {
    const items = [item("api", "API", "2026-10-30"), item("rollout", "Rollout", "2026-10-30")];
    expect(
      changeText({ op: "update", itemId: "rollout", fields: { due: "2026-11-06" } }, items),
    ).toBe("Rollout: due 2026-10-30 → 2026-11-06");
    expect(changeText({ op: "remove", itemId: "api" }, items)).toBe("Remove API");
    expect(runTasks(run({ itemIds: ["rollout", "gone"] }), items)).toEqual(["Rollout", "gone"]);
  });

  test("a proposed link is named as its host writes it", () => {
    const link = (url: string) =>
      changeText(
        {
          op: "link",
          itemId: "api",
          fields: { pullRequest: { repository: "acme/app", number: 12, url } },
        },
        [item("api", "API", "2026-11-06")],
      );
    expect(link("https://gitlab.com/acme/app/-/merge_requests/12")).toBe("Link API to acme/app!12");
    expect(link("https://github.com/acme/app/pull/12")).toBe("Link API to acme/app#12");
  });

  test("an action is offered on the task or the plan it acts on", () => {
    const actions = [
      { id: "validate", label: "Validate progress", scope: "item" as const },
      { id: "reschedule", label: "Reschedule", scope: "plan" as const },
    ];
    expect(actionsFor(actions, "plan").map((action) => action.id)).toEqual(["reschedule"]);
    expect(actionsFor(undefined, "item")).toEqual([]);
  });
});

describe("applyTracker", () => {
  test("a late refusal stays with the run it applied", () => {
    const applies = applyTracker();
    applies.start("reschedule");
    // The user opens the other run before the MC answers.
    expect(applies.refusal("validate")).toBeNull();
    applies.answer("reschedule", "The MC refused.");
    expect(applies.refusal("validate")).toBeNull();
    expect(applies.refusal("reschedule")).toBe("The MC refused.");
    expect(applies.applying("reschedule")).toBe(false);
  });

  test("applying again clears the last problem until the MC answers", () => {
    const applies = applyTracker();
    applies.start("a");
    applies.answer("a", "no");
    applies.start("a");
    expect(applies.applying("a")).toBe(true);
    expect(applies.refusal("a")).toBeNull();
    applies.answer("a", null);
    expect(applies.refusal("a")).toBeNull();
  });
});

describe("changedRuns", () => {
  const base = (id: string, changes: Run["changes"] = []): Run => ({
    id,
    label: id,
    status: "proposed",
    itemIds: [],
    changes,
  });

  test("a run proposing something else, or gone, loses its old refusal", () => {
    const applies = applyTracker();
    applies.answer("a", "refused");
    applies.answer("b", "refused");
    applies.answer("c", "refused");
    const before = [base("a", [{ op: "remove", itemId: "x" }]), base("b"), base("c")];
    const after = [base("a", [{ op: "remove", itemId: "y" }]), base("b")];
    for (const id of changedRuns(before, after)) applies.forget(id);
    expect(applies.refusal("a")).toBeNull();
    expect(applies.refusal("c")).toBeNull();
    expect(applies.refusal("b")).toBe("refused");
  });
});
