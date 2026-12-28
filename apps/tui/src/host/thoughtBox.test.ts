import { expect, test } from "bun:test";

import { THEME } from "../theme.ts";
import { plainText } from "./styledText.ts";
import { THOUGHT_BOX_ROWS, thoughtBox, thoughtOf } from "./thoughtBox.ts";

const reasoning = (text: unknown) => ({ item: { type: "reasoning", text } }) as never;

test("only reasoning with words opens", () => {
  expect(thoughtOf(reasoning("The cart total."))).toBe("The cart total.");
  expect(thoughtOf(reasoning(" \n"))).toBeNull();
  expect(thoughtOf(reasoning(undefined))).toBeNull();
  expect(thoughtOf({ item: { type: "command_execution", text: "ls" } } as never)).toBeNull();
});

test("a box is as tall as its words, wrapped, and no taller than its most", () => {
  const box = (text: string, width = 40) => thoughtBox("t", text, false, width, THEME);
  expect(box("One line.").rows).toBe(1);
  expect(box("word ".repeat(10).trim(), 10).rows).toBe(5);
  const long = box(Array.from({ length: 30 }, (_, n) => `- ${n}`).join("\n"));
  expect(long.rows).toBe(THOUGHT_BOX_ROWS);
  // Everything is in it, to scroll to.
  expect(plainText(long.lines.at(-1)!.text)).toContain("29");
});
