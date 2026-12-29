// Text from an MC, a provider or a command, made safe to draw. OpenTUI writes the characters
// it is given to the terminal unchanged, so an escape sequence left in a text is carried out.
import { StyledText, type TextChunk } from "@opentui/core";

// Every pattern here is about control characters.
/* oxlint-disable no-control-regex */

/** What a clean text has none of: any control character but a tab and a newline. */
const CONTROL = /[\u0000-\u0008\u000b-\u001f\u007f-\u009f]/;

/** Opens a string sequence: OSC, DCS, APC, PM or SOS, as `ESC x` or its one C1 character. */
const STRING_START = String.raw`(?:\u001b[\]PX^_]|[\u0090\u0098\u009d-\u009f])`;

/**
 * What goes, longest first. A string sequence goes with its contents: to its terminator, or to
 * the end of its line while it has none (a streamed text whose end has not arrived yet). Its
 * contents never hold another start, so this reads each character a fixed number of times.
 */
const SEQUENCE = new RegExp(
  [
    String.raw`${STRING_START}[^\u0007\u0018\u001a\u001b\u0080-\u009f]*(?:\u0007|\u001b\\|\u009c)`,
    String.raw`${STRING_START}[^\n\r\u0007\u0018\u001a\u001b\u0080-\u009f]*`,
    // Parameters after an intermediate byte ("1.5") make it one a terminal ignores, still whole.
    String.raw`(?:\u001b\[|\u009b)[ -?]*[@-~]?`,
    String.raw`\u001b[ -/]*[0-~]?`,
    String.raw`\r\n?`,
    String.raw`[\u0000-\u0008\u000b-\u001f\u007f-\u009f]`,
  ].join("|"),
  "g",
);

const replacement = (match: string) => (match.startsWith("\r") ? "\n" : "");

/** Whether `text` holds a control character other than a tab or a newline. */
export const hasControls = (text: string): boolean => CONTROL.test(text);

/**
 * `text` without its escape sequences and control characters. Newlines and tabs stay, and `\r`
 * is a line break, as OpenTUI draws it. A clean text comes back as it is, after one check.
 */
export const printable = (text: string): string =>
  CONTROL.test(text) ? text.replace(SEQUENCE, replacement) : text;

/** `printable` for source and diffs, whose lines are counted: it adds and removes none. */
export const printableSource = (text: string): string =>
  CONTROL.test(text)
    ? text
        .replaceAll("\r", "")
        .split("\n")
        .map((line) => line.replace(SEQUENCE, ""))
        .join("\n")
    : text;

/**
 * `printable` for a run of chunks: a sequence split over several goes from each, and the rest
 * keeps its colours. Clean chunks come back as they are.
 */
export function printableChunks(chunks: TextChunk[]): TextChunk[] {
  // A link's address is written inside a sequence of its own, which a control character ends.
  const badLink = (chunk: TextChunk) => chunk.link !== undefined && CONTROL.test(chunk.link.url);
  if (!chunks.some((chunk) => CONTROL.test(chunk.text) || badLink(chunk))) return chunks;
  const cuts = [
    ...chunks
      .map((chunk) => chunk.text)
      .join("")
      .matchAll(SEQUENCE),
  ];
  let next = 0;
  let start = 0;
  return chunks.map((chunk) => {
    const end = start + chunk.text.length;
    let text = "";
    let at = start;
    while (next < cuts.length && cuts[next]!.index < end) {
      const [match] = cuts[next]!;
      const from = cuts[next]!.index;
      const to = from + match.length;
      if (from >= start) text += chunk.text.slice(at - start, from - start) + replacement(match);
      at = Math.min(to, end);
      // A sequence running on into the next chunk is cut from that one too.
      if (to > end) break;
      next += 1;
    }
    text += chunk.text.slice(at - start);
    start = end;
    const { link, ...rest } = chunk;
    return { ...rest, ...(link && !badLink(chunk) ? { link } : {}), text };
  });
}

/** `printable` for what a `Text` draws: a string, or styled text (the same object when clean). */
export function printableContent(content: string | StyledText): string | StyledText {
  if (typeof content === "string") return printable(content);
  const chunks = printableChunks(content.chunks);
  return chunks === content.chunks ? content : new StyledText(chunks);
}

/** A command as it ran, each control character in it as the symbol that stands for it. */
export const visibleControls = (command: string): string =>
  CONTROL.test(command)
    ? command
        .replaceAll("\r\n", "\n")
        .replace(/[\u0000-\u0008\u000b-\u001f]/g, (control) =>
          String.fromCharCode(0x2400 + control.charCodeAt(0)),
        )
        .replaceAll("\u007f", "\u2421")
        // Unicode has no symbols for these.
        .replace(/[\u0080-\u009f]/g, "\ufffd")
    : command;

/** A file's name or path on one line: a newline or a tab in it is drawn as its symbol too. */
export const pathLine = (path: string): string =>
  visibleControls(path).replace(/[\t\n]/g, (control) => (control === "\n" ? "\u240a" : "\u2409"));

/** Kept as they are: their lines are counted, and the diff they make is cleaned as it is drawn. */
const SOURCE_FIELDS: ReadonlySet<string> = new Set(["diffStr", "oldStr", "newStr"]);

const cleaned = new WeakMap<object, object>();

/**
 * An entity from the MC with every text in it `printable`. The answer is kept with the object,
 * and an entity the MC did not change is the same object, so each version of a message or call
 * is read once however often its thread is presented. A clean entity comes back as it is.
 */
export function printableEntity<T>(value: T): T {
  if (typeof value === "string") return printable(value) as T;
  if (typeof value !== "object" || value === null) return value;
  const known = cleaned.get(value);
  if (known) return known as T;
  let result: object = value;
  if (Array.isArray(value)) {
    const items = value.map(printableEntity);
    if (items.some((item, index) => item !== value[index])) result = items;
  } else if (Object.getPrototypeOf(value) === Object.prototype) {
    const source = value as Record<string, unknown>;
    const fields = Object.entries(value).map(([name, field]) => {
      if (SOURCE_FIELDS.has(name)) return [name, field] as const;
      // What a command holds is part of what ran.
      if (name === "input" && source.type === "command_execution" && typeof field === "string")
        return [name, visibleControls(field)] as const;
      return [name, printableEntity(field)] as const;
    });
    if (fields.some(([name, field]) => field !== source[name])) result = Object.fromEntries(fields);
  }
  cleaned.set(value, result);
  return result as T;
}
