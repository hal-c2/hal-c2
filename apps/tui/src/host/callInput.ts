// What an opened call was given, as the timeline's rows above what it returned: a command as it
// ran, wrapper included, in its shell's colours with each script inside it in its own, and a
// tool's input as JSON in JSON's colours, or as the plain text it is.
import { breakCells } from "../format.ts";
import { readShell } from "../shellScript.ts";
import { currentColourTheme, type Palette } from "../theme.ts";
import type { OutputRun } from "../commandOutput.ts";
import { cutRuns, styleReader } from "./outputRows.ts";
import { chunk, styled, type CodeColouring, type StyledText } from "./styledText.ts";

/** Most rows an opened call's input takes, and the most of its text they are cut from. */
const INPUT_ROWS = 200;
const INPUT_CHARS = 64 * 1024;

/** A piece of code: its text, its language's fence name, and the scripts inside it. */
interface Code {
  readonly text: string;
  readonly info: string;
  readonly inner: ReadonlyArray<{ readonly start: number; readonly end: number; code: Code }>;
}

/** Scripts inside scripts are read this deep; each level needs quotes of its own. */
const DEEPEST = 4;

function codeOf(text: string, info: string, depth = 0): Code {
  const scripts = info === "bash" && depth < DEEPEST ? readShell(text).scripts : [];
  return {
    text,
    info,
    inner: scripts.map(({ start, end, info: language }) => ({
      start,
      end,
      code: codeOf(text.slice(start, end), language, depth + 1),
    })),
  };
}

/** The commands a row says whole: one program and its words, with nothing the shell reads. */
const SAID_WHOLE = /^[\w./:@=,+% -]*$/;

/** What `item` was given, or null when that is nothing. */
function inputOf(item: Readonly<Record<string, unknown>>, width: number): Code | null {
  const { type, input } = item;
  if (type === "command_execution") {
    const command = typeof input === "string" ? input.trimEnd() : "";
    return command === "" ? null : codeOf(kept(command), "bash");
  }
  if (type !== "dynamic_tool") return null;
  if (typeof input === "string") {
    const text = input.trimEnd();
    return text === "" ? null : codeOf(kept(text), isJson(text) ? "json" : "");
  }
  if (typeof input === "number" || typeof input === "boolean") return codeOf(String(input), "json");
  if (typeof input !== "object" || input === null || Object.keys(input).length === 0) return null;
  const short = JSON.stringify(input);
  return codeOf(kept(short.length <= width ? short : JSON.stringify(input, null, 2)), "json");
}

/** The start of a text, as a copy: its slices hold no more than the rows are cut from. */
const kept = (text: string): string =>
  text.length <= INPUT_CHARS ? text : Buffer.from(text.slice(0, INPUT_CHARS)).toString();

