import { extractTerminalLinks } from "@hal-c2/shared/terminalLinks";

/** Match the terminal link payload bound and avoid rescanning pathological messages. */
const TIMELINE_LINK_MAX_CHARS = 4 * 1024;
const TIMELINE_LINK_SCAN_MAX_CHARS = 256 * 1024;
/**
 * The line that opens or closes a code block. Backticks later in the line make it inline
 * code instead: "```npm ci``` installs it."
 */
export const FENCE_PATTERN = /^[ \t]{0,3}(`{3,}(?!`)(?!.*`)|~{3,})/;
const INDENTED_CODE_PATTERN = /^(?: {4}|\t)/;
/** A fence at any depth, and its info string. */
const DEEP_FENCE = /^[ \t]*(`{3,}(?!`)(?![^\n]*`)|~{3,})([^\n]*)$/;
const CLOSING_FENCE = /^[ \t]*(`{3,}|~{3,})\s*$/;
/** A list item's indent, marker and text. */
export const LIST_ITEM = /^(\s*)([-*+]|\d+[.)])\s+([^\n]*)$/;
/** A quoted line, and what is quoted. */
export const QUOTE = /^[ \t]{0,3}>\s?([^\n]*)$/;
const REFERENCE_DEFINITION_PATTERN = /^[ \t]{0,3}\[[^\]]+\]:/;

interface Range {
  readonly start: number;
  readonly end: number;
}

/** The columns `text` takes at the start of a line, where a tab goes on to the next fourth one. */
const columnsOf = (text: string) => {
  let columns = 0;
  for (const char of text) columns += char === "\t" ? 4 - (columns % 4) : 1;
  return columns;
};
/** How many columns in `line` starts. */
export const indentOf = (line: string) => columnsOf(/^[ \t]*/.exec(line)![0]);

/** `line` without the first `columns` of its indent. */
function outdent(line: string, columns: number): string {
  let at = 0;
  while (/[ \t]/.test(line[at] ?? "") && columnsOf(line.slice(0, at + 1)) <= columns) at += 1;
  return line.slice(at);
}

/** What a line of Markdown is to the fenced code blocks of its text. */
export type FencedLine =
  | { readonly kind: "prose" }
  /**
   * The line that starts a code block, whose own lines lose `indent` columns; `item` is the
   * marker of the list item it is the first line of ("" for none).
   */
  | {
      readonly kind: "open";
      readonly info: string;
      readonly indent: number;
      readonly item: string;
    }
  | { readonly kind: "code"; readonly code: string }
  | { readonly kind: "close" };

/**
 * Reads a Markdown text line by line and says which lines are code: call it once for each line,
 * in order. A fence may stand in a quote, whose end ends the code too, and under a list item as
 * deep as the item's text. The one that closes a block is at most three columns further in than
 * the text around the block, or as deep as the one that opened it: a deeper one is code.
 */
export function codeFences(): (line: string) => FencedLine {
  let open: {
    readonly run: string;
    readonly quoted: boolean;
    readonly indent: number;
    readonly deepest: number;
  } | null = null;
  // Where the text of each list item around the line starts, outside a quote and in one.
  let items: number[] = [];
  let quotedItems: number[] = [];
  return (line) => {
    const quote = QUOTE.exec(line);
    if (open?.quoted && !quote) open = null;
    const text = quote && open?.quoted !== false ? quote[1]! : line;
    let indent = indentOf(text);
    if (open) {
      const run = CLOSING_FENCE.exec(text)?.[1];
      if (run?.[0] === open.run[0] && run!.length >= open.run.length && indent <= open.deepest) {
        open = null;
        return { kind: "close" };
      }
      return { kind: "code", code: outdent(text, open.indent) };
    }
    if (!quote) quotedItems = [];
    else if (line.startsWith(">")) items = [];
    const around = quote ? quotedItems : items;
    const item = LIST_ITEM.exec(text);
    const marker = item ? text.slice(0, text.length - item[3]!.length) : "";
    if (item) {
      while (around.length > 0 && around.at(-1)! > indent) around.pop();
      indent = columnsOf(marker);
      around.push(indent);
    } else if (/^\S/.test(text)) around.length = 0;
    const fence = DEEP_FENCE.exec(item?.[3] ?? text);
    if (!fence || (around.length === 0 && !FENCE_PATTERN.test(text))) return { kind: "prose" };
    const container = around.findLast((column) => column <= indent) ?? 0;
    open = {
      run: fence[1]!,
      quoted: quote !== null,
      indent,
      deepest: Math.max(container + 3, indent),
    };
    return { kind: "open", info: fence[2]!, indent, item: marker };
  };
}

function overlaps(range: Range, other: Range): boolean {
  return range.start < other.end && other.start < range.end;
}

/**
 * A line's inline code, which uses matching runs of backticks: the complete spans,
 * including their delimiters. Unmatched backticks are ordinary text.
 */
export function codeSpans(line: string): Range[] {
  const ranges: Range[] = [];
  for (let start = 0; start < line.length;) {
    if (line[start] !== "`") {
      start += 1;
      continue;
    }
    let runEnd = start + 1;
    while (line[runEnd] === "`") runEnd += 1;
    const delimiter = line.slice(start, runEnd);
    const close = line.indexOf(delimiter, runEnd);
    if (close < 0) {
      start = runEnd;
      continue;
    }
    ranges.push({ start, end: close + delimiter.length });
    start = close + delimiter.length;
  }
  return ranges;
}

