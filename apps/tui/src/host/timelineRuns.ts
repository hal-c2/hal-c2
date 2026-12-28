// A timeline item's lines, drawn a run at a time. One QML line each costs some eight native text
// buffers, of which there are about 65,000, and work in every frame whether or not it is on
// screen. One `Text` holding many lines costs what one holding a single line does, and draws only
// the rows in view. So `Timeline.qml` draws runs, and asks a run what a click on it hit.
import type { TextBufferRenderable, TextChunk } from "@opentui/core";
import { unwrapStore, type Item, type QmlEngine, type QmlTypeFactory } from "opentui-qml";

import { chipFile, chunk, plainText, type StyledText } from "./styledText.ts";
import { reorderedRows } from "./textDirection.ts";
import type { TimelineLine } from "./timelineState.ts";

/** How many lines one `Text` holds: a reply being written sets only its last run again. */
export const RUN_LINES = 100;

/** A line as the timeline draws it; a plan's lines are its Markdown alone. */
type DrawnLine = Pick<TimelineLine, "text"> & Partial<TimelineLine>;
type Part = NonNullable<TimelineLine["right"]>;

export interface TimelineRun {
  readonly lines: ReadonlyArray<DrawnLine>;
  /** The cells a row has. */
  readonly width: number;
  /** Drawn in place of the text: the run is that one line. */
  readonly image: TimelineLine["image"];
  /** Images side by side in place of the text: the run is that one line. */
  readonly tiles: NonNullable<TimelineLine["tiles"]> | null;
  /** Drawn beside the text, which wraps next to it: the run is that one line. */
  readonly right: Part | null;
}

const cellsOf = (text: string) => Bun.stringWidth(text);
const rightOf = (line: DrawnLine): Part | null => (line.right?.action ? line.right : null);

/** The blank cells that push `right` to the edge, or null when it does not fit on the text's row. */
function gapBefore(line: DrawnLine, right: Part, width: number): number | null {
  const text = plainText(line.text);
  // How wide a tab is drawn, and how many rows a line break makes, only the terminal's side knows.
  if (/[\t\n]/.test(text)) return null;
  const gap = width - cellsOf(text) - cellsOf(plainText(right.text));
  return gap < 0 ? null : gap;
}

/**
 * `lines` as runs for a box `width` cells wide. Only images, and a line with too little room
 * for its right part, are a run of their own.
 */
export function timelineRuns(
  lines: ReadonlyArray<DrawnLine>,
  width: number,
): ReadonlyArray<TimelineRun> {
  const runs: TimelineRun[] = [];
  let open: DrawnLine[] | null = null;
  for (const line of lines) {
    const image = line.image ?? null;
    const tiles = line.tiles ?? null;
    const right = rightOf(line);
    const beside = right !== null && gapBefore(line, right, width) === null ? right : null;
    if (image !== null || tiles !== null || beside !== null) {
      runs.push({ lines: [line], width, image, tiles, right: beside });
      open = null;
    } else if (open !== null && open.length < RUN_LINES) {
      open.push(line);
    } else {
      open = [line];
      runs.push({ lines: open, width, image: null, tiles: null, right: null });
    }
  }
  return runs;
}

/** The chunks one line of a run draws: its parts when it has any, its right part at the edge. */
function lineChunks(line: DrawnLine, run: TimelineRun): ReadonlyArray<TextChunk> {
  if (line.parts) return line.parts.flatMap((part) => part.text.chunks);
  const right = rightOf(line);
  const beside = run.right === null ? 0 : cellsOf(plainText(run.right.text));
  const rows = reorderedRows(line.text, run.width - beside, line.rtl ?? false, line.whole);
  const text =
    rows?.flatMap((row, index) => (index > 0 ? [chunk("\n"), ...row] : row)) ?? line.text.chunks;
  if (right === null || run.right !== null) return text;
  const gap = gapBefore(line, right, run.width) ?? 0;
  return [...text, chunk(" ".repeat(gap)), ...right.text.chunks];
}

/** All of a run's lines as the one text it draws. */
export const runText = (run: TimelineRun): StyledText => ({
  chunks: run.lines.flatMap((line, index) => [
    ...(index > 0 ? [chunk("\n")] : []),
    ...lineChunks(line, run),
  ]),
});

