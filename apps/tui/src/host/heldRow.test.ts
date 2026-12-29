import { expect, test } from "bun:test";

import { heldRow } from "./heldRow.ts";

const part = (action: string | null, payload: unknown = null) => ({ action, payload });
const items = [
  { key: "a", lines: [{ ...part("timeline.fold.toggle", { id: "turn-1" }), parts: [] }] },
  {
    key: "b",
    lines: [
      { ...part("command.toggle", { id: "call-1" }), parts: [] },
      { ...part(null), right: part("timeline.workGroup.toggle", { id: "group-1" }), parts: [] },
      { ...part(null), parts: [part("reasoning.toggle", { id: "thought-1" })] },
    ],
  },
] as never;

test("the row that holds what was opened is kept, by its key", () => {
  expect(heldRow(items, "timeline.fold.toggle", { id: "turn-1" })).toEqual({
    key: "a",
    fromEnd: true,
  });
  for (const [action, id] of [
    ["command.toggle", "call-1"],
    ["timeline.workGroup.toggle", "group-1"],
    ["reasoning.toggle", "thought-1"],
  ] as const) {
    expect(heldRow(items, action, { id })).toEqual({ key: "b", fromEnd: false });
  }
});

test("nothing is kept for another action, or for a row that is not in the timeline", () => {
  expect(heldRow(items, "timeline.scroll", { by: 1 })).toBeNull();
  expect(heldRow(items, "command.toggle", { id: "call-2" })).toBeNull();
});