/** Markdown regions where introducing an autolink would change existing syntax. */
function protectedInlineRanges(line: string): ReadonlyArray<Range> {
  const ranges = codeSpans(line);

  // Existing autolinks and HTML tags already own everything between < and >.
  for (const match of line.matchAll(/<[^>\n]*>/g)) {
    if (match.index === undefined) continue;
    ranges.push({ start: match.index, end: match.index + match[0].length });
  }

  // Protect complete inline Markdown links/images so a URL used as the label or
  // destination never becomes a nested autolink.
  for (const match of line.matchAll(/!?\[[^\]\n]*\]\([^\n)]*\)/g)) {
    if (match.index === undefined) continue;
    ranges.push({ start: match.index, end: match.index + match[0].length });
  }
  for (const match of line.matchAll(/\[[^\]\n]*\]/g)) {
    if (match.index === undefined) continue;
    ranges.push({ start: match.index, end: match.index + match[0].length });
  }

  return ranges;
}

/** How many of the stars before `end` still wait for the ones that close their bold or italics. */
function openStars(line: string, end: number, protectedRanges: ReadonlyArray<Range>): number {
  let open = 0;
  for (const { 0: stars, index } of line.slice(0, end).matchAll(/\*+/g)) {
    const run = { start: index, end: index + stars.length };
    if (protectedRanges.some((range) => overlaps(run, range))) continue;
    const closed = /\S/.test(line[run.start - 1] ?? "") ? Math.min(open, stars.length) : 0;
    open -= closed;
    if (/\S/.test(line[run.end] ?? "")) open += stars.length - closed;
  }
  return open;
}

function linkifyLine(line: string): string {
  if (REFERENCE_DEFINITION_PATTERN.test(line)) return line;
  const protectedRanges = protectedInlineRanges(line);
  const matches = extractTerminalLinks(line)
    .map((match) => {
      // Stars that end an address close the bold or italics around it, `**https://x.dev**`,
      // or are part of it when none is open: `https://x.dev/*`.
      const stars = match.text.length - match.text.replace(/\*+$/, "").length;
      const closing =
        stars === 0 ? 0 : Math.min(stars, openStars(line, match.start, protectedRanges));
      const kept = match.text.slice(0, match.text.length - closing);
      // What ends the sentence inside the bold is no part of the address either.
      const text = closing > 0 ? kept.replace(/[.,;:!?،؛؟۔]+$/, "") : kept;
      return { ...match, text, end: match.start + text.length };
    })
    .filter(
      (match) =>
        match.kind === "url" &&
        match.text.length <= TIMELINE_LINK_MAX_CHARS &&
        !protectedRanges.some((range) => overlaps(match, range)),
    );
  if (matches.length === 0) return line;

  let result = line;
  for (const match of matches.toReversed()) {
    result = `${result.slice(0, match.start)}<${match.text}>${result.slice(match.end)}`;
  }
  return result;
}

// Streaming re-renders linkify every visible message per websocket delta while
// only one message's text actually changes; memoize by input so unchanged
// messages skip the full regex scan. LRU-bounded.
const LINKIFY_CACHE_MAX_ENTRIES = 512;
const linkifyCache = new Map<string, string>();