/** The file whose chip is at `column` of `chunks`' text line `row`. */
function fileAt(chunks: ReadonlyArray<TextChunk>, row: number, column: number) {
  let [at, end] = [0, 0];
  for (const part of chunks)
    for (const [index, text] of part.text.split("\n").entries()) {
      if (index > 0) [at, end] = [at + 1, 0];
      end += cellsOf(text);
      if (at === row && column < end) return chipFile(part);
    }
  return null;
}

/** What a click on a run does, and the code block the wheel over it pans. */
export interface RunPlace {
  readonly action: string | null;
  readonly payload: unknown;
  readonly pan: string | null;
}

/**
 * What is at `column` of the run's text line `row`, both from 0 and before wrapping. Null past
 * the last line.
 */
export function placeInRun(run: TimelineRun, row: number, column: number): RunPlace | null {
  let last = -1;
  let first = 0;
  const line = run.lines.find((entry) => {
    first = last + 1;
    last += lineChunks(entry, run)
      .map((part) => part.text)
      .join("")
      .split("\n").length;
    return row <= last;
  });
  if (!line) return null;
  const pan = line.pan ?? null;
  if (line.parts) {
    let end = 0;
    const part = line.parts.find((entry) => column < (end += cellsOf(plainText(entry.text))));
    return { action: part?.action ?? null, payload: part?.payload ?? null, pan };
  }
  const file = fileAt(lineChunks(line, run), row - first, column);
  if (file) return { action: "files.view", payload: { ...file, linked: true }, pan };
  const right = run.right === null ? rightOf(line) : null;
  const hit = right && column >= run.width - cellsOf(plainText(right.text)) ? right : line;
  return { action: hit.action ?? null, payload: hit.payload ?? null, pan };
}

// The marks a sentence puts around a word, which OpenTUI takes for a part of it.
const BEFORE_WORD = /^[("'“‘«[{]*/u;
const AFTER_WORD = /[)"'”’»\]},.;:!?…]*$/u;

/** A double-click selects the word alone, without the full stop or the brackets beside it. */
function selectBareWords(text: TextBufferRenderable) {
  const select = text.onSelectionChanged.bind(text);
  text.onSelectionChanged = (selection) => {
    const selected = select(selection);
    const span = selected && selection?.behavior === "word" ? text.getSelection() : null;
    if (span === null) return selected;
    const word = text.getSelectedText();
    const before = BEFORE_WORD.exec(word)?.[0].length ?? 0;
    const after = AFTER_WORD.exec(word)?.[0].length ?? 0;
    if (before + after > 0 && span.end - span.start > before + after)
      text["textBufferView"].setSelection(span.start + before, span.end - after);
    return selected;
  };
}

/**
 * The QML type that draws a run: a `Text` with `run`, whose `at(mouse)` is the `RunPlace` under
 * a mouse event. `TimelineText.runs(lines, width)` is `timelineRuns`.
 */
export function timelineText(Text: new (engine: QmlEngine, typeName: string) => Item) {
  class TimelineText extends Text {
    static qmlStatics = {
      // A line never changes in place, so its fields are read without tracking each.
      runs: (lines: ReadonlyArray<DrawnLine>, width: number) =>
        timelineRuns(unwrapStore(lines).map(unwrapStore), width),
    };

    constructor(engine: QmlEngine, typeName: string) {
      super(engine, typeName);
      selectBareWords(this.renderable as TextBufferRenderable);
      this.defineProperty("run", {
        type: "var",
        value: null,
        onChange: (run) => this.set("text", run ? runText(run as TimelineRun) : ""),
      });
      this.defineMethod("at", (mouse: { readonly x: number; readonly y: number }) => {
        const run = this.peek("run") as TimelineRun | null;
        if (!run || this.renderable.isDestroyed) return null;
        const { lineSources, lineStartCols } = (this.renderable as TextBufferRenderable).lineInfo;
        const row = lineSources[mouse.y];
        if (row === undefined) return null;
        const start = lineStartCols[mouse.y]! - lineStartCols[lineSources.indexOf(row)]!;
        return placeInRun(run, row, start + mouse.x);
      });
    }
  }
  return TimelineText as unknown as QmlTypeFactory;
}
