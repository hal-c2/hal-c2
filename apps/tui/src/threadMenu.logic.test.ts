import { expect, test } from "bun:test";

import { buildThreadContextMenuItems } from "./threadMenu.logic.ts";

type Input = Parameters<typeof buildThreadContextMenuItems>[0];

const items = (heavyStop?: string | null, more: Partial<Input> = {}) =>
  buildThreadContextMenuItems({
    row: { section: "active", thread: { session: { status: "running" } } } as never,
    settlementSupported: true,
    hasWorkspacePath: true,
    ...(heavyStop !== undefined && { heavyStop }),
    ...more,
  });

test("the stop of a thread that uses a lot is offered above Delete, and only then", () => {
  const offered = items("Force stop");
  expect(offered.slice(-2).map((item) => item.label)).toEqual(["Force stop…", "Delete"]);
  expect(offered.at(-2)).toMatchObject({ id: "heavy-stop", destructive: true });
  for (const without of [items(null), items()])
    expect(without.map((item) => item.id)).not.toContain("heavy-stop");
});

test("a new title is offered where the machine makes them, and not twice at once", () => {
  const offer = (regenerateTitle: "offered" | "making" | null) =>
    items(null, { regenerateTitle }).find((item) => item.id === "regenerate-title");
  expect(offer("offered")).toMatchObject({ label: "Regenerate title", disabled: false });
  expect(offer("making")).toMatchObject({ label: "Regenerating title…", disabled: true });
  expect(offer(null)).toBeUndefined();
});

test("a thread whose machine is away offers only what needs no machine", () => {
  const more = { offline: true, hasDetails: true, canMove: true, canSnooze: true, isFork: true };
  const ids = (input: Partial<Input>) => items("Force stop", input).map((item) => item.id);
  expect(ids(more)).toEqual(["copy-path", "copy-thread", "copy-thread-id", "copy-thread-link"]);
  expect(items(null, more).some((item) => item.separatorBefore)).toBe(false);
  expect(ids({ ...more, canFind: true })[0]).toBe("find");
  expect(ids({ ...more, offline: false })).toContain("delete");
});

test("only a fork can be merged back into its source", () => {
  const ids = (isFork: boolean) => items(null, { isFork }).map((item) => item.id);
  expect(ids(true)).toContain("merge-back");
  expect(ids(false)).not.toContain("merge-back");
});

test("the linked threads are offered only to a thread that has any", () => {
  const ids = (hasRelatives: boolean) => items(null, { hasRelatives }).map((item) => item.id);
  expect(ids(true)).toContain("relatives");
  expect(ids(false)).not.toContain("relatives");
});