/**
 * Turn bare HTTP(S) text into explicit Markdown autolinks so OpenTUI emits OSC 8
 * hyperlinks in the conversation timeline, just as the xterm-backed drawer does.
 * Code and existing Markdown link syntax remain byte-for-byte unchanged.
 */
export function linkifyTimelineUrls(markdown: string): string {
  if (markdown.length === 0 || markdown.length > TIMELINE_LINK_SCAN_MAX_CHARS) return markdown;
  const cached = linkifyCache.get(markdown);
  if (cached !== undefined) {
    linkifyCache.delete(markdown);
    linkifyCache.set(markdown, cached);
    return cached;
  }
  const result = mapProseLines(markdown, linkifyLine);
  if (linkifyCache.size >= LINKIFY_CACHE_MAX_ENTRIES) {
    const oldest = linkifyCache.keys().next().value;
    if (oldest !== undefined) linkifyCache.delete(oldest);
  }
  linkifyCache.set(markdown, result);
  return result;
}

/** `[label]: destination "title"`, alone on its line, in a quote or not; a footnote is none. */
const REFERENCE_DEFINITION =
  /^(?:[ \t]{0,3}>)*[ \t]{0,3}\[(?!\^)((?:\\.|[^[\]\\\n])+)\]:[ \t]*(?:<([^<>\n]+)>|([^\s<]\S*))(?:[ \t]+(?:"[^"\n]*"|'[^'\n]*'|\([^()\n]*\)))?[ \t]*$/;
/** `[text][label]`, `[label][]` or `[label]`. */
const REFERENCE = /(?<!\\)\[((?:\\.|[^[\]\\\n])+)\](?:\[((?:\\.|[^[\]\\\n])*)\])?(?!\()/g;
/** What a definition may follow: anything else is a paragraph, whose text it would be. */
const BEFORE_DEFINITION = /^[\s>]*(?:(?:<[^>\n]*>\s*)+|#{1,6}[ \t].*|(?:`{3,}|~{3,}).*)?$/;

const referenceLabel = (label: string) => label.trim().replace(/\s+/g, " ").toLowerCase();

/**
 * `markdown` with its reference links written out: `[the docs][d]` with a `[d]: https://…`
 * anywhere in the text is `[the docs](<https://…>)`. The first definition of a label is
 * the one that counts. A definition some link uses is left out, as Markdown reads it; one
 * that none does stays in sight, since it may be a sentence that only looks like one.
 */
export function withReferenceLinks(markdown: string): string {
  if (!markdown.includes("]:")) return markdown;
  const lines = markdown.split("\n");
  const labelAt = new Map<number, string>();
  const destinations = new Map<string, string>();
  mapProseLines(markdown, (line, at) => {
    const definition = REFERENCE_DEFINITION.exec(line);
    if (definition && (at === 0 || labelAt.has(at - 1) || BEFORE_DEFINITION.test(lines[at - 1]!))) {
      const label = referenceLabel(definition[1]!);
      labelAt.set(at, label);
      if (!destinations.has(label)) destinations.set(label, definition[2] ?? definition[3]!);
    }
    return line;
  });
  if (destinations.size === 0) return markdown;
  const used = new Set<string>();
  const linked = mapProseLines(markdown, (line, at) => {
    if (labelAt.has(at) || !line.includes("[")) return line;
    const code = codeSpans(line);
    return line.replace(REFERENCE, (whole: string, text: string, named: string, start: number) => {
      const label = referenceLabel(named || text);
      const destination = destinations.get(label);
      if (destination === undefined) return whole;
      if (code.some((span) => span.start <= start && start < span.end)) return whole;
      used.add(label);
      // A `|` would end the table cell the link is in.
      const written = destination
        .replaceAll("<", "%3C")
        .replaceAll(">", "%3E")
        .replaceAll("|", "%7C");
      return `[${text}](<${written}>)`;
    });
  });
  return linked
    .split("\n")
    .filter((_, at) => !used.has(labelAt.get(at) ?? ""))
    .join("\n");
}

/** `markdown` with each line that is in no code block as `change` gives it. */
export function mapProseLines(
  markdown: string,
  change: (line: string, at: number) => string,
): string {
  const read = codeFences();
  return markdown
    .split("\n")
    .map((line, at) =>
      read(line).kind === "prose" && !INDENTED_CODE_PATTERN.test(line) ? change(line, at) : line,
    )
    .join("\n");
}
