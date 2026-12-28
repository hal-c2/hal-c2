import { TextBuffer, TextBufferView, type LineInfo } from "@opentui/core";

import type { LinePlace, LineSpan } from "./styledText.ts";

// Where a text found in the open thread is in the text drawn for it. The MC says which of an
// entry's matches is selected (`orchestration.searchThread`), never an offset: only the client
// has its own drawing. So the two compare alike (the MC's `HalC2.TextFold`): letter case,
// accents and the shape of an apostrophe do not count, and any run of whitespace is one space.

/** A text as it is compared, and for each code unit of it where the source of that is. */
interface Folded {
  readonly text: string;
  /** Null when each code unit is its own source. */
  readonly starts: Int32Array | null;
  readonly ends: Int32Array | null;
}

const PLAIN = /^[\x20-\x7e]*$/;
const SPACE = /\s/;
const MARKS = /\p{Mn}/gu;
const APOSTROPHES = /[’‘ʼ]/g;

function fold(text: string): Folded {
  if (PLAIN.test(text) && !text.includes("  ")) {
    return { text: text.toLowerCase(), starts: null, ends: null };
  }
  let folded = "";
  const starts: number[] = [];
  const ends: number[] = [];
  let at = 0;
  for (const point of text) {
    const end = at + point.length;
    const units = SPACE.test(point)
      ? folded.endsWith(" ")
        ? ""
        : " "
      : point.normalize("NFD").replace(MARKS, "").toLowerCase().replace(APOSTROPHES, "'");
    // An accent of its own, or more whitespace, belongs to what it follows.
    if (units === "" && ends.length > 0) ends[ends.length - 1] = end;
    folded += units;
    for (let unit = 0; unit < units.length; unit += 1) {
      starts.push(at);
      ends.push(end);
    }
    at = end;
  }
  return { text: folded, starts: Int32Array.from(starts), ends: Int32Array.from(ends) };
}

export interface Matches {
  readonly count: number;
  /** Match number `index` as `[from, to)` in the text searched. */
  readonly place: (index: number) => { readonly from: number; readonly to: number };
}

/** Every place `query` is in `text`, in order; no two overlap. */
export function findAll(text: string, query: string): Matches {
  const needle = fold(query).text.trim();
  const found: number[] = [];
  const folded = fold(text);
  if (needle !== "") {
    let at = folded.text.indexOf(needle);
    while (at >= 0) {
      found.push(at);
      at = folded.text.indexOf(needle, at + needle.length);
    }
  }
  return {
    count: found.length,
    place: (index) => {
      const first = found[index]!;
      const last = first + needle.length - 1;
      return { from: folded.starts?.[first] ?? first, to: folded.ends?.[last] ?? last + 1 };
    },
  };
}

let last: { readonly text: string; readonly query: string; readonly matches: Matches } | null =
  null;

/**
 * `findAll`, kept for the text and query asked about last: the timeline is drawn again for
 * each match stepped to, and a message can hold hundreds of thousands of them.
 */
export function matchesIn(text: string, query: string): Matches {
  if (last?.query !== query || last.text !== text) {
    last = { text, query, matches: findAll(text, query) };
  }
  return last.matches;
}

/**
 * Match number `occurrence` of `query` in `lines`: the last one when they have fewer, as the MC
 * counts the text written and a client draws it its own way. Null when they have none.
 */
export function findMatch(
  lines: ReadonlyArray<string>,
  query: string,
  occurrence: number,
): LineSpan | null {
  const matches = matchesIn(lines.join("\n"), query);
  if (matches.count === 0) return null;
  const { from, to } = matches.place(Math.min(occurrence, matches.count - 1));
  const placeOf = (offset: number) => {
    let line = 0;
    let at = offset;
    while (at > lines[line]!.length) at -= lines[line++]!.length + 1;
    return { line, at };
  };
  return { from: placeOf(from), to: placeOf(to) };
}

let drawn: {
  readonly text: string;
  readonly width: number;
  readonly rows: LineInfo | null;
} | null = null;

/** The row a place in `lines` is on when they are drawn `width` cells wide, from 0. */
export function wrappedRow(
  lines: ReadonlyArray<string>,
  { line, at }: LinePlace,
  width: number,
): number {
  const text = lines.join("\n");
  // Kept like the matches: a step in a long message is another place in the same rows.
  if (drawn?.text !== text || drawn.width !== width) {
    drawn = { text, width, rows: wrap(text, width) };
  }
  if (drawn.rows === null) return line;
  const { lineSources, lineStartCols } = drawn.rows;
  const column = Bun.stringWidth(lines[line]!.slice(0, at));
  const first = lineSources.indexOf(line);
  let row = first;
  while (lineSources[row + 1] === line && lineStartCols[row + 1]! - lineStartCols[first]! <= column)
    row += 1;
  return Math.max(0, row);
}

/** Null when a timeline of many thousand lines holds every native buffer there is. */
function wrap(text: string, width: number): LineInfo | null {
  let buffer: TextBuffer | null = null;
  let view: TextBufferView | null = null;
  try {
    buffer = TextBuffer.create("unicode");
    view = TextBufferView.create(buffer);
    buffer.setText(text);
    view.setWrapMode("word");
    view.setWrapWidth(Math.max(1, width));
    return view.lineInfo;
  } catch {
    return null;
  } finally {
    view?.destroy();
    buffer?.destroy();
  }
}