function isJson(text: string): boolean {
  if (!/^\s*[[{]/.test(text)) return false;
  try {
    JSON.parse(text);
    return true;
  } catch {
    return false;
  }
}

/** Each item's input and the rows drawn last from it, with what they were drawn for. */
const drawn = new WeakMap<
  object,
  {
    readonly for: ReadonlyArray<unknown>;
    readonly rows: ReadonlyArray<StyledText>;
  }
>();
const inputs = new WeakMap<object, { readonly width: number; readonly code: Code | null }>();

/** What an opened call was given, in rows of `width` columns; none when `row`, its own row's text, says it all. */
export function callInputRows(
  item: Readonly<Record<string, unknown>>,
  width: number,
  colours: CodeColouring | undefined,
  palette: Palette,
  row: string,
): ReadonlyArray<StyledText> {
  let input = inputs.get(item);
  if (input?.width !== width) inputs.set(item, (input = { width, code: inputOf(item, width) }));
  const { code } = input;
  if (!code) return [];
  // The row clips a command its status leaves no room for.
  if (code.info === "bash" && SAID_WHOLE.test(code.text) && row.includes(code.text)) return [];
  const read = new Map<Code, ReturnType<CodeColouring>>();
  const ask = (part: Code) => {
    read.set(part, colours?.(part.info, part.text, true, palette) ?? null);
    for (const { code: inner } of part.inner) ask(inner);
  };
  ask(code);
  const key = [width, palette.dim, palette.bg, currentColourTheme(), ...read.values()];
  const last = drawn.get(item);
  if (last?.for.length === key.length && last.for.every((part, at) => part === key[at]))
    return last.rows;
  const rows = rowsOf(runsOf(code, read), width, palette);
  drawn.set(item, { for: key, rows });
  return rows;
}

/** A call's structured results as an input of their own, so their rows are kept as an input's are. */
const details = new WeakMap<object, Readonly<Record<string, unknown>>>();

/** The structured results a tool gave beside its text (`details`), as its input is drawn. */
export function callDetailRows(
  item: Readonly<Record<string, unknown>>,
  width: number,
  colours: CodeColouring | undefined,
  palette: Palette,
): ReadonlyArray<StyledText> {
  if (item.type !== "dynamic_tool" || item.details == null) return [];
  let given = details.get(item);
  if (!given) details.set(item, (given = { type: item.type, input: item.details }));
  return callInputRows(given, width, colours, palette, "");
}

/** The code's text in its colours, each script inside it in its own. What has none is plain. */
function runsOf(code: Code, read: ReadonlyMap<Code, ReturnType<CodeColouring>>): OutputRun[] {
  const runs: OutputRun[] = [];
  (read.get(code) ?? []).forEach((parts, row) => {
    if (row > 0) runs.push({ text: "\n", style: {} });
    for (const { text, fg } of parts) runs.push({ text, style: { fg: fg ?? null } });
  });
  // What was not read, all of it before the colours arrive.
  const length = runs.reduce((sum, run) => sum + run.text.length, 0);
  if (length < code.text.length) runs.push({ text: code.text.slice(length), style: {} });
  if (code.inner.length === 0) return runs;
  const bounds = code.inner.flatMap(({ start, end }) => [start, end]);
  const pieces = cutRuns(
    runs,
    [0, ...bounds].map((from, at) => code.text.slice(from, bounds[at] ?? code.text.length)),
  );
  return pieces.flatMap((piece, at) =>
    at % 2 === 1 ? runsOf(code.inner[(at - 1) / 2]!.code, read) : piece,
  );
}

function rowsOf(runs: ReadonlyArray<OutputRun>, width: number, palette: Palette): StyledText[] {
  const look = styleReader(palette);
  const lines: OutputRun[][] = [[]];
  for (const { text, style } of runs)
    text.split("\n").forEach((piece, at) => {
      if (at > 0) lines.push([]);
      if (piece !== "") lines.at(-1)!.push({ text: piece, style });
    });
  const rows: StyledText[] = [];
  for (const line of lines) {
    const text = line.map((run) => run.text).join("");
    for (const row of cutRuns(line, breakWords(text, width, INPUT_ROWS)))
      rows.push(styled(chunk("    "), ...row.map((run) => chunk(run.text, look(run.style)))));
    if (rows.length > INPUT_ROWS)
      return [...rows.slice(0, INPUT_ROWS), styled(chunk("    … more lines", { fg: palette.dim }))];
  }
  return rows;
}

/**
 * `line` in rows of `width` columns with nothing lost, each word whole on one row unless it is
 * wider than that. Breaking stops once there are more than `maxRows` rows.
 */
export function breakWords(line: string, width: number, maxRows: number): string[] {
  if (Bun.stringWidth(line) <= width) return [line];
  const rows: string[] = [];
  let row = "";
  let used = 0;
  for (const [word] of line.matchAll(/\s+|\S+/g)) {
    if (rows.length > maxRows) return rows;
    const size = Bun.stringWidth(word);
    if (used + size > width) {
      if (row !== "") rows.push(row);
      const pieces = breakCells(word, width, maxRows + 2);
      rows.push(...pieces.slice(0, -1));
      row = pieces.at(-1)!;
      used = Bun.stringWidth(row);
    } else {
      row += word;
      used += size;
    }
  }
  return [...rows, row];
}
