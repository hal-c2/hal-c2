import { breakCells, clip, wrapCells } from "../format.ts";
import type { Palette } from "../theme.ts";
import { chunk, styled, type ChunkStyle, type StyledText } from "./styledText.ts";

/** What the panel under the timeline has to say, before it is fitted to the rows there are. */
export interface ApprovalAsk {
  readonly icon: string;
  /** "1/3" with several waiting, "" with one. */
  readonly countText: string;
  readonly title: string;
  /** The requests it holds: the active one, or with that one on its own row, only others. */
  readonly items: ReadonlyArray<{
    readonly requestId: string;
    readonly label: string;
    readonly active: boolean;
    readonly failure: string;
    /** Its `askKey`. */
    readonly ask: string;
  }>;
  readonly reason: string;
  readonly why: string;
  readonly warnings: ReadonlyArray<{ readonly decision: string; readonly text: string }>;
  /** The keys that answer it, the ones to keep longest with the lowest `rank`. */
  readonly answers: ReadonlyArray<{ readonly text: string; readonly rank: number }>;
  /** The approving and declining keys alone ("^A/^R"), for a row they share with the command. */
  readonly answerKeys: string;
  /** How another request is chosen, "" with no other. */
  readonly select: string;
  readonly problem: string;
  /** The key that shows more of a command that is cut, "" when none does. */
  readonly moreKey: string;
}

export interface ApprovalForm {
  readonly border: boolean;
  /** The rows it takes, its border among them; never more than there are. */
  readonly rows: number;
  /** Its texts from the top, each already broken into its `rows`. */
  readonly parts: ReadonlyArray<{
    readonly name: string;
    readonly text: StyledText;
    readonly rows: number;
    /** The request it asks for, "" for any other text. */
    readonly ask: string;
  }>;
  /** It shows what the request asks for (its start, when `pages` is more than one). */
  readonly readable: boolean;
  /** How many pages the command takes in the rows it has. */
  readonly pages: number;
}

type Part = ApprovalForm["parts"][number];

const BORDER_ROWS = 2;
/** The cells of a command a row shows at least. */
const LEAST_CELLS = 4;
const cells = (text: string) => Bun.stringWidth(text);

export const TOO_SHORT = "Make the terminal taller to read";

/** What goes first when there are too few rows, one after another. */
const LEAVES_OUT = ["border", "reason", "others", "select", "title", "failure", "keys", "heading"];

/**
 * The approval panel in at most `room` rows of `width` cells (its padding left out). It leaves
 * out what the decision needs least until the rest fits; then the command is cut, to be read a
 * `page` at a time. A warning about an answer stays as long as the command does, and with no row
 * for the command it says only that the terminal is too short: `readable` is false.
 */
export function approvalForm(
  ask: ApprovalAsk,
  width: number,
  room: number,
  page: number,
  palette: Palette,
): ApprovalForm {
  for (let gone = 0; gone <= LEAVES_OUT.length; gone += 1) {
    const without = new Set(LEAVES_OUT.slice(0, gone));
    const border = !without.has("border");
    const parts = wholeParts(ask, border ? width - 2 : width, without, palette);
    const rows = rowsOf(parts) + (border ? BORDER_ROWS : 0);
    if (rows <= room) return { border, rows, parts, readable: true, pages: 1 };
  }
  return cutForm(ask, width, room, page, palette);
}

const rowsOf = (parts: ReadonlyArray<Part>) => parts.reduce((sum, part) => sum + part.rows, 0);

const part = (name: string, rows: ReadonlyArray<string>, style: ChunkStyle): Part => ({
  name,
  text: styled(chunk(rows.join("\n"), style)),
  rows: rows.length,
  ask: "",
});

/** The request the panel is about: the one its keys answer, else the first it names. */
const named = (ask: ApprovalAsk) => ask.items.find((item) => item.active) ?? ask.items[0];

function wholeParts(
  ask: ApprovalAsk,
  width: number,
  without: ReadonlySet<string>,
  palette: Palette,
): Part[] {
  const text = (name: string, said: string, fg: Palette["text"]) =>
    said === "" ? [] : [part(name, wrapCells(said, width), { fg })];
  const headed = !without.has("heading");
  const heading = without.has("title") ? ask.title : "Approval required";
  const items = without.has("others") ? [named(ask)!] : ask.items;
  const keys = ask.answers.map((answer) => answer.text);
  // With nothing to answer here, how to choose the request is what the keys are for.
  const select = keys.length === 0 || !without.has("select") ? ask.select : "";
  return [
    ...(headed
      ? [
          {
            name: "approvalHeading",
            text: styled(
              chunk(clip(`${ask.icon} ${heading}`, width - cells(ask.countText) - 2), {
                fg: palette.error,
              }),
              ask.countText !== "" && chunk(`  ${ask.countText}`, { fg: palette.dim }),
            ),
            rows: 1,
            ask: "",
          },
        ]
      : []),
    ...(headed && !without.has("title") ? text("approvalTitle", ask.title, palette.text) : []),
    ...items.flatMap((item) => [
      commandPart(item, wrapCells(labelOf(item, ask, headed), width - 2), palette),
      ...(item.failure === "" || without.has("failure")
        ? []
        : [
            part(
              `approvalFailure-${item.requestId}`,
              wrapCells(item.failure, width - 2).map((row) => `  ${row}`),
              { fg: palette.error },
            ),
          ]),
    ]),
    ...(without.has("reason")
      ? []
      : [
          ...text("approvalReason", ask.reason, palette.dim),
          ...text("approvalWhy", ask.why, palette.warning),
        ]),
    ...ask.warnings.flatMap(({ decision, text: said }) =>
      text(`approvalWarning-${decision}`, said, palette.warning),
    ),
    ...(without.has("keys")
      ? keysRow(ask, select, width, palette)
      : text("approvalHint", [select, ...keys].filter(Boolean).join(" · "), palette.dim)),
    ...(without.has("keys")
      ? text("approvalProblem", clip(ask.problem, width), palette.error)
      : text("approvalProblem", ask.problem, palette.error)),
  ];
}

