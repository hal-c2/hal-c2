import { describe, expect, it } from "bun:test";

import { RGBA } from "@opentui/core";

import { parseCommandOutput, parseToolResult, type OutputStyle } from "./commandOutput.ts";
import { hasControls, printable } from "./controlCharacters.ts";

/** An output's lines as their text. */
const texts = (output: string) =>
  parseCommandOutput(output).lines.map((runs) => runs.map((run) => run.text).join(""));

/** The marks and colours that are on, colours as the slot or the hex they name. */
const named = (style: OutputStyle) =>
  Object.fromEntries(
    Object.entries(style)
      .filter(([, value]) => value)
      .map(([name, value]) => [
        name,
        value instanceof RGBA
          ? value.intent === "indexed"
            ? value.slot
            : value.toInts().slice(0, 3)
          : value,
      ]),
  );

/** How the "x" after `codes` is styled. */
const after = (codes: string) => named(parseCommandOutput(`${codes}x`).lines[0]!.at(-1)!.style);

describe("a command's output", () => {
  it.each([
    ["\x1b[1;31m", { bold: true, fg: 1 }],
    [
      "\x1b[2;3;4;7;9m",
      { dim: true, italic: true, underline: true, inverse: true, strikethrough: true },
    ],
    ["\x1b[97;104m", { fg: 15, bg: 12 }],
    ["\x9b32m", { fg: 2 }],
    ["\x1b[38;5;208m", { fg: 208 }],
    ["\x1b[48;2;1;2;3;1m", { bg: [1, 2, 3], bold: true }],
    ["\x1b[38:5:208m", { fg: 208 }],
    ["\x1b[38:2:1:2:3m", { fg: [1, 2, 3] }],
    ["\x1b[38:2::1:2:3m", { fg: [1, 2, 3] }],
    ["\x1b[31m\x1b[38;5;256m", { fg: 1 }],
    ["\x1b[31m\x1b[38;2;1m", { fg: 1 }],
    ["\x1b[31m\x1b[38;1m", { fg: 1 }],
    ["\x1b[1;31m\x1b[58;2;4;9;3m", { bold: true, fg: 1 }],
    ["\x1b[1;31m\x1b[4:3m", { bold: true, fg: 1, underline: true }],
    ["\x1b[4m\x1b[4:0m", {}],
    ["\x1b[1;2;3;4;7;9;31;41m\x1b[22;23;24;27;29;39;49m", {}],
    ["\x1b[1;31m\x1b[m", {}],
    ["\x1b[31m\x1b[?25l\x1b[1.5A\x1b]0;title\x07", { fg: 1 }],
  ])("reads the styles of %j", (codes, style) => {
    expect(after(codes)).toEqual(style);
  });

  it("keeps a colour over the lines it spans, and no line after the last newline", () => {
    const { lines } = parseCommandOutput("a\x1b[31mb\nc\x1b[0m\n\nd\n");
    expect(lines.map((runs) => runs.map((run) => [run.text, named(run.style)]))).toEqual([
      [
        ["a", {}],
        ["b", { fg: 1 }],
      ],
      [["c", { fg: 1 }]],
      [],
      [["d", {}]],
    ]);
    expect(texts("")).toEqual([]);
    expect(texts("\x1b[31m\x1b[0m")).toEqual([]);
    expect(texts("\n")).toEqual([""]);
  });

  it("lets no control character through, whatever bytes a command prints", () => {
    // xorshift, seeded: the same bytes on every run.
    let state = 0x2545f491;
    const below = (size: number) => {
      state ^= state << 13;
      state ^= state >>> 17;
      state ^= state << 5;
      return (state >>> 0) % size;
    };
    // Half the pieces are ones a sequence is made of, so they join into whole, nested and
    // broken-off sequences; the rest is any character up to U+00FF.
    const pieces =
      "\x1b|\x1b[|\x1b]|\x1bP|\x1b_|\x1b\\|\x07|\x9b|\x9d|\x9c|\x90|m|0;|38;5;|38:2:|4:3|58|;|:|1.5|A|J|#8|(B|\r|\n|\t|é|日|\x1b[31m|\x1b]0;t|\x1b]52;c;".split(
        "|",
      );
    for (let run = 0; run < 3000; run += 1) {
      const raw = Array.from({ length: 1 + below(40) }, () =>
        below(2) ? pieces[below(pieces.length)]! : String.fromCharCode(below(256)),
      ).join("");
      const lines = texts(raw);
      const shown = lines.join("\n");
      if (hasControls(shown))
        throw new Error(`${JSON.stringify(raw)} drew ${JSON.stringify(shown)}`);
      // Nor is any text lost or added: it is what the client draws of any other text.
      expect({ raw, shown }).toEqual({ raw, shown: printable(raw).replace(/\n$/, "") });
    }
  });
});

describe("parseToolResult", () => {
  it.each([
    ['{"a": 1,\n"b": [true]}\n', '{"a": 1,\n"b": [true]}'],
    ["  [1]", "  [1]"],
    ['{"a": "x\u009b31m"}', '{"a": "x"}'],
    ['{"a": 1', undefined],
    ["12", undefined],
    ["plain", undefined],
  ])("%j is the JSON %j", (result, json) => {
    expect(parseToolResult(result).json).toBe(json);
  });
});
