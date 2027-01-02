// A timeline item's lines, drawn a run at a time. One QML line each costs some eight native text
// buffers, of which there are about 65,000, and work in every frame whether or not it is on
// screen. One `Text` holding many lines costs what one holding a single line does, and draws only
// the rows in view. So `Timeline.qml` draws runs, and asks a run what a click on it hit.
import type {
  CliRenderer,
  Renderable,
  Selection,
  TextBufferRenderable,
  TextChunk,
} from "@opentui/core";
import { unwrapStore, type Item, type QmlEngine, type QmlTypeFactory } from "opentui-qml";

import { drawsAsk } from "./drawnAsks.ts";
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
  /** An opened thought's box in place of the text: the run is that one line. */
  readonly box: NonNullable<TimelineLine["box"]> | null;
  /** Drawn beside the text, which wraps next to it: the run is that one line. */
  readonly right: Part | null;
  /** The approval (`askKey`) whose lines these all are, so its rows are this text's; "" for none. */
  readonly ask: string;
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
 * `lines` as runs for a box `width` cells wide. Only images, boxes, and a line with too little room
 * for its right part, are a run of their own.
 */
export function timelineRuns(
  lines: ReadonlyArray<DrawnLine>,
  width: number,
): ReadonlyArray<TimelineRun> {
  const runs: TimelineRun[] = [];
  let open: DrawnLine[] | null = null;
  let asked = "";
  for (const line of lines) {
    const ask = line.ask?.ask ?? "";
    if (ask !== asked) open = null;
    asked = ask;
    const image = line.image ?? null;
    const tiles = line.tiles ?? null;
    const box = line.box ?? null;
    const right = rightOf(line);
    const beside = right !== null && gapBefore(line, right, width) === null ? right : null;
    if (image !== null || tiles !== null || box !== null || beside !== null) {
      runs.push({ lines: [line], width, image, tiles, box, right: beside, ask });
      open = null;
    } else if (open !== null && (ask !== "" || open.length < RUN_LINES)) {
      open.push(line);
    } else {
      open = [line];
      runs.push({ lines: open, width, image: null, tiles: null, box: null, right: null, ask });
    }
  }
  return runs;
}

/** `line`'s rows as a terminal that keeps the order it is given has to draw them, or null. */
function reordered(line: DrawnLine, run: TimelineRun) {
  const beside = run.right === null ? 0 : cellsOf(plainText(run.right.text));
  return reorderedRows(line.text, run.width - beside, line.rtl ?? false, line.whole);
}

