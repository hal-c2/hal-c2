import { describe, expect, test } from "bun:test";
import type { SpaceBlock } from "@hal-c2/contracts";

import { indentSteps } from "./spaceListIndent.ts";
import { listItems } from "./spaceMarkdown.ts";

const list = (...depths: ReadonlyArray<number>) =>
  depths.map((depth, at) => ({ id: String(at), kind: "bullet", text: "", depth }) as SpaceBlock);
const drawn = (blocks: ReadonlyArray<SpaceBlock>) => listItems(blocks).map((item) => item?.depth);

/** The list after each save, drawn as the MC and every client draws it. */
const after = (blocks: ReadonlyArray<SpaceBlock>, id: string, by: 1 | -1) => {
  const steps = indentSteps(blocks, id, by);
  if (typeof steps === "string") return steps;
  let now = blocks;
  return steps.map(({ block, depth }) => {
    now = now.map((one) => (one.id === block.id ? { ...one, depth } : one));
    return now;
  });
};
const moved = (blocks: ReadonlyArray<SpaceBlock>, id: string, by: 1 | -1) => {
  const made = after(blocks, id, by);
  return typeof made === "string" ? made : drawn(made.at(-1) ?? blocks);
};

describe("indentSteps", () => {
  test("what is nested under an item moves with it, and what follows stays", () => {
    const items = list(0, 0, 1, 2, 1, 0);
    expect(moved(items, "1", 1)).toEqual([0, 1, 2, 3, 2, 0]);
    expect(moved(list(0, 1, 2, 2, 1), "1", -1)).toEqual([0, 0, 1, 1, 1]);
  });

  test("an item goes no further than its list lets it", () => {
    expect(moved(list(0, 1), "1", 1)).toBe("An item goes one level under the item above it.");
    expect(moved(list(0, 1), "0", -1)).toBe("This item is at the list's first level.");
    const paragraph: SpaceBlock = { ...list(0)[0]!, kind: "paragraph" };
    expect(moved([paragraph], "0", 1)).toBe("Only a list item can be indented.");
    // The list ends at a paragraph: the item after it is another list's.
    const [one, two, three] = list(0, 0, 1);
    const cut = [one!, two!, paragraph, three!];
    expect(moved(cut, "1", 1)).toEqual([0, 1, undefined, 0]);
  });

  test("an item stored deeper than it shows moves from where it shows", () => {
    expect(moved(list(0, 7), "1", -1)).toEqual([0, 0]);
  });

  // Every list of up to five items, at every depth a client could have stored.
  const lists = [1, 2, 3, 4, 5].flatMap((length) =>
    Array.from({ length: 4 ** length }, (_, seed) =>
      list(...Array.from({ length }, (_item, at) => Math.floor(seed / 4 ** at) % 4)),
    ),
  );

  test("in any list: the subtree keeps its shape, the rest its place, and back is where it was", () => {
    for (const blocks of lists) {
      const before = drawn(blocks) as number[];
      for (const [at, depth] of before.entries()) {
        const made = after(blocks, String(at), 1);
        if (typeof made === "string") continue;
        const end = before.findIndex((other, index) => index > at && other <= depth);
        const inside = (index: number) => index >= at && (end < 0 || index < end);
        const now = made.at(-1) ?? blocks;
        expect(drawn(now)).toEqual(before.map((was, index) => (inside(index) ? was + 1 : was)));
        expect(moved(now, String(at), -1)).toEqual(before);
      }
    }
  });
});
