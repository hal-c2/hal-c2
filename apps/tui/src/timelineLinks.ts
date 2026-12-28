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
const REFERENCE_DEFINITION_PATTERN = /^[ \t]{0,3}\[[^\]]+\]:/;

interface Range {
  readonly start: number;
  readonly end: number;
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
      const text = match.text.slice(0, match.text.length - closing);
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

/** `markdown` with each line that is in no code block as `change` gives it. */
export function mapProseLines(markdown: string, change: (line: string) => string): string {
  let fence: { readonly marker: "`" | "~"; readonly length: number } | null = null;
  return markdown
    .split("\n")
    .map((line) => {
      const fenceMatch = line.match(FENCE_PATTERN);
      if (fence) {
        if (fenceMatch?.[1]) {
          const run = fenceMatch[1];
          const marker = run[0] as "`" | "~";
          const trailing = line.slice((fenceMatch.index ?? 0) + fenceMatch[0].length);
          if (
            marker === fence.marker &&
            run.length >= fence.length &&
            trailing.trim().length === 0
          ) {
            fence = null;
          }
        }
        return line;
      }
      if (fenceMatch?.[1]) {
        const run = fenceMatch[1];
        const marker = run[0] as "`" | "~";
        fence = { marker, length: run.length };
        return line;
      }
      if (INDENTED_CODE_PATTERN.test(line)) return line;
      return change(line);
    })
    .join("\n");
}
