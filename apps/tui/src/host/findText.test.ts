import { describe, expect, it } from "bun:test";

import { TextBuffer } from "@opentui/core";

import { findAll, findMatch, wrappedRow } from "./findText.ts";

const found = (text: string, query: string) => {
  const matches = findAll(text, query);
  return Array.from({ length: matches.count }, (_, index) => {
    const { from, to } = matches.place(index);
    return text.slice(from, to);
  });
};

describe("findAll", () => {
  it.each([
    [
      "letter case and accents do not count",
      "Café CAFE cafe\u0301!",
      "cafe",
      ["Café", "CAFE", "cafe\u0301"],
    ],
    ["matches do not overlap", "aaaa", "aa", ["aa", "aa"]],
    ["any whitespace is one space", "one \n\t two", " one two ", ["one \n\t two"]],
    ["an apostrophe is one however it is written", "it’s it's", "it's", ["it’s", "it's"]],
    ["characters of two code units keep the places right", "🚀🚀 go", "go", ["go"]],
    ["underscores are text", "see pkg/__init__.py", "__init__.py", ["__init__.py"]],
    ["nothing is looked for", "text", "", []],
    ["spaces alone find nothing", "a  b", "  ", []],
    ["accents alone find nothing", "cafe\u0301", "\u0301", []],
  ])("%s", (_name, text, query, expected) => {
    expect(found(text, query)).toEqual(expected as string[]);
  });

  it("gives each of 200000 matches its own place, in order", () => {
    for (const between of [" ", "\n", " é "]) {
      const step = 2 + between.length;
      const matches = findAll(`ab${between}`.repeat(200_000), "ab");
      expect(matches.count).toBe(200_000);
      let wrong = 0;
      for (let index = 0; index < matches.count; index += 1) {
        const { from, to } = matches.place(index);
        if (from !== index * step || to !== from + 2) wrong += 1;
      }
      expect(wrong).toBe(0);
    }
  });
});

describe("findMatch", () => {
  const lines = ["ab", "", "xab a", "b"];

  it("says which line of the text drawn a match is on", () => {
    expect(findMatch(lines, "ab", 0)).toEqual({ from: { line: 0, at: 0 }, to: { line: 0, at: 2 } });
    expect(findMatch(lines, "ab", 1)).toEqual({ from: { line: 2, at: 1 }, to: { line: 2, at: 3 } });
    // Across a line break.
    expect(findMatch(lines, "a b", 0)).toEqual({
      from: { line: 2, at: 4 },
      to: { line: 3, at: 1 },
    });
  });

  it("gives the last match when the MC counts more, and null with none", () => {
    expect(findMatch(lines, "ab", 7)).toEqual(findMatch(lines, "ab", 1));
    expect(findMatch(lines, "zz", 0)).toBeNull();
  });
});

describe("wrappedRow", () => {
  it("counts the rows long lines wrap to", () => {
    expect(wrappedRow(["one"], { line: 0, at: 0 }, 10)).toBe(0);
    expect(wrappedRow(["one two three", "four"], { line: 1, at: 0 }, 8)).toBe(2);
    // "one two " then "three".
    expect(wrappedRow(["one two three"], { line: 0, at: 7 }, 8)).toBe(0);
    expect(wrappedRow(["one two three"], { line: 0, at: 8 }, 8)).toBe(1);
    // A wide character is two cells.
    expect(wrappedRow(["日本 日本 x"], { line: 0, at: 6 }, 10)).toBe(1);
    expect(wrappedRow(["", "", "x"], { line: 2, at: 0 }, 8)).toBe(2);
  });

  it("counts unwrapped lines when a very long timeline holds every native buffer", () => {
    const held: TextBuffer[] = [];
    try {
      expect(() => {
        for (;;) held.push(TextBuffer.create("unicode"));
      }).toThrow("Failed to create TextBuffer");
      expect(wrappedRow(["one two three", "five"], { line: 1, at: 0 }, 8)).toBe(1);
    } finally {
      for (const buffer of held) buffer.destroy();
    }
  });
});
