import { describe, expect, it } from "bun:test";

import { liftItem, nestItem, newLineInList, type EditPrompt } from "./promptLists.ts";

/** Runs `edit` where "|" is, and shows the caret the same way. */
const run = (edit: EditPrompt, ...lines: string[]) => {
  const marked = lines.join("\n");
  const caret = marked.indexOf("|");
  const result = edit(marked.replace("|", ""), caret);
  return (
    result && `${result.text.slice(0, result.caret)}|${result.text.slice(result.caret)}`.split("\n")
  );
};

describe("nestItem", () => {
  it("lines the item up with the text of the one above, and closes the gap it leaves", () => {
    expect(run(nestItem, "9. a", "10. b", "11. c|c", "12. d")).toEqual([
      "9. a",
      "10. b",
      "    1. c|c",
      "11. d",
    ]);
  });

  it("goes on with the list already nested there, whatever is nested in that", () => {
    expect(run(nestItem, "1. a", "   3) x", "      - deep", "2. |b")).toEqual([
      "1. a",
      "   3) x",
      "      - deep",
      "   4. |b",
    ]);
  });

  it("takes along what is nested in the item, over blank lines too", () => {
    expect(run(nestItem, "- a", "- [ ] b|", "  more", "", "  - x", "- c")).toEqual([
      "- a",
      "  - [ ] b|",
      "    more",
      "",
      "    - x",
      "- c",
    ]);
  });

  it("declines where there is nothing to go under", () => {
    for (const lines of [
      ["- a|"],
      ["1. a", "   1. b|"],
      ["- a", "text", "- b|"],
      ["- a", "b|"],
      ["- a", "-b|"],
      ["```", "- a", "- b|"],
    ])
      expect(run(nestItem, ...lines)).toBeNull();
  });

  it("leaves a list that is not counted up as its writer has it", () => {
    expect(run(nestItem, "1. a", "1. b|", "1. c")).toEqual(["1. a", "   1. b|", "1. c"]);
  });
});

describe("liftItem", () => {
  it("counts on in the outer list, and takes what followed it along", () => {
    expect(
      run(liftItem, "1. a", "   1. b", "   2. c|", "      - x", "   3. d", "2. e", "3. f"),
    ).toEqual(["1. a", "   1. b", "2. c|", "   - x", "   1. d", "3. e", "4. f"]);
  });

  it("becomes the kind of item its new neighbours are", () => {
    expect(run(liftItem, "1. a", "   - b|")).toEqual(["1. a", "2. b|"]);
    expect(run(liftItem, "* a", "  1. b|")).toEqual(["* a", "* b|"]);
  });

  it("keeps a caret in the marker on its line", () => {
    expect(run(liftItem, "- a", "|  - b")).toEqual(["- a", "|- b"]);
  });

  it("declines on the outermost level and outside a list", () => {
    for (const lines of [["- a|"], ["text|"], ["  - a|"], ["text", "  - a|"], ["|"]])
      expect(run(liftItem, ...lines)).toBeNull();
  });
});

describe("newLineInList", () => {
  it("moves an empty item out a level at a time, then ends the list", () => {
    expect(run(newLineInList, "1. a", "   1. |", "2. b")).toEqual(["1. a", "2. |", "3. b"]);
    expect(run(newLineInList, "1. a", "2. |", "3. b")).toEqual(["1. a", "|", "2. b"]);
    expect(run(newLineInList, "- a", "- [x] |")).toEqual(["- a", "|"]);
  });

  it("declines on an item with words, and on a marker with no space", () => {
    for (const line of ["- a|", "2.|", "-|", "|", "a|"])
      expect(run(newLineInList, line)).toBeNull();
  });
});

/** mulberry32: the same lists on every run. */
const random = (seed: number) => () => {
  seed = (seed + 0x6d2b79f5) | 0;
  let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
  t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
  return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
};

it("keeps what is nested under the text of an item whose number gets wider", () => {
  const nine = Array.from({ length: 8 }, (_, at) => `${at + 1}. x`);
  expect(run(liftItem, ...nine, "   1. b|", "9. c", "   - d")!.slice(8)).toEqual([
    "9. b|",
    "10. c",
    "    - d",
  ]);
  expect(run(liftItem, ...nine, "9. a", "   1. b|", "   2. c")!.slice(8)).toEqual([
    "9. a",
    "10. b|",
    "    1. c",
  ]);
});

it("loses no words and moves no caret off its word, whatever is nested and lifted", () => {
  let edits = 0;
  for (let seed = 1; seed <= 400; seed += 1) {
    const next = random(seed);
    const count = 2 + Math.floor(next() * 13);
    let text = Array.from({ length: count }, (_, at) => `${at + 1}. w${at}`).join("\n");
    for (let step = 0; step < 12; step += 1) {
      const word = `w${Math.floor(next() * count)}`;
      const caret = text.indexOf(word) + word.length;
      const result = (next() < 0.6 ? nestItem : liftItem)(text, caret);
      if (!result) continue;
      edits += 1;
      text = result.text;
      const where = `seed ${seed}, step ${step}:\n${text}`;
      expect(text.slice(0, result.caret).endsWith(word), where).toBe(true);
      const lines = text.split("\n");
      expect(
        lines.map((line) => line.replace(/^ *\d+\. /, "")),
        where,
      ).toEqual(Array.from({ length: count }, (_, at) => `w${at}`));
      // Every level counts from 1, and each list starts under the text of the item it is in.
      const open: Array<{ indent: number; text: number; number: number }> = [];
      for (const line of lines) {
        const [, spaces, number] = /^( *)(\d+)\. /.exec(line)!;
        const indent = spaces!.length;
        while (open.length > 0 && open.at(-1)!.indent > indent) open.pop();
        const level = open.at(-1);
        if (level?.indent === indent) {
          expect(Number(number), where).toBe(level.number + 1);
          open.pop();
        } else {
          expect(indent, where).toBe(level?.text ?? 0);
          expect(Number(number), where).toBe(1);
        }
        open.push({ indent, text: indent + number!.length + 2, number: Number(number) });
      }
    }
  }
  expect(edits).toBeGreaterThan(1000);
});
