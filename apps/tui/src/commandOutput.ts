// What a command printed, as styled lines. The MC draws the screen (cursor moves, erases,
// carriage returns, titles) and leaves only colours in the text; this reads those colours and
// takes out every other control character, so nothing a command printed reaches the terminal
// as an escape sequence.
import { RGBA } from "@opentui/core";

import { printable } from "./controlCharacters.ts";

export interface OutputStyle {
  readonly bold?: boolean;
  readonly dim?: boolean;
  readonly italic?: boolean;
  readonly underline?: boolean;
  readonly strikethrough?: boolean;
  readonly inverse?: boolean;
  readonly fg?: RGBA | null;
  readonly bg?: RGBA | null;
}

export interface OutputRun {
  readonly text: string;
  readonly style: OutputStyle;
}

export interface CommandOutput {
  /** Without the empty line after a last newline; none for an output with no text. */
  readonly lines: ReadonlyArray<ReadonlyArray<OutputRun>>;
  /** The same lines as one text, for a tool's result that is JSON. */
  readonly json?: string;
}

/** A colour or style sequence, capturing its parameters. */
// oxlint-disable-next-line no-control-regex
const SGR = /(?:\u001b\[|\u009b)([\d;:]*)m/;

const SWITCHES: Record<number, OutputStyle> = {
  1: { bold: true },
  2: { dim: true },
  3: { italic: true },
  4: { underline: true },
  7: { inverse: true },
  9: { strikethrough: true },
  22: { bold: false, dim: false },
  23: { italic: false },
  24: { underline: false },
  27: { inverse: false },
  29: { strikethrough: false },
  39: { fg: null },
  49: { bg: null },
};

/** A `5;n` or `2;r;g;b` colour; undefined for one out of range or cut short. */
function colourOf(parts: ReadonlyArray<number>): RGBA | undefined {
  if (parts.some((part) => part > 255)) return undefined;
  const [kind, ...values] = parts;
  if (kind === 5 && values.length === 1) return RGBA.fromIndex(values[0]!);
  if (kind === 2 && values.length === 3) return RGBA.fromInts(values[0]!, values[1]!, values[2]!);
  return undefined;
}

/** `style` after one sequence's parameters: numbers between semicolons, some with parts after colons. */
function restyled(style: OutputStyle, params: string): OutputStyle {
  const codes = params.split(";").map((param) => param.split(":").map(Number));
  let next = style;
  for (let at = 0; at < codes.length; at += 1) {
    const [code = 0, ...parts] = codes[at]!;
    if (code === 38 || code === 48 || code === 58) {
      let colour = parts;
      if (parts.length === 0) {
        // The semicolon form: the parameters after this one are the colour's.
        const size = { 5: 2, 2: 4 }[codes[at + 1]?.[0] ?? 0];
        if (size === undefined) return next;
        colour = codes.slice(at + 1, at + 1 + size).map((param) => param[0]!);
        at += size;
      } else if (parts[0] === 2 && parts.length > 4) {
        // With colons a colour space comes before the three parts.
        colour = [2, ...parts.slice(2, 5)];
      } else if (parts[0] === 5) {
        colour = parts.slice(0, 2);
      }
      // 58 colours the underline, which is not drawn: read whole and left out.
      const read = code === 58 ? undefined : colourOf(colour);
      if (read) next = { ...next, [code === 38 ? "fg" : "bg"]: read };
    } else if (code === 0) next = {};
    else if (code === 4 && parts[0] === 0) next = { ...next, underline: false };
    else if (SWITCHES[code]) next = { ...next, ...SWITCHES[code] };
    else if (code >= 30 && code <= 37) next = { ...next, fg: RGBA.fromIndex(code - 30) };
    else if (code >= 40 && code <= 47) next = { ...next, bg: RGBA.fromIndex(code - 40) };
    else if (code >= 90 && code <= 97) next = { ...next, fg: RGBA.fromIndex(code - 82) };
    else if (code >= 100 && code <= 107) next = { ...next, bg: RGBA.fromIndex(code - 92) };
  }
  return next;
}

/** Reads an output once, when it arrives. Its text is `printable(output)`. */
export function parseCommandOutput(output: string): CommandOutput {
  const lines: OutputRun[][] = [[]];
  let style: OutputStyle = {};
  // Text and parameters by turns. What is left between two colours is cleaned on its own: an
  // escape ends any sequence still open before it, so none spans two pieces.
  output.split(SGR).forEach((piece, at) => {
    if (at % 2 === 1) {
      style = restyled(style, piece);
      return;
    }
    printable(piece)
      .split("\n")
      .forEach((text, row) => {
        if (row > 0) lines.push([]);
        if (text !== "") lines.at(-1)!.push({ text, style });
      });
  });
  if (lines.at(-1)!.length === 0) lines.pop();
  return { lines };
}

/** What a tool returned: as a command's output, and whether all of it is a JSON object or list. */
export function parseToolResult(result: string): CommandOutput {
  const output = parseCommandOutput(result);
  if (!/^\s*[[{]/.test(result)) return output;
  try {
    JSON.parse(result);
  } catch {
    return output;
  }
  return {
    ...output,
    json: output.lines.map((runs) => runs.map((run) => run.text).join("")).join("\n"),
  };
}
