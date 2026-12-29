import { afterEach, describe, expect, it } from "bun:test";

import { TextAttributes, type TextChunk } from "@opentui/core";

import { parseCommandOutput } from "../commandOutput.ts";
import { setColourTheme, THEME } from "../theme.ts";
import { outputRows } from "./outputRows.ts";
import { plainText } from "./styledText.ts";

const rowsOf = (output: string, width = 40) => outputRows(parseCommandOutput(output), width, THEME);
/** The colours and marks of the one run of `output`'s only row, after its indent. */
const drawnAs = (output: string) => {
  const { fg, bg, attributes } = rowsOf(output)[0]!.chunks[1] as TextChunk;
  const name = (colour: typeof fg) =>
    !colour
      ? null
      : colour.intent === "rgb"
        ? colour.toInts().slice(0, 3)
        : colour.intent === "default"
          ? "default"
          : colour.slot;
  return { fg: name(fg), bg: name(bg), attributes: attributes ?? 0 };
};

afterEach(() => setColourTheme("terminal"));

describe("an opened output's rows", () => {
  it("shows at most 200, however its last lines wrap", () => {
    const short = Array.from({ length: 199 }, (_, at) => `line ${at}`);
    const rows = rowsOf(["first", "x".repeat(4000), ...short].join("\n"), 20).map(plainText);
    expect(rows).toHaveLength(201);
    expect(rows[0]).toBe("    … 1 earlier lines");
    expect(rows[1]).toEndWith("…");
    expect(rows.at(-1)).toBe("    line 198");
  });

  it("keeps each run's style over the rows a line takes", () => {
    const rows = rowsOf("abcdef\x1b[31mghijkl\x1b[0mmn", 8);
    expect(rows.map((row) => row.chunks.slice(1).map((run) => [run.text, run.fg?.slot]))).toEqual([
      [
        ["abcdef", 7],
        ["gh", 1],
      ],
      [
        ["ijkl", 1],
        ["mn", 7],
      ],
    ]);
  });

  it("mutes what has no colour and leaves one that reads as printed", () => {
    expect(drawnAs("x")).toEqual({ fg: 7, bg: null, attributes: 0 });
    expect(drawnAs("\x1b[1;2;31mx")).toEqual({
      fg: 1,
      bg: null,
      attributes: TextAttributes.BOLD | TextAttributes.DIM,
    });
    expect(drawnAs("\x1b[30;43mx")).toEqual({ fg: 0, bg: 3, attributes: 0 });
    expect(drawnAs("\x1b[7mx")).toEqual({ fg: "default", bg: 7, attributes: 0 });
  });

  it("draws no colour under NO_COLOR", () => {
    setColourTheme("none");
    expect(drawnAs("\x1b[1;30;40mx")).toEqual({
      fg: "default",
      bg: null,
      attributes: TextAttributes.BOLD,
    });
  });

  it("draws an output again only when the width or the theme changes", () => {
    const output = parseCommandOutput("\x1b[31mx");
    const rows = outputRows(output, 40, THEME);
    expect(outputRows(output, 40, THEME)).toBe(rows);
    expect(outputRows(output, 41, THEME)).not.toBe(rows);
    setColourTheme("solarized");
    expect(outputRows(output, 41, THEME)[0]!.chunks[1]!.fg!.intent).toBe("rgb");
  });
});
