// Markdown lists as the prompt's keys edit them: Tab nests an item under the one above, Shift+Tab
// moves it back out, and a new line on an empty item leaves a level. Pure: each takes the text
// and where the caret is, and gives both back, or null where the key means something else.

export interface PromptEdit {
  readonly text: string;
  readonly caret: number;
}

export type EditPrompt = (text: string, caret: number) => PromptEdit | null;

interface Item {
  readonly indent: number;
  /** Null for a bullet. */
  readonly number: number | null;
  /** The bullet, or what follows the number. */
  readonly mark: string;
  readonly content: string;
}

const ITEM = /^( *)(?:([-*+])|(\d{1,9})([.)])) (.*)$/;
const EMPTY = /^(\[[ xX]\])? *$/;
const FENCE = /^ *(```|~~~)/;

const itemOf = (line: string): Item | null => {
  const [, indent, bullet, number, after, content] = ITEM.exec(line) ?? [];
  if (indent === undefined || content === undefined) return null;
  return {
    indent: indent.length,
    number: number === undefined ? null : Number(number),
    mark: bullet ?? after!,
    content,
  };
};

const marker = ({ number, mark }: Item) => (number === null ? mark : `${number}${mark}`);
/** Where an item's text starts, which is where a list nested under it does. */
const textAt = (item: Item) => item.indent + marker(item).length + 1;
const lineOf = (item: Item) => `${" ".repeat(item.indent)}${marker(item)} ${item.content}`;
const indentOf = (line: string) => line.length - line.trimStart().length;
const blank = (line: string) => line.trim() === "";

/** The line after the item at `at` and all that is nested in it. */
const endOf = (lines: ReadonlyArray<string>, at: number, indent: number) => {
  let end = at + 1;
  for (let line = end; line < lines.length; line += 1) {
    if (blank(lines[line]!)) continue;
    if (indentOf(lines[line]!) <= indent) break;
    end = line + 1;
  }
  return end;
};

/** The nearest item above `at` that is indented by `indent` or less, if the list goes on to it. */
const itemAbove = (lines: ReadonlyArray<string>, at: number, indent: number) => {
  for (let line = at - 1; line >= 0; line -= 1) {
    if (blank(lines[line]!) || indentOf(lines[line]!) > indent) continue;
    const item = itemOf(lines[line]!);
    return item && { line, item };
  }
  return null;
};

/** The last item of the list nested right under the lines from `from` to `to`. */
const lastNested = (lines: ReadonlyArray<string>, from: number, to: number) => {
  let last: Item | null = null;
  for (const line of lines.slice(from, to)) {
    const item = itemOf(line);
    if (item && (!last || item.indent <= last.indent)) last = item;
  }
  return last;
};

/** Moves the lines from `from` to `to` along with the item they are nested in. */
const shift = (lines: string[], from: number, to: number, by: number) => {
  for (let line = from; line < to; line += 1) {
    if (blank(lines[line]!)) continue;
    lines[line] =
      by > 0
        ? " ".repeat(by) + lines[line]
        : lines[line]!.slice(Math.min(-by, indentOf(lines[line]!)));
  }
};

/**
 * Numbers the items at `indent` from line `from` on `next`, `next + 1`, … while they count on from
 * `was`. A list its writer numbered another way ("1." on every line) stays as it is.
 */
const renumber = (lines: string[], from: number, indent: number, was: number, next: number) => {
  for (let line = from; line < lines.length; line += 1) {
    if (blank(lines[line]!) || indentOf(lines[line]!) > indent) continue;
    const item = itemOf(lines[line]!);
    if (item?.indent !== indent || item.number !== was) return;
    const renumbered = { ...item, number: next };
    lines[line] = lineOf(renumbered);
    shift(lines, line + 1, endOf(lines, line, indent), textAt(renumbered) - textAt(item));
    was += 1;
    next += 1;
  }
};

/** The item the caret is in, unless its line is code. */
const itemAt = (text: string, caret: number) => {
  const lines = text.split("\n");
  const at = text.slice(0, caret).split("\n").length - 1;
  if (lines.slice(0, at).filter((line) => FENCE.test(line)).length % 2 === 1) return null;
  const item = itemOf(lines[at]!);
  if (!item) return null;
  const end = lines.slice(0, at + 1).join("\n").length;
  return { lines, at, item, fromEnd: end - caret };
};

/** The edited lines, with the caret as far from the end of its line as it was. */
const edited = (lines: ReadonlyArray<string>, at: number, fromEnd: number): PromptEdit => {
  const end = lines.slice(0, at + 1).join("\n").length;
  return { text: lines.join("\n"), caret: end - Math.min(fromEnd, lines[at]!.length) };
};

/** Tab: the item becomes the last one nested under the item above it. */
export const nestItem: EditPrompt = (text, caret) => {
  const found = itemAt(text, caret);
  if (!found) return null;
  const { lines, at, item, fromEnd } = found;
  const above = itemAbove(lines, at, item.indent);
  // The first item of its list has nothing to go under.
  if (above?.item.indent !== item.indent) return null;
  const sibling = lastNested(lines, above.line + 1, at);
  const indent = sibling?.indent ?? textAt(above.item);
  const end = endOf(lines, at, item.indent);
  const number = item.number === null ? null : (sibling?.number ?? 0) + 1;
  const nested = { ...item, indent, number };
  lines[at] = lineOf(nested);
  shift(lines, at + 1, end, textAt(nested) - textAt(item));
  if (item.number !== null) renumber(lines, end, item.indent, item.number + 1, item.number);
  return edited(lines, at, fromEnd);
};

/** Shift+Tab: a nested item becomes the one after the item it was nested under. */
export const liftItem: EditPrompt = (text, caret) => {
  const found = itemAt(text, caret);
  if (!found || found.item.indent === 0) return null;
  const { lines, at, item, fromEnd } = found;
  const parent = itemAbove(lines, at, item.indent - 1);
  if (!parent) return null;
  const { indent, number, mark } = parent.item;
  const end = endOf(lines, at, item.indent);
  const outerEnd = endOf(lines, parent.line, indent);
  if (number !== null) renumber(lines, outerEnd, indent, number + 1, number + 2);
  // What followed it in the nested list is nested under it now, after what already was.
  if (item.number !== null) {
    const own = lastNested(lines, at + 1, end);
    renumber(lines, end, item.indent, item.number + 1, (own?.number ?? 0) + 1);
  }
  const lifted = { ...item, indent, number: number === null ? null : number + 1, mark };
  lines[at] = lineOf(lifted);
  shift(lines, at + 1, end, textAt(lifted) - textAt(item));
  shift(lines, end, outerEnd, textAt(lifted) - item.indent);
  return edited(lines, at, fromEnd);
};

/** A new line on an empty item: a nested one moves out a level, any other leaves the list. */
export const newLineInList: EditPrompt = (text, caret) => {
  const found = itemAt(text, caret);
  if (!found || !EMPTY.test(found.item.content)) return null;
  const lifted = liftItem(text, caret);
  if (lifted) return lifted;
  const { lines, at, item } = found;
  lines[at] = "";
  if (item.number !== null) renumber(lines, at + 1, item.indent, item.number + 1, item.number);
  return edited(lines, at, 0);
};