/** The chunks one line of a run draws: its parts when it has any, its right part at the edge. */
function lineChunks(line: DrawnLine, run: TimelineRun): ReadonlyArray<TextChunk> {
  if (line.parts) return line.parts.flatMap((part) => part.text.chunks);
  const right = rightOf(line);
  const rows = reordered(line, run);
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

/** The chunk at `column` of `chunks`' text line `row`. */
function chunkAt(chunks: ReadonlyArray<TextChunk>, row: number, column: number) {
  let [at, end] = [0, 0];
  for (const part of chunks)
    for (const [index, text] of part.text.split("\n").entries()) {
      if (index > 0) [at, end] = [at + 1, 0];
      end += cellsOf(text);
      if (at === row && column < end) return part;
    }
  return null;
}

/** The file whose chip is at `column` of `chunks`' text line `row`. */
export function fileAt(chunks: ReadonlyArray<TextChunk>, row: number, column: number) {
  const part = chunkAt(chunks, row, column);
  return part && chipFile(part);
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
  const part = chunkAt(lineChunks(line, run), row - first, column);
  const file = part && chipFile(part);
  if (file) return { action: "files.view", payload: { ...file, linked: true }, pan };
  const url = part?.link?.url;
  if (url && line.commits?.includes(url)) return { action: "link.open", payload: { url }, pan };
  const right = run.right === null ? rightOf(line) : null;
  const hit = right && column >= run.width - cellsOf(plainText(right.text)) ? right : line;
  return { action: hit.action ?? null, payload: hit.payload ?? null, pan };
}

/**
 * The text of a run's drawn characters `from` to `to`, to be read or pasted elsewhere: without
 * the controls beside or between its lines, and a line drawn in another order is given whole, as
 * it was written.
 */
export function selectedInRun(run: TimelineRun, from: number, to: number): string {
  const selected: string[] = [];
  let next = 0;
  for (const line of run.lines) {
    const start = next;
    next += plainText({ chunks: lineChunks(line, run) }).length + 1;
    if (line.parts || from >= next || to <= start) continue;
    const text = plainText(line.text);
    selected.push(reordered(line, run) ? text : text.slice(Math.max(0, from - start), to - start));
  }
  return selected.join("\n");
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

/** The texts that draw runs: only these are copied from. */
const runTexts = new WeakSet<Renderable>();

const watched = new WeakSet<CliRenderer>();

/**
 * Drops the selection a click leaves, which holds no text: OpenTUI takes a Ctrl+click for the
 * end of the selection there is, and nothing is told of that click.
 */
function dropEmptySelections(renderer: CliRenderer) {
  if (watched.has(renderer)) return;
  watched.add(renderer);
  renderer.on("selection", ({ anchor, focus, behavior }: Selection) => {
    // Not `clearSelection`: that forgets the click too, and the next would not select a word.
    if (behavior === "cell" && anchor.x === focus.x && anchor.y === focus.y)
      renderer["clearSelectionState"]();
  });
}

/** Makes the text selected in `text` what `selectedInRun` gives for the run it draws. */
function selectAsWritten(text: TextBufferRenderable, shown: () => TimelineRun | null) {
  runTexts.add(text);
  const drawn = text.getSelectedText.bind(text);
  text.getSelectedText = () => {
    const selected = drawn();
    const span = text.getSelection();
    const run = shown();
    if (!span || !run) return selected;
    // The selection is in cells; what comes before it says how many characters those are.
    const view = text["textBufferView"];
    let from = 0;
    if (span.start > 0) {
      view.setSelection(0, span.start);
      from = drawn().length;
      view.setSelection(span.start, span.end);
    }
    return selectedInRun(run, from, from + selected.length);
  };
}

// The press each renderer is following, dropped by the next one.
const followed = new WeakMap<
  CliRenderer,
  { readonly pressed: Selection; readonly letGo: (selection: Selection) => void }
>();

/**
 * Follows a press on a run's text until the button is let go: `click` when it stayed where it
 * was, and `copy` with the text when it selected some, by dragging or, where a click does nothing
 * (`acts`), as the second press on a word. A press that begins no selection, as with another
 * button or as one the terminal reported twice, clicks at once.
 */
function followPress(
  renderer: CliRenderer,
  acts: boolean,
  click: () => void,
  copy: (text: string) => void,
) {
  const before = followed.get(renderer);
  if (before) renderer.off("selection", before.letGo);
  followed.delete(renderer);
  const pressed = renderer.getSelection();
  // A press while the button is down clears the selection, so its end is never told.
  if (!pressed?.isDragging || before?.pressed === pressed) return click();
  const { behavior, focus } = pressed;
  const letGo = (selection: Selection) => {
    followed.delete(renderer);
    if (selection !== pressed) return;
    const stayed = selection.focus.x === focus.x && selection.focus.y === focus.y;
    if (stayed && (acts || behavior === "cell")) return click();
    selection.updateSelectedRenderables(
      selection.selectedRenderables.filter((text) => runTexts.has(text)),
    );
    const text = selection.getSelectedText();
    if (text.trim() !== "") copy(text);
    else if (stayed) click();
  };
  followed.set(renderer, { pressed, letGo });
  renderer.once("selection", letGo);
}

/** A link clicked with a modifier held is for the browser, as in one. */
const withModifier = (
  place: RunPlace | null,
  held: { shift: boolean; alt: boolean; ctrl: boolean } | undefined,
): RunPlace | null =>
  place?.action === "link.open" && (held?.ctrl || held?.alt || held?.shift)
    ? { ...place, payload: { ...(place.payload as object), browser: true } }
    : place;

/**
 * The QML type that draws a run: a `Text` with `run`, whose `at(mouse)` is the `RunPlace` under
 * a mouse event, and whose `press(mouse, click, copy)` calls `click` with that place once the
 * button is let go, or `copy` with the text when the user dragged over some or picked a word.
 * `TimelineText.runs(lines, width)` is `timelineRuns`.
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
      const text = this.renderable as TextBufferRenderable;
      dropEmptySelections(text.ctx as CliRenderer);
      selectBareWords(text);
      // The approval this text asks for, its run's unless it is set.
      this.defineProperty("ask", { type: "var", value: "" });
      drawsAsk(
        text,
        () => (this.peek("ask") as string) || (this.peek("run") as TimelineRun | null)?.ask || "",
      );
      selectAsWritten(text, () => this.peek("run") as TimelineRun | null);
      this.defineProperty("run", {
        type: "var",
        value: null,
        onChange: (run) => this.set("text", run ? runText(run as TimelineRun) : ""),
      });
      const at = (mouse: { readonly x: number; readonly y: number }) => {
        const run = this.peek("run") as TimelineRun | null;
        if (!run || text.isDestroyed) return null;
        const { lineSources, lineStartCols } = text.lineInfo;
        const row = lineSources[mouse.y];
        if (row === undefined) return null;
        const start = lineStartCols[mouse.y]! - lineStartCols[lineSources.indexOf(row)]!;
        return placeInRun(run, row, start + mouse.x);
      };
      this.defineMethod("at", at);
      this.defineMethod(
        "press",
        (
          mouse: {
            readonly x: number;
            readonly y: number;
            readonly modifiers?: { shift: boolean; alt: boolean; ctrl: boolean };
          },
          click: (place: RunPlace | null) => void,
          copy: (text: string) => void,
        ) => {
          const place = withModifier(at(mouse), mouse.modifiers);
          followPress(text.ctx as CliRenderer, !!place?.action, () => click(place), copy);
        },
      );
    }
  }
  return TimelineText as unknown as QmlTypeFactory;
}
