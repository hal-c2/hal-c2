// An opened command's output as the timeline's rows: its last lines, indented below the call,
// in the colours the command printed them in and muted where it named none.
import { RGBA } from "@opentui/core";

import type { CommandOutput, OutputRun, OutputStyle } from "../commandOutput.ts";
import { readableOn } from "../environmentTheme.ts";
import { breakCells } from "../format.ts";
import { currentColourTheme, type Palette } from "../theme.ts";
import {
  chunk,
  styled,
  type ChunkStyle,
  type CodeColouring,
  type StyledText,
} from "./styledText.ts";

/** Most rows an opened output takes. */
const OUTPUT_ROWS = 200;

/** The rows drawn last from an output, and what they were drawn for. */
const drawn = new WeakMap<
  CommandOutput,
  { readonly for: ReadonlyArray<unknown>; readonly rows: ReadonlyArray<StyledText> }
>();

/** The output's last rows at `width` columns, kept until the output, the width or the theme changes. */
export function outputRows(
  output: CommandOutput,
  width: number,
  palette: Palette,
): ReadonlyArray<StyledText> {
  const key = [width, palette.dim, palette.bg, currentColourTheme()];
  const held = drawn.get(output);
  if (held?.for.every((part, at) => part === key[at])) return held.rows;
  const rows = lastRows(output, width, palette);
  drawn.set(output, { for: key, rows });
  return rows;
}

/** Coloured code as an output, one per reading of the code. */
const asOutput = new WeakMap<object, CommandOutput>();

/** The output in its language's colours; as it is until those have been read, or without any. */
export function inItsLanguage(
  output: CommandOutput,
  colours: CodeColouring | undefined,
  palette: Palette,
): CommandOutput {
  const read = output.json === undefined ? null : colours?.("json", output.json, true, palette);
  if (!read) return output;
  const kept = asOutput.get(read);
  if (kept) return kept;
  const coloured = {
    lines: read.map((parts) => parts.map(({ text, fg }) => ({ text, style: { fg: fg ?? null } }))),
  };
  asOutput.set(read, coloured);
  return coloured;
}

function lastRows({ lines }: CommandOutput, width: number, palette: Palette): StyledText[] {
  const look = styleReader(palette);
  const shown: StyledText[][] = [];
  for (let rows = 0; rows < OUTPUT_ROWS && shown.length < lines.length;) {
    const runs = lines[lines.length - 1 - shown.length]!;
    const text = runs.map((run) => run.text).join("");
    const cut = cutRuns(runs, breakCells(text, width, OUTPUT_ROWS - rows));
    shown.push(
      cut.map((row) =>
        styled(chunk("    "), ...row.map((run) => chunk(run.text, look(run.style)))),
      ),
    );
    rows += cut.length;
  }
  const earlier = lines.length - shown.length;
  const more = styled(chunk(`    … ${earlier} earlier lines`, { fg: palette.dim }));
  return [...(earlier > 0 ? [more] : []), ...shown.toReversed().flat()];
}

/** A line's runs over the rows its text was broken into; a cut text's "…" keeps the style it ends in. */
export function cutRuns(
  runs: ReadonlyArray<OutputRun>,
  rows: ReadonlyArray<string>,
): ReadonlyArray<ReadonlyArray<OutputRun>> {
  let at = 0;
  let used = 0;
  return rows.map((row) => {
    const parts: OutputRun[] = [];
    for (let left = row.length; left > 0 && at < runs.length;) {
      const { text, style } = runs[at]!;
      const size = Math.min(left, text.length - used);
      parts.push({ text: row.slice(row.length - left, row.length - left + size), style });
      left -= size;
      used += size;
      if (used === text.length) {
        at += 1;
        used = 0;
      }
    }
    return parts;
  });
}

const bytes = (colour: RGBA) => {
  const [r, g, b] = colour.toInts();
  return [r, g, b] as const;
};

/**
 * How a run is drawn. Text that would not read on its background is made lighter or darker,
 * where both colours are known: the terminal's own background is not.
 */
export function styleReader(palette: Palette): (style: OutputStyle) => ChunkStyle {
  const plain = currentColourTheme() === "none";
  const read = new Map<OutputStyle, ChunkStyle>();
  return (style) => {
    const kept = read.get(style);
    if (kept) return kept;
    const { inverse, fg: printedFg, bg: printedBg, ...marks } = style;
    let fg = (plain ? null : printedFg) ?? palette.dim;
    let bg = plain ? null : printedBg;
    if (inverse) [fg, bg] = [bg ?? palette.bg, fg];
    const behind = bg ?? palette.bg;
    const solved =
      plain || fg.intent === "default" || behind.intent === "default"
        ? null
        : readableOn(bytes(fg), bytes(behind));
    if (solved) fg = RGBA.fromInts(...solved);
    const drawnAs = { ...marks, fg, ...(bg ? { bg } : {}) };
    read.set(style, drawnAs);
    return drawnAs;
  };
}
