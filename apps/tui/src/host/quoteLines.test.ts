import { expect, it } from "bun:test";
import { ASSISTANT_CITATION_CONTEXT_LENGTH, type AssistantCitation } from "@hal-c2/contracts";

import { THEME } from "../theme.ts";
import { quoteLines, quoteWidth } from "./quoteLines.ts";
import { plainText } from "./styledText.ts";

const quote = (change: object) =>
  ({ text: "The tax.", prefix: "", suffix: "", ...change }) as AssistantCitation;
const drawn = (citation: AssistantCitation, width: number) =>
  quoteLines(citation, width, THEME).map(({ text }) => plainText(text));

it("marks where the words around the passage were cut", () => {
  const long = "a".repeat(ASSISTANT_CITATION_CONTEXT_LENGTH);
  const [line] = drawn(quote({ prefix: long, suffix: " Done." }), 400);
  expect(line).toBe(`❝ …${long}“The tax.” Done.`);
});

it("fits what it says it takes, and cuts a long quote and comment", () => {
  const short = quote({ prefix: "Look. ", comment: "why?\nand how?" });
  expect(drawn(short, quoteWidth(short))).toEqual(["❝ Look. “The tax.”", "  why?", "  and how?"]);
  const long = quote({ text: "word ".repeat(80), comment: "line\n".repeat(20) });
  const lines = drawn(long, 30);
  expect(lines).toHaveLength(4 + 1 + 8 + 1);
  expect([lines[4], lines.at(-1)]).toEqual(["  …", "  …"]);
  for (const line of lines) expect(Bun.stringWidth(line)).toBeLessThanOrEqual(30);
});

it("reads the passage and the comment each in its own direction", () => {
  const lines = quoteLines(quote({ text: "שלום עולם", comment: "why?" }), 40, THEME);
  expect(lines.map(({ rtl }) => rtl)).toEqual([true, false]);
});
