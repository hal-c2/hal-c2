// Which way a line reads, and right-to-left text in the order a terminal needs it. OpenTUI
// writes text cell by cell in the order it is stored, and most terminals (Ghostty, kitty,
// Alacritty, foot, WezTerm) show the cells as written, so Arabic or Hebrew comes out backwards
// unless it is put in visual order first. Stored lines keep their reading order, which finding,
// quoting and copying go by; only what is drawn is reordered.
import type { TextChunk } from "@opentui/core";

import { printable } from "../controlCharacters.ts";
import { clip } from "../format.ts";
import { chunk, type StyledText } from "./styledText.ts";

const RTL_LETTER =
  /[\u0590-\u08ff\ufb1d-\ufdff\ufe70-\ufefc\u{10800}-\u{10fff}\u{1e800}-\u{1efff}]/u;
const LETTER = /\p{L}/u;

/** `text` holds a letter of a right-to-left script. */
export const hasRtl = (text: string) => RTL_LETTER.test(text);

/** What a link or a file's chip opens; the chunks of one share it. */
const opens = (part: TextChunk) => part.link?.url ?? (part as { file?: object }).file;

/** Code or a link: it keeps its own direction whatever is around it, and has no vote. */
const isApart = (part: TextChunk) => (part as { code?: true }).code === true || !!opens(part);