/** The command or file with its kind, and its place among several when no heading says it. */
const labelOf = (item: { readonly label: string }, ask: ApprovalAsk, headed: boolean) =>
  headed || ask.countText === "" ? item.label : `${ask.countText} ${item.label}`;

function commandPart(
  item: ApprovalAsk["items"][number],
  rows: ReadonlyArray<string>,
  palette: Palette,
  marker = item.active ? "▸ " : "  ",
  after: ReadonlyArray<ReturnType<typeof chunk>> = [],
): Part {
  return {
    name: `approval-${item.requestId}`,
    text: styled(
      chunk(marker, { fg: item.active ? palette.accent : palette.dim }),
      chunk(rows.join("\n  "), { fg: item.active ? palette.text : palette.dim }),
      ...after,
    ),
    rows: rows.length,
    ask: item.ask,
  };
}

/** The keys on one row: as many answers as fit whole, in their own order. */
function keysRow(ask: ApprovalAsk, select: string, width: number, palette: Palette): Part[] {
  const offered = [...(select === "" ? [] : [{ text: select, rank: -1 }]), ...ask.answers];
  let shown: typeof offered = [];
  for (const answer of offered.toSorted((a, b) => a.rank - b.rank)) {
    const next = offered.filter((each) => shown.includes(each) || each === answer);
    if (cells(next.map((each) => each.text).join(" · ")) <= width) shown = next;
  }
  const said = shown.length > 0 ? shown.map((each) => each.text).join(" · ") : ask.answerKeys;
  return said === "" ? [] : [part("approvalHint", [clip(said, width)], { fg: palette.dim })];
}

function tooShort(width: number, room: number, palette: Palette): ApprovalForm {
  const parts =
    room < 1 ? [] : [part("approvalTooShort", [clip(TOO_SHORT, width)], { fg: palette.warning })];
  return { border: false, rows: parts.length, parts, readable: false, pages: 1 };
}

/** The command in the rows that are left, with the warnings and the keys under it. */
function cutForm(
  ask: ApprovalAsk,
  width: number,
  room: number,
  page: number,
  palette: Palette,
): ApprovalForm {
  const item = named(ask)!;
  const warnings = ask.warnings.map(({ decision, text }) =>
    part(`approvalWarning-${decision}`, [clip(text, width)], { fg: palette.warning }),
  );
  const below = room - warnings.length;
  if (below < 1) return tooShort(width, room, palette);
  const keys =
    ask.problem === ""
      ? keysRow(ask, ask.answers.length === 0 ? ask.select : "", width, palette)
      : [part("approvalProblem", [clip(ask.problem, width)], { fg: palette.error })];
  // With a single row the keys stand behind the command, and with few cells in it they, then the
  // key that turns the page, leave them to the command.
  const roomy = (taken: string) => width - 2 - cells(taken) >= LEAST_CELLS;
  const keyed = ask.moreKey === "" ? " …" : ` … ${ask.moreKey}`;
  const behind = `  ${ask.answerKeys}`;
  const beside = below === 1 && ask.answerKeys !== "" && roomy(keyed + behind) ? behind : "";
  const mark = roomy(keyed + beside) ? keyed : " …";
  const rows = below === 1 ? 1 : below - keys.length;
  const label = labelOf(item, ask, false);
  const wide = Math.max(1, width - 2 - cells(beside));
  const tail = beside === "" ? [] : [chunk(beside, { fg: palette.dim })];
  const under = below === 1 ? [] : keys;
  const whole = wrapCells(label, wide);
  // A warning that is cut is read in full after the command.
  const cutWarnings = ask.warnings.filter(({ text }) => cells(text) > width);
  if (whole.length <= rows && cutWarnings.length === 0) {
    const parts = [commandPart(item, whole, palette, undefined, tail), ...warnings, ...under];
    return { border: false, rows: rowsOf(parts), parts, readable: true, pages: 1 };
  }
  // What a row gives to the mark is given by every row, so no page loses a word to it.
  const cellsIn = Math.max(1, wide - cells(mark));
  const read = [label, ...cutWarnings.map(({ text }) => text)].flatMap((text) =>
    // Read word for word, so every row is filled: a long first word is not left for the next page.
    text.split("\n").flatMap((line) => breakCells(line, cellsIn, Infinity)),
  );
  // The kind of request and its place among several are not yet what it asks for.
  const before = cells(label.slice(0, label.indexOf(": ") + 2));
  if (rows * cellsIn < before + LEAST_CELLS) return tooShort(width, room, palette);
  const pages = Math.ceil(read.length / rows);
  const at = Math.min(page, pages - 1);
  // The last page is as tall as the others, so turning to it moves nothing.
  const shown = Array.from({ length: rows }, (_, row) => read[at * rows + row] ?? "");
  const parts = [
    commandPart(item, shown, palette, at > 0 ? "… " : undefined, [
      ...(at < pages - 1 ? [chunk(mark, { fg: palette.accent })] : []),
      ...tail,
    ]),
    ...warnings,
    ...under,
  ];
  return { border: false, rows: rowsOf(parts), parts, readable: true, pages };
}
