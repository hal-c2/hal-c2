import { expect, test } from "bun:test";

import { buildThreadContextMenuItems } from "./threadMenu.logic.ts";

const items = (heavyStop?: string | null) =>
  buildThreadContextMenuItems({
    row: { section: "active", thread: { session: { status: "running" } } } as never,
    settlementSupported: true,
    hasWorkspacePath: true,
    ...(heavyStop !== undefined && { heavyStop }),
  });

test("the stop of a thread that uses a lot is offered above Delete, and only then", () => {
  const offered = items("Force stop");
  expect(offered.slice(-2).map((item) => item.label)).toEqual(["Force stop…", "Delete"]);
  expect(offered.at(-2)).toMatchObject({ id: "heavy-stop", destructive: true });
  for (const without of [items(null), items()])
    expect(without.map((item) => item.id)).not.toContain("heavy-stop");
});
