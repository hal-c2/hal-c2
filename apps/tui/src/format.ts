// Small text-formatting helpers shared across the TUI: pure, render-agnostic
// string utilities.
import * as NodeUtil from "node:util";

const graphemes = new Intl.Segmenter(undefined, { granularity: "grapheme" });

/**
 * The longest start of `text` that fits in `width` display columns (not code
 * units — CJK and emoji occupy two columns), never splitting a character.
 */
export function clipCells(text: string, width: number): string {
  if (Bun.stringWidth(text) <= width) return text;
  let fitted = "";
  let used = 0;
  for (const { segment } of graphemes.segment(text)) {
    const segmentWidth = Bun.stringWidth(segment);
    if (used + segmentWidth > width) break;
    fitted += segment;
    used += segmentWidth;
  }
  return fitted;
}

/** Truncate to `width` display columns with a trailing ellipsis. */
export function clip(text: string, width: number): string {
  if (width <= 0) return "";
  if (Bun.stringWidth(text) <= width) return text;
  return `${clipCells(text, width - 1)}…`;
}

/** Truncate to `width` display columns, losing the middle to an ellipsis (a branch keeps both ends). */
export function clipMiddle(text: string, width: number): string {
  if (width <= 0) return "";
  if (Bun.stringWidth(text) <= width) return text;
  if (width === 1) return "…";
  const tail = Math.floor((width - 1) / 2);
  const head = width - 1 - tail;
  const chars = [...graphemes.segment(text)].map((part) => part.segment);
  let end = "";
  for (let i = chars.length - 1; i >= 0 && Bun.stringWidth(chars[i]! + end) <= tail; i -= 1) {
    end = chars[i]! + end;
  }
  return `${clipCells(text, head)}…${end}`;
}

/**
 * Text from the MC or a provider made safe to draw: escape sequences and control
 * characters go (the terminal would act on them), line breaks stay.
 */
export function plainLines(text: string): string {
  return (
    NodeUtil.stripVTControlCharacters(text)
      .replace(/\r\n?/g, "\n")
      .replace(/\t/g, " ")
      // oxlint-disable-next-line no-control-regex
      .replace(/[\u0000-\u0009\u000b-\u001f\u007f-\u009f]/g, "")
  );
}

/** `text` on one row: each run of line breaks becomes a space. */
export const oneLine = (text: string): string => text.replace(/\s*\n\s*/g, " ");

/**
 * `text` broken into rows of at most `width` columns: at its own newlines, then at spaces,
 * and inside a word only when the word alone is wider than a row. With `maxRows`, wrapping
 * stops once more than `maxRows` rows exist (the result then has `maxRows + 1` rows or so), so
 * a huge text costs no more than the rows kept.
 */
export function wrapCells(text: string, width: number, maxRows = Infinity): string[] {
  const rows: string[] = [];
  for (const paragraph of text.replace(/\s+$/, "").split("\n")) {
    let row = "";
    for (const word of paragraph.split(" ")) {
      if (rows.length > maxRows) return rows;
      let rest = word;
      if (Bun.stringWidth(word) > width) {
        if (row !== "") {
          rows.push(row);
          row = "";
        }
        // One pass over the word, measuring each character once, so a huge unbroken
        // word costs what it is long rather than its length squared.
        let used = 0;
        rest = "";
        for (const { segment } of graphemes.segment(word)) {
          const segmentWidth = Bun.stringWidth(segment);
          if (used + segmentWidth > width && rest !== "") {
            if (rows.length > maxRows) return rows;
            rows.push(rest);
            rest = "";
            used = 0;
          }
          rest += segment;
          used += segmentWidth;
        }
      }
      const joined = row === "" ? rest : `${row} ${rest}`;
      if (Bun.stringWidth(joined) <= width) row = joined;
      else {
        rows.push(row);
        row = rest;
      }
    }
    rows.push(row);
  }
  return rows;
}

/** Truncate then right-pad so a fixed trailing segment sits at the right edge. */
export function padClip(text: string, width: number): string {
  const clipped = clip(text, width);
  return clipped + " ".repeat(Math.max(0, width - Bun.stringWidth(clipped)));
}
