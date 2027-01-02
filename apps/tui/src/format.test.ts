import { describe, expect, it } from "bun:test";

import { breakCells, clip, clipMiddle, padClip, wrapCells, startOf } from "./format.ts";

describe("clip", () => {
  it("Given text shorter than the width, when clipped, then returns it unchanged", () => {
    expect(clip("hello", 10)).toBe("hello");
  });

  it("Given text longer than the width, when clipped, then truncates with a trailing ellipsis to exactly width", () => {
    const result = clip("1234567890", 5);
    expect(result).toBe("1234…");
    expect([...result]).toHaveLength(5);
  });

  it("Given a non-positive width, when clipped, then returns an empty string", () => {
    expect(clip("hello", 0)).toBe("");
    expect(clip("hello", -3)).toBe("");
  });

  it("Given wide (CJK) text, when clipped, then truncates by display width, not code units", () => {
    // 8 CJK chars = 16 display columns; 10 columns leaves room for 4 chars + ellipsis.
    const result = clip("你好世界你好世界", 10);
    expect(result).toBe("你好世界…");
    expect(Bun.stringWidth(result)).toBeLessThanOrEqual(10);
  });

  it("Given emoji text, when clipped, then never splits a surrogate pair", () => {
    const result = clip("😀😀😀😀😀", 6);
    expect(result.endsWith("…")).toBe(true);
    expect(result).not.toContain("�");
    for (const character of result.slice(0, -1)) {
      expect(character).toBe("😀");
    }
  });
});

describe("padClip", () => {
  it("Given text shorter than the width, when padded, then right-pads to exactly width", () => {
    const result = padClip("test", 10);
    expect(result).toBe("test      ");
    expect(result).toHaveLength(10);
  });

  it("Given text longer than the width, when padded, then clips (with ellipsis) to exactly width", () => {
    const result = padClip("12345678901234567890", 10);
    expect(result).toBe("123456789…");
    expect([...result]).toHaveLength(10);
  });
});

describe("wrapCells", () => {
  it("Given text with newlines and spaces, when wrapped, then breaks at newlines, then between words", () => {
    expect(wrapCells("Lint finished\n3 warnings in cart and checkout", 12)).toEqual([
      "Lint",
      "finished",
      "3 warnings",
      "in cart and",
      "checkout",
    ]);
  });

  it("Given a word wider than a row, when wrapped, then cuts it into full rows and keeps every character", () => {
    const word = "x".repeat(25);
    expect(wrapCells(`ok ${word} done`, 10)).toEqual([
      "ok",
      "xxxxxxxxxx",
      "xxxxxxxxxx",
      "xxxxx done",
    ]);
  });

  it("Given a long wide (CJK) word, when wrapped, then cuts by display width without splitting a character", () => {
    const rows = wrapCells("你好世界你好世界", 5);
    expect(rows).toEqual(["你好", "世界", "你好", "世界"]);
  });

  it("Given a row cap, when a huge word is wrapped, then stops soon after the cap", () => {
    const rows = wrapCells("y".repeat(100_000), 10, 3);
    expect(rows.length).toBeLessThanOrEqual(5);
    expect(rows[0]).toBe("y".repeat(10));
  });
});

describe("clipMiddle", () => {
  it("Given text that fits, then returns it unchanged", () => {
    expect(clipMiddle("feature/cart", 12)).toBe("feature/cart");
  });

  it("Given a long branch, then it keeps both ends and exactly the width", () => {
    const result = clipMiddle("feature/very-long-branch-name/cart", 15);
    expect(result).toBe("feature…me/cart");
    expect(Bun.stringWidth(result)).toBe(15);
  });

  it("Given a width of one or none, then it is an ellipsis or empty", () => {
    expect(clipMiddle("feature/cart", 1)).toBe("…");
    expect(clipMiddle("feature/cart", 0)).toBe("");
  });
});

describe("breakCells", () => {
  it("Given a line wider than the width, then its rows joined are the line, spaces and all", () => {
    const line = '{"a":  "b c",   "漢字":1}';
    const rows = breakCells(line, 7, 100);
    expect(rows.join("")).toBe(line);
    for (const row of rows) expect(Bun.stringWidth(row)).toBeLessThanOrEqual(7);
  });

  it("Given a line that fits exactly, then it is one row", () => {
    expect(breakCells("1234567", 7, 100)).toEqual(["1234567"]);
    expect(breakCells("", 7, 100)).toEqual([""]);
  });

  it("Given more rows than the cap, then the last one kept says there is more", () => {
    expect(breakCells("abcdefghij", 3, 2)).toEqual(["abc", "de…"]);
    expect(breakCells("abcdef", 3, 2)).toEqual(["abc", "def"]);
  });
});

describe("startOf", () => {
  it("cuts between characters, and says that it cut", () => {
    expect(startOf("abc", 3)).toBe("abc");
    expect(startOf("abcd", 3)).toBe("abc…");
    expect(startOf("ab😀d", 3)).toBe("ab…");
    // A family is one character, however many it is made of.
    expect(startOf(`a${"👨‍👩‍👧"}b`, 5)).toBe("a…");
    expect(startOf("", 3)).toBe("");
  });
});