/** Where a sentence ends: its mark is followed by a space, so "index.ts" and "v1.2" go on. */
const SENTENCE_END = /(?<=[.!?؟۔]["'”’»)\]]*)\s+/u;

/** +1 for each word that starts right to left, -1 for each other, by its first letter. */
const votes = (text: string) =>
  text.split(/\s+/u).flatMap((word) => {
    const letter = LETTER.exec(word)?.[0];
    return letter === undefined ? [] : [hasRtl(letter) ? 1 : -1];
  });
const sum = (numbers: ReadonlyArray<number>) => numbers.reduce((total, one) => total + one, 0);

/**
 * A block reads right to left when most of its sentences do, and a sentence when most of its
 * words do. Code and links do not vote; a tie goes to the first word.
 */
export function readsRtl(parts: ReadonlyArray<TextChunk>): boolean {
  if (!parts.some((part) => hasRtl(part.text))) return false;
  const text = parts.map((part) => (isApart(part) ? " " : part.text)).join("");
  const sentences = text.split(SENTENCE_END).map(votes);
  const [first = 0] = sentences.flat();
  // Only code and links: nothing around them says otherwise, so they decide after all.
  if (first === 0) return (votes(parts.map((part) => part.text).join(""))[0] ?? 0) > 0;
  const most = sum(
    sentences
      .filter((words) => words.length > 0)
      .map((words) => Math.sign(sum(words)) || words[0]!),
  );
  return (most || first) > 0;
}

/** Terminals that put right-to-left text in visual order themselves; ours would undo it. */
export const terminalReorders = (env: Record<string, string | undefined>) =>
  Boolean(env.VTE_VERSION || env.KONSOLE_VERSION || env.MLTERM) ||
  env.TERM_PROGRAM === "Apple_Terminal";

let leaveOrder = false;
/** Said once at start: whether the terminal reorders text itself (`terminalReorders`). */
export const setTerminalReorders = (reorders: boolean) => {
  leaveOrder = reorders;
};

/** What a character is to the Unicode bidirectional algorithm (UAX #9), as far as text needs it. */
type Bidi = "L" | "R" | "AL" | "EN" | "AN" | "ES" | "ET" | "CS" | "ON";

interface Cell {
  readonly text: string;
  readonly style: TextChunk;
  type: Bidi;
  level: number;
}

function bidiOf(text: string): Bidi {
  if (/^[0-9]/.test(text)) return "EN";
  if (/^[\u0660-\u0669]/.test(text)) return "AN";
  if (/^[+-]/.test(text)) return "ES";
  if (/^[#$%°€£¥]/.test(text)) return "ET";
  if (/^[.,:/]/.test(text)) return "CS";
  if (hasRtl(text)) {
    if (!/^[\p{L}\p{M}]/u.test(text)) return "ON";
    return /^[\u0590-\u05ff\ufb1d-\ufb4f]/.test(text) ? "R" : "AL";
  }
  return /^[\p{L}\p{N}]/u.test(text) ? "L" : "ON";
}

const MIRRORED = new Map(
  ["()", "[]", "{}", "<>", "«»", "‹›", "≤≥"].flatMap(([a, b]) => [
    [a!, b!],
    [b!, a!],
  ]),
);

const isBar = (text: string) => /^[\u2500-\u257f]$/.test(text);

/**
 * What stays where it is in text that reads left to right: a bar, as of a quote or a drawing, and
 * a quotation mark, so a string in code keeps its place before the numbers and strings after it.
 * A mark with right-to-left letters on both sides belongs to their text.
 */
function holdsPlace(cells: ReadonlyArray<Cell>, at: number): boolean {
  const { text } = cells[at]!;
  if (!/^["'`]$/.test(text)) return isBar(text);
  const besideRtl = (step: 1 | -1) => {
    let i = at + step;
    while (cells[i] && isSpace(cells[i]!)) i += step;
    return hasRtl(cells[i]?.text ?? "");
  };
  return !(besideRtl(-1) && besideRtl(1));
}

/** Sets the levels of `cells`, a stretch of text whose own direction is `base` (even: left to right). */
function setLevels(cells: ReadonlyArray<Cell>, base: number): void {
  const own: Bidi = base % 2 === 1 ? "R" : "L";
  const types = cells.map((cell, i) => (own === "L" && holdsPlace(cells, i) ? "L" : cell.type));
  // Numbers: in Arabic they are its own, and the marks inside or beside them belong to them.
  let strong: Bidi = own;
  types.forEach((type, i) => {
    if (type === "L" || type === "R" || type === "AL") strong = type;
    else if (type === "EN" && strong === "AL") types[i] = "AN";
  });
  types.forEach((type, i) => {
    const before = types[i - 1];
    if (before !== types[i + 1]) return;
    if (
      (type === "ES" && before === "EN") ||
      (type === "CS" && (before === "EN" || before === "AN"))
    )
      types[i] = before;
  });
  for (const step of [1, -1]) {
    for (let i = step > 0 ? 0 : types.length - 1; i >= 0 && i < types.length; i += step)
      if (types[i] === "ET" && types[i - step] === "EN") types[i] = "EN";
  }
  strong = own;
  // From here a cell is L or R, a number, or takes its direction from what is around it.
  types.forEach((type, i) => {
    if (type === "AL") types[i] = "R";
    else if (type === "ES" || type === "ET" || type === "CS") types[i] = "ON";
    if (types[i] === "L" || types[i] === "R") strong = types[i]!;
    else if (type === "EN" && strong === "L") types[i] = "L";
  });
  const side = (type: Bidi | undefined): Bidi =>
    type === "EN" || type === "AN" ? "R" : (type ?? own);
  // A pair of brackets goes one way: the text's own if anything in it does, else as what is before.
  const open: number[] = [];
  cells.forEach((cell, i) => {
    if (types[i] !== "ON") return;
    if ("([{".includes(cell.text)) open.push(i);
    else if (")]}".includes(cell.text)) {
      const from = open.findLastIndex((at) => MIRRORED.get(cells[at]!.text) === cell.text);
      if (from < 0) return;
      const start = open[from]!;
      open.length = from;
      const inside = types
        .slice(start + 1, i)
        .filter((type) => type !== "ON")
        .map(side);
      if (inside.length === 0) return;
      const before = side(types.slice(0, start).findLast((type) => type !== "ON"));
      types[start] = types[i] = inside.includes(own) ? own : before;
    }
  });
  for (let i = 0; i < types.length; i += 1) {
    if (types[i] !== "ON") continue;
    let end = i;
    while (types[end] === "ON") end += 1;
    const before = side(types[i - 1]);
    types.fill(before === side(types[end]) ? before : own, i, end);
  }
  cells.forEach((cell, i) => {
    const type = types[i]!;
    cell.level =
      base + (base % 2 === 1 ? (type === "R" ? 0 : 1) : type === "L" ? 0 : type === "R" ? 1 : 2);
  });
}

const graphemes = new Intl.Segmenter();

/** A line's characters with their levels; code and links are set as one, inside the text around them. */
function cellsOf(parts: ReadonlyArray<TextChunk>, rtl: boolean): Cell[] {
  const line: Cell[] = [];
  const outer: Cell[] = [];
  const apart: { readonly place: Cell; readonly cells: Cell[]; readonly rtl: boolean }[] = [];
  let last: TextChunk | null = null;
  for (const part of parts) {
    const cells = Array.from(
      graphemes.segment(part.text.replaceAll("\t", "  ")),
      ({ segment }) => ({
        text: segment,
        style: part,
        type: bidiOf(segment),
        level: 0,
      }),
    );
    line.push(...cells);
    if (!isApart(part)) outer.push(...cells);
    else if (last && opens(last) && opens(last) === opens(part)) apart.at(-1)!.cells.push(...cells);
    else {
      const place: Cell = { text: "", style: part, type: "ON", level: 0 };
      outer.push(place);
      apart.push({ place, cells, rtl: !!opens(part) && (votes(part.text)[0] ?? 0) > 0 });
    }
    last = part;
  }
  setLevels(outer, rtl ? 1 : 0);
  for (const { place, cells, rtl: own } of apart)
    setLevels(cells, place.level + ((place.level % 2 === 1) === own ? 0 : 1));
  return line;
}

const isSpace = (cell: Cell) => /^\s/.test(cell.text);
const width = (cells: ReadonlyArray<Cell>) =>
  cells.reduce((total, cell) => total + Bun.stringWidth(cell.text), 0);

/** `cells` on rows of `room`, broken at spaces where they can be; the space at a break goes. */
function rowsOf(cells: ReadonlyArray<Cell>, room: number): Cell[][] {
  const rows: Cell[][] = [];
  let row: Cell[] = [];
  let used = 0;
  // Just past the last space of `row`.
  let breakAt = 0;
  for (const cell of cells) {
    if (cell.text === "\n") {
      rows.push(row);
      row = [];
      used = breakAt = 0;
      continue;
    }
    const space = isSpace(cell);
    const cells = Bun.stringWidth(cell.text);
    if (used + cells > room) {
      const words = row.slice(breakAt);
      // A word wider than a row is cut, and so is one behind nothing but an indent.
      const cut = space || row.slice(0, breakAt).every(isSpace);
      const full = cut ? row : row.slice(0, breakAt);
      rows.push(full.slice(0, full.findLastIndex((one) => !isSpace(one)) + 1));
      row = cut ? [] : words;
      used = width(row);
      breakAt = 0;
      if (space) continue;
    }
    row.push(cell);
    used += cells;
    if (space) breakAt = row.length;
  }
  return [...rows, row];
}

/** A row's cells from left to right. */
function inOrder(row: ReadonlyArray<Cell>): Cell[] {
  const cells = [...row];
  for (let level = Math.max(0, ...cells.map((cell) => cell.level)); level > 0; level -= 1) {
    for (let i = 0; i < cells.length; i += 1) {
      let end = i;
      while (end < cells.length && cells[end]!.level >= level) end += 1;
      if (end > i) cells.splice(i, end - i, ...cells.slice(i, end).toReversed());
      i = end;
    }
  }
  return cells.map((cell) =>
    cell.level % 2 === 1 ? { ...cell, text: MIRRORED.get(cell.text) ?? cell.text } : cell,
  );
}

function chunksOf(cells: ReadonlyArray<Cell>): TextChunk[] {
  const chunks: TextChunk[] = [];
  let last: TextChunk | null = null;
  for (const { text, style } of cells) {
    const before = style === last ? chunks.pop() : undefined;
    chunks.push({ ...style, text: (before?.text ?? "") + text });
    last = style;
  }
  return chunks;
}

/** A table's cell between its bars: text reading right to left stands on the right, unless aligned. */
function tableCell(cells: ReadonlyArray<Cell>): Cell[] {
  const start = cells.findIndex((cell) => !isSpace(cell));
  if (start < 0) return [...cells];
  const end = cells.findLastIndex((cell) => !isSpace(cell)) + 1;
  const parts = cells.slice(start, end).map((cell) => ({ ...cell.style, text: cell.text }));
  const rtl = readsRtl(parts);
  const words = inOrder(cellsOf(parts, rtl));
  const [before, after] = [cells.slice(0, start), cells.slice(end)];
  return rtl && start === 0 ? [...after, ...words] : [...before, ...words, ...after];
}

/**
 * `visualRows` for a line that has right-to-left text in it, or null for one that OpenTUI may
 * wrap and draw by itself.
 */
export const reorderedRows = (text: StyledText, room: number, rtl: boolean, whole = false) =>
  !rtl && (leaveOrder || !text.chunks.some((part) => hasRtl(part.text)))
    ? null
    : visualRows(text, room, rtl, whole);

/** A row of `room` cells as the terminal is to show it, against the right edge when `rtl`. */
function drawnRow(row: ReadonlyArray<Cell>, room: number, rtl: boolean): TextChunk[] {
  const chunks = chunksOf(leaveOrder ? row : inOrder(row));
  const spare = room - width(row);
  return rtl && spare > 0 ? [chunk(" ".repeat(spare)), ...chunks] : chunks;
}

/**
 * A line as the rows it is drawn on in `room` cells: its words in the order the terminal is to
 * show them, and against the right edge when it reads right to left. A line of a table or a
 * diagram is `whole`: one row, whatever its width, each cell between its bars read by itself.
 */
export function visualRows(
  text: StyledText,
  room: number,
  rtl: boolean,
  whole = false,
): TextChunk[][] {
  if (whole && leaveOrder) return [[...text.chunks]];
  const line = cellsOf(text.chunks, rtl);
  if (whole && line.some((cell) => isBar(cell.text))) {
    const drawn: Cell[] = [];
    let cell: Cell[] = [];
    for (const one of line) {
      if (!isBar(one.text)) cell.push(one);
      else {
        drawn.push(...tableCell(cell), one);
        cell = [];
      }
    }
    return [chunksOf([...drawn, ...tableCell(cell)])];
  }
  return rowsOf(line, Math.max(1, room)).map((row) => drawnRow(row, room, rtl));
}

/** Plain text as chunks, with what stands in backticks told apart as code. */
export const proseChunks = (text: string): TextChunk[] =>
  text
    .split(/(```[^]*?(?:```|$)|`[^`\n]+`)/)
    .filter((part) => part !== "")
    .map((part) => (part.startsWith("`") ? { ...chunk(part), code: true } : chunk(part)));

/**
 * Plain text that has right-to-left words in it, on at most `most` rows of `room` cells: one
 * with more to say ends in an ellipsis, where it is read to.
 */
export function drawnRows(text: string, room: number, most: number): string[] {
  const parts = proseChunks(printable(text).trimEnd());
  const rtl = readsRtl(parts);
  const rows = rowsOf(cellsOf(parts, rtl), Math.max(1, room));
  if (rows.length > most) {
    const last = rows[most - 1]!;
    while (last.length > 0 && width(last) + 2 > room) last.pop();
    last.push(...cellsOf([chunk(" …")], rtl));
  }
  return rows.slice(0, most).map((row) =>
    drawnRow(row, room, rtl)
      .map((part) => part.text)
      .join(""),
  );
}

/** A label of one line, cut to `room` cells at its end, in the order the terminal is to show it. */
export function drawnLabel(label: string, room: number): string {
  const cut = clip(label, room);
  if (leaveOrder || !hasRtl(cut)) return cut;
  const parts = proseChunks(cut);
  return inOrder(cellsOf(parts, readsRtl(parts)))
    .map((cell) => cell.text)
    .join("");
}
