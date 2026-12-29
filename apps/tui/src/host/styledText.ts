import type { MermaidRenderResult } from "@hal-c2/contracts";
import { TextAttributes, type RGBA, type TextChunk } from "@opentui/core";

import { printable } from "../controlCharacters.ts";
import { clipCells } from "../format.ts";
import { parseMarkdownTable, type MarkdownTable } from "../markdownTable.ts";
import { MODEL_REFERENCE } from "../modelMentions.ts";
import { parseThreadLink } from "../threadLinks.ts";
import {
  codeFences,
  FENCE_PATTERN,
  indentOf,
  LIST_ITEM,
  mapProseLines,
  QUOTE,
  withReferenceLinks,
} from "../timelineLinks.ts";
import type { Palette } from "../theme.ts";
import { GONE_LINK, UNREACHABLE_LINK } from "./linkedThread.ts";
import { listNumbers } from "./listNumbers.ts";
import { hasRtl, readsRtl } from "./textDirection.ts";

// Styled text for `Shell.state`: a QML `Text { text: line }` renders any
// object with a `chunks` array, so the host pre-styles timeline lines and the
// bricks stay dumb. Markdown goes through a small line formatter instead of
// OpenTUI's Markdown renderable, whose syntax style and async code highlighting
// cannot be driven from QML; code is coloured here instead, from OpenTUI's
// tree-sitter (`codeColours.ts`).

export interface StyledText {
  readonly chunks: ReadonlyArray<TextChunk>;
}

export interface ChunkStyle {
  readonly fg?: RGBA;
  readonly bg?: RGBA;
  readonly bold?: boolean;
  readonly dim?: boolean;
  readonly italic?: boolean;
  readonly underline?: boolean;
  readonly strikethrough?: boolean;
  readonly link?: string;
  /** Inline code: it reads left to right whatever is around it (`textDirection.ts`). */
  readonly code?: boolean;
  /** The text is that file's chip: a click opens it (`timelineRuns.ts`). */
  readonly file?: FileLink;
}

export function chunk(text: string, style: ChunkStyle = {}): TextChunk {
  const attributes =
    (style.bold ? TextAttributes.BOLD : 0) |
    (style.dim ? TextAttributes.DIM : 0) |
    (style.italic ? TextAttributes.ITALIC : 0) |
    (style.underline ? TextAttributes.UNDERLINE : 0) |
    (style.strikethrough ? TextAttributes.STRIKETHROUGH : 0);
  return {
    __isChunk: true,
    text,
    ...(style.fg ? { fg: style.fg } : {}),
    ...(style.bg ? { bg: style.bg } : {}),
    ...(attributes ? { attributes } : {}),
    ...(style.link ? { link: { url: style.link } } : {}),
    ...(style.code ? { code: true } : {}),
    ...(style.file ? { file: style.file } : {}),
  };
}

export const styled = (...chunks: ReadonlyArray<TextChunk | null | false>): StyledText => ({
  chunks: chunks.filter((part): part is TextChunk => Boolean(part)),
});

/** The plain text of a styled line (steps and tests read it). */
export const plainText = (text: StyledText): string => text.chunks.map((c) => c.text).join("");

const LINK =
  /(?<image>!)?\[(?<label>(?:\\.|\[(?:\\.|[^[\]\\\n])*\]|[^\]\\\n])*)\]\((?:<(?<angled>[^<>\n]*)>|(?<url>(?:[^()\s]|\([^()\s]*\))+))(?:\s+"[^"\n]*")?\)/u;

// GitHub's inline Markdown, one span at a time: an underscore or a `www.` address
// counts only where no letter or digit runs into it, so snake_case stays a word. Two
// underscores in a path are the file's name too (`pkg/__init__.py`, `__tests__/a.ts`).
const INLINE = new RegExp(
  [
    /\\(?<esc>.)/u.source,
    /(?<ticks>`+)(?<code>[^`]|[^`][\s\S]*?[^`])\k<ticks>(?!`)/u.source,
    /\*\*(?<strong>[^*\n]+)\*\*/u.source,
    /(?<![\p{L}\p{N}_/])__(?<under>[^_\n]+)__(?![\p{L}\p{N}_/]|\.[\p{L}\p{N}])/u.source,
    /~~(?<struck>[^~\n]+)~~/u.source,
    /\*(?<em>[^*\s][^*\n]*)\*/u.source,
    /(?<![\p{L}\p{N}_])_(?<emu>[^_\s][^_\n]*?)_(?![\p{L}\p{N}_])/u.source,
    LINK.source,
    /<(?<auto>https?:\/\/[^>\s]+)>/u.source,
    /(?<![\p{L}\p{N}_/.])(?<www>www\.[^\s<>]*[^\s<>.,;:!?،؛؟۔'"\]*_~])/u.source,
    `(?<model>${MODEL_REFERENCE.source})`,
  ].join("|"),
  "gu",
);

const WINDOWS_DRIVE_PATH = /^[A-Za-z]:[\\/]/;

/**
 * A link the terminal may open: the web, mail, a path, or a thread link (which
 * the client opens itself). A message's text is untrusted, so any other scheme (`javascript:`, `data:`, `file:`) is no link,
 * nor a network path (`//host/share`, `\\host\share`): the terminal's opener
 * would reach that host, which may answer with the user's credentials.
 */
export function isSafeLink(url: string): boolean {
  // A control character (as a decoded `&#27;` gives) could end the terminal's
  // hyperlink escape and start one of its own.
  if (/[\u0000-\u001f\u007f-\u009f]/.test(url)) return false;
  if (/^\s*[\\/][\\/]/.test(url)) return false;
  // A drive path (`C:\work\a.ts`, `C:/work`) is a path; any other one-letter
  // "scheme" (`d:alert(1)`) is not.
  if (WINDOWS_DRIVE_PATH.test(url.trim())) return true;
  const scheme = /^\s*([a-z][a-z0-9+.-]*):/i.exec(url)?.[1]?.toLowerCase();
  if (scheme === "hal-c2") return parseThreadLink(url) !== null;
  return scheme === undefined || scheme === "http" || scheme === "https" || scheme === "mailto";
}

/**
 * A link's destination as Markdown reads it: escapes and character references
 * decode once, except that a Windows drive path keeps every backslash, which
 * is its separator there (`C:\R&amp;D\.t3` is `C:\R&D\.t3`).
 */
export function linkDestination(authored: string): string {
  // One pass, so an escaped `&` (`a\&amp;b` is `a&amp;b`) cannot start a reference.
  const keepBackslashes = WINDOWS_DRIVE_PATH.test(authored);
  let out = "";
  let last = 0;
  for (const match of authored.matchAll(/\\([!-/:-@[-`{-~])/g)) {
    out += decodeEntities(authored.slice(last, match.index));
    out += keepBackslashes ? match[0] : match[1]!;
    last = match.index + match[0].length;
  }
  return out + decodeEntities(authored.slice(last));
}

/** A file a link names, and the line it names there (null without one). */
export interface FileLink {
  readonly path: string;
  readonly line: number | null;
}

// Where in a file a link points: `:42`, `:42:7`, `#L42`, and a range (`:42-64`, `#L42-L64`).
const POSITION = /(?::(\d+)(?::\d+)?(?:-(\d+)(?::\d+)?)?|#L(\d+)(?:C\d+)?(?:-L?(\d+))?.*)$/;

/** `text` without the place in a file it ends with, and that place's first and last line. */
function splitPosition(text: string) {
  const [place = "", colon, colonEnd, hash, hashEnd] = POSITION.exec(text) ?? [];
  const [line, end] = [colon ?? hash, colonEnd ?? hashEnd];
  return {
    path: text.slice(0, text.length - place.length),
    line: line === undefined ? null : Number(line),
    end: end === undefined ? null : Number(end),
  };
}

/**
 * The file a link's destination, as written, names, in any script and with any punctuation
 * (`app/(shop)/[id].tsx#L7`, `a.ts:7`, `a.ts:7-9`, `src\app\a.ts`). Null for what is no file: a
 * web, mail or thread link, a bare address (`me@example.com`), a folder, and a path that is not
 * safe to ask for.
 */
export function fileLink(destination: string): FileLink | null {
  const at = splitPosition(destination);
  // A relative path with a `\` before a letter is Windows', so each one separates names; one
  // before punctuation alone (`my\_file.ts`) is Markdown's escape.
  const written =
    /\\[\p{L}\p{N}]/u.test(at.path) && !/^(?:[\\/]|[A-Za-z]:)/.test(at.path)
      ? at.path.replaceAll("\\", "/")
      : at.path;
  const named = linkDestination(written).replace(/#.*$/, "");
  let path = named;
  try {
    path = decodeURIComponent(named);
  } catch {
    // A `%` that encodes nothing is the file's own.
  }
  // A folder's name can hold a newline, which only asking the MC for the file needs.
  if (!isSafeLink(at.path) || !isSafeLink(path.replaceAll("\n", ""))) return null;
  if (/^(?:[a-z][a-z0-9+.-]+:|www\.)/i.test(path)) return null;
  if (!/\.[\p{L}\p{N}_-]+$/u.test(path) || /^[^\\/]*@[^\\/]*$/.test(path)) return null;
  return { path: path.replace(/^\.\//, ""), line: at.line };
}

/** A file on a share as the MC embeds its image: `file://host/share/fox.png`. */
const SHARED_FILE = /^file:\/\/([\w.-]+)\/(.+)$/i;

/**
 * The file a Markdown link (`LINK`'s groups) leads to. An image's may be on a share, which a
 * link's never is: opening it asks the MC, which reads a share for a project on it alone.
 */
export function linkedFile(link: {
  readonly image?: string | undefined;
  readonly angled?: string | undefined;
  readonly url?: string | undefined;
}): FileLink | null {
  const destination = link.angled ?? link.url ?? "";
  const [, host, rest] = (link.image && SHARED_FILE.exec(destination)) || [];
  if (host === undefined) return fileLink(destination);
  const file = fileLink(rest!);
  return file && { ...file, path: `\\\\${host}\\${file.path.replaceAll("/", "\\")}` };
}

// Files whose names have no extension.
const BARE_FILE =
  /^(?:README|LICENSE|CHANGELOG|Makefile|Dockerfile|Justfile|Gemfile|Rakefile|Procfile)$/i;

/**
 * The file inline code cites with a line (`src/app.ts:12`, `./bin/run:12`, `http.ts:42-64`), and
 * what its chip reads. Null for what only looks like one: spreadsheet cells (`I/W217:220`), a
 * host and its port (`localhost:3000`, `example.com:443`), and a path without a line.
 */
function citedFile(code: string): { readonly file: FileLink; readonly label: string } | null {
  if (/\s|…|\.\.\.|:\/\//.test(code)) return null;
  const { path, line, end } = splitPosition(code);
  if (line === null || /[:#]/.test(path.replace(WINDOWS_DRIVE_PATH, "")) || !isSafeLink(path))
    return null;
  const parts = path.split(/[\\/]/);
  const name = parts.at(-1)!;
  if (/^(?:www\.|[^\\/]*@)|\.(?:com|org|net|io|dev|app|local|internal|lan)$/i.test(parts[0]!))
    return null;
  const extended = /\.[\p{N}_-]*\p{L}[\p{L}\p{N}_-]*$/u.test(name);
  if (name === "" || !(extended || /^\.{1,2}[\\/]/.test(path) || BARE_FILE.test(name))) return null;
  const file = { path: path.replace(/^\.\//, ""), line };
  return { file, label: end === null ? code : `${name} L${line}–${end}` };
}

/**
 * Where a `www.` address ends, as GitHub reads it: trailing punctuation is no
 * part of it, nor a `)` that closes no `(` inside it.
 */
function addressEnd(address: string): string {
  for (;;) {
    const end = address.replace(/[.,;:!?،؛؟۔'"*_~\]]+$/u, "");
    if (!end.endsWith(")") || end.split(")").length <= end.split("(").length) return end;
    address = end.slice(0, -1);
  }
}

/**
 * Inline Markdown: code spans, bold, italic, strikethrough, links (their title
 * left out) and autolinks, `<https://…>` and `www.…`. An image is a link to its
 * address or its file (nothing is fetched); a link that is not safe to open is just its
 * text. HTML is not Markdown here: it shows as it was written.
 */
/** The named character references an agent's prose uses; numeric ones decode below. */
const ENTITIES: Record<string, string> = {
  amp: "&",
  lt: "<",
  gt: ">",
  quot: '"',
  apos: "'",
  copy: "©",
  reg: "®",
  trade: "™",
  nbsp: " ",
  hellip: "…",
  mdash: "—",
  ndash: "–",
  lsquo: "‘",
  rsquo: "’",
  ldquo: "“",
  rdquo: "”",
  laquo: "«",
  raquo: "»",
  deg: "°",
  plusmn: "±",
  times: "×",
  divide: "÷",
  middot: "·",
  bull: "•",
  dagger: "†",
  sect: "§",
  para: "¶",
  euro: "€",
  pound: "£",
  yen: "¥",
  cent: "¢",
};

/** Character references (`&amp;`, `&#169;`) shown as their characters, as Markdown reads them. */
export function decodeEntities(text: string): string {
  if (!text.includes("&")) return text;
  return text.replace(
    /&(?:#([0-9]+)|#[xX]([0-9a-fA-F]+)|([A-Za-z][A-Za-z0-9]*));/g,
    (whole, decimal?: string, hex?: string, name?: string) => {
      if (name !== undefined) return Object.hasOwn(ENTITIES, name) ? ENTITIES[name]! : whole;
      const code = decimal !== undefined ? Number(decimal) : Number.parseInt(hex!, 16);
      return code > 0 && code <= 0x10ffff && !(code >= 0xd800 && code <= 0xdfff)
        ? String.fromCodePoint(code)
        : whole;
    },
  );
}

const ESCAPABLE = `!"#$%&'()*+,-./:;<=>?@[\\]^_\`{|}~`;

/**
 * What a link reads instead of its written label, by address, and what a model's reference
 * (`model:claude/opus`) reads; null keeps what was written.
 */
export type LinkLabels = (url: string) => string | null;

let linkLabels: LinkLabels | null = null;

/** Runs `draw` with the links it draws reading what `labels` says (a thread's title now). */
export function withLinkLabels<T>(labels: LinkLabels | null, draw: () => T): T {
  const before = linkLabels;
  linkLabels = labels;
  try {
    return draw();
  } finally {
    linkLabels = before;
  }
}

/** What the chip of a file reads when another file of its text has the same name, by path. */
let fileNames: ReadonlyMap<string, string> | null = null;

const nameOf = (path: string) => path.split(/[\\/]/).at(-1)!;

/** Whether a link to the file at `path` reads its name: as its label, or an image without one. */
const readsName = (link: Record<string, string | undefined>, path: string) =>
  link.label === "" ? link.image !== undefined : linkDestination(link.label!) === nameOf(path);

/**
 * The files `markdown` links by their bare names where two of them share one, each with as much
 * of its folder path as tells it from the others: `(a)/page.tsx` and `(b)/page.tsx`.
 */
function sharedNames(markdown: string): ReadonlyMap<string, string> | null {
  if (markdown.split("](", 3).length < 3) return null;
  const byName = new Map<string, Set<string>>();
  mapProseLines(markdown, (line) => {
    if (!line.includes("](")) return line;
    for (const { groups } of line.matchAll(new RegExp(LINK, "gu"))) {
      const path = linkedFile(groups!)?.path;
      if (!path || !readsName(groups!, path)) continue;
      byName.set(nameOf(path), (byName.get(nameOf(path)) ?? new Set()).add(path));
    }
    return line;
  });
  const names = new Map<string, string>();
  for (const paths of byName.values()) {
    if (paths.size < 2) continue;
    const split = [...paths].map((path) => path.split(/[\\/]/));
    for (const [at, path] of [...paths].entries()) {
      const own = split[at]!;
      let kept = 2;
      const tail = (parts: ReadonlyArray<string>) => parts.slice(-kept).join("/");
      while (kept < own.length && split.some((one) => one !== own && tail(one) === tail(own)))
        kept += 1;
      names.set(path, tail(own));
    }
  }
  return names.size > 0 ? names : null;
}

export function inlineMarkdown(text: string, palette: Palette, base: ChunkStyle = {}): TextChunk[] {
  const chunks: TextChunk[] = [];
  let last = 0;
  const pushRaw = (value: string, style: ChunkStyle) => {
    if (value.length > 0) chunks.push(chunk(value, { fg: palette.text, ...base, ...style }));
  };
  const push = (value: string, style: ChunkStyle) => pushRaw(decodeEntities(value), style);
  // A file opens in the client, so the terminal gets no address to open for it.
  const linkStyle = (url: string, file: FileLink | null = null): ChunkStyle =>
    file ? { fg: palette.accent, file } : { fg: palette.accent, underline: true, link: url };
  const linked = (label: string, url: string) => push(label, linkStyle(url));
  // A span's content goes through the same pass, so escapes and character
  // references inside bold, italic, struck and link-label text read as they
  // do at the top level (`**snake\_case**` shows no backslash).
  const pushInline = (value: string, style: ChunkStyle) => {
    chunks.push(...inlineMarkdown(value, palette, { ...base, ...style }));
  };
  // The whole whitespace-delimited token holding a backslash, cached so each
  // token is scanned once: a first-separator escape such as `C:\_b` and a UNC
  // `\\server\share` are paths from their token's start, which looking only
  // at the text before the backslash cannot tell.
  let tokenStart = 0;
  let tokenEnd = -1;
  let tokenInPath = false;
  const inWindowsPath = (index: number): boolean => {
    if (index < tokenStart || index >= tokenEnd) {
      tokenStart = index;
      while (tokenStart > 0 && !/\s/u.test(text[tokenStart - 1]!)) tokenStart -= 1;
      tokenEnd = index;
      while (tokenEnd < text.length && !/\s/u.test(text[tokenEnd]!)) tokenEnd += 1;
      const token = text.slice(tokenStart, tokenEnd);
      tokenInPath = /^[A-Za-z]:\\/.test(token) || token.startsWith("\\\\");
    }
    return tokenInPath;
  };
  // Inside a link label (`base.link` is set) the author's URL is the only
  // link: a label that is itself an address or a link stays plain text.
  const inLabel = base.link !== undefined || base.file !== undefined;
  for (const match of text.matchAll(INLINE)) {
    const index = match.index ?? 0;
    const span = match.groups ?? {};
    push(text.slice(last, index), {});
    last = index + match[0].length;
    const authoredUrl = span.angled ?? span.url;
    if (
      inLabel &&
      (authoredUrl !== undefined || span.auto !== undefined || span.www !== undefined)
    ) {
      push(match[0], {});
    } else if (span.esc !== undefined) {
      // A backslash escapes punctuation (`\*` is a star), except inside a
      // Windows path, where it is the path's own separator and stays.
      if (ESCAPABLE.includes(span.esc) && !inWindowsPath(index)) pushRaw(span.esc, {});
      else pushRaw(`\\${span.esc}`, {});
    } else if (span.code !== undefined) {
      // One space at each end is Markdown's, there for code that begins or ends with a backtick.
      const code =
        /^\s[\s\S]*\s$/.test(span.code) && span.code.trim() !== ""
          ? span.code.slice(1, -1)
          : span.code;
      const cited = inLabel ? null : citedFile(code);
      if (cited) pushRaw(cited.label, { ...linkStyle("", cited.file), code: true });
      else pushRaw(code, { fg: palette.warning, code: true });
    } else if (span.strong !== undefined || span.under !== undefined) {
      pushInline(span.strong ?? span.under!, { bold: true });
    } else if (span.struck !== undefined) pushInline(span.struck, { strikethrough: true });
    else if (span.em !== undefined || span.emu !== undefined) {
      pushInline(span.em ?? span.emu!, { italic: true });
    } else if (authoredUrl !== undefined) {
      const url = linkDestination(authoredUrl);
      // Safe as written and as read: `\/host` and `&#47;/host` are network paths too.
      const file = linkedFile(span);
      const safe = file !== null || (isSafeLink(authoredUrl) && isSafeLink(url));
      const label = span.label !== "" ? span.label! : span.image ? url : "";
      const name = file && readsName(span, file.path) ? nameOf(file.path) : null;
      const now =
        name !== null
          ? (fileNames?.get(file!.path) ?? name)
          : safe
            ? (linkLabels?.(url) ?? null)
            : null;
      const style = linkStyle(url, file);
      // Pushed raw: the replacement is plain text, never read as Markdown. A link that can
      // open nothing is no link.
      if (now === UNREACHABLE_LINK || now === GONE_LINK) pushRaw(now, { fg: palette.dim });
      else if (now !== null) pushRaw(now.replaceAll("\n", " "), style);
      else if (label === "") push(match[0], {});
      // An image with no alt text shows its address itself, and a mention the last part of
      // its address: plain, not reparsed.
      else if (safe && (span.label === "" || url.split("/").at(-1) === label)) push(label, style);
      else if (safe) pushInline(label, style);
      else pushInline(label, {});
    } else if (span.model !== undefined) {
      const name = linkLabels?.(span.model) ?? null;
      if (name === null) pushRaw(span.model, {});
      else pushRaw(name, { fg: palette.accent });
    } else if (span.auto !== undefined) linked(span.auto, span.auto);
    else if (span.www !== undefined) {
      // What is cut off the address is given back as plain text.
      const address = addressEnd(span.www);
      if (address.length > "www.".length) {
        linked(address, `http://${address}`);
        last = index + address.length;
      } else push(match[0], {});
    }
  }
  push(text.slice(last), {});
  return chunks;
}

type Marked = TextChunk & { readonly code?: true; readonly file?: FileLink };

/** The file a drawn chunk is the chip of. */
export const chipFile = (part: object): FileLink | null => (part as Marked).file ?? null;

const sameStyle = (a: Marked, b: Marked) =>
  a.code === b.code &&
  a.file === b.file &&
  a.fg === b.fg &&
  a.bg === b.bg &&
  (a.attributes ?? 0) === (b.attributes ?? 0) &&
  a.link?.url === b.link?.url;

/** `chunks` with each run of one style as one chunk. */
function joined(chunks: ReadonlyArray<TextChunk>): TextChunk[] {
  const out: TextChunk[] = [];
  for (const part of chunks) {
    const before = out.at(-1);
    if (before && sameStyle(before, part))
      out[out.length - 1] = { ...before, text: before.text + part.text };
    else out.push(part);
  }
  return out;
}

/**
 * Styled text on lines of `width` cells, broken as `wrapWords` breaks plain text: at a
 * line end, and at spaces, a run of them closing up to one in the style it was written
 * in; a word wider than a line is cut across lines.
 */
export function wrapChunks(
  chunks: ReadonlyArray<TextChunk>,
  width: number,
  narrowest = 8,
): TextChunk[][] {
  const size = Math.max(narrowest, width);
  const lines: TextChunk[][] = [];
  let line: TextChunk[] = [];
  let used = 0;
  let word: TextChunk[] = [];
  let gap: TextChunk | null = null;
  const endLine = () => {
    lines.push(joined(line));
    line = [];
    used = 0;
  };
  const place = () => {
    let rest = joined(word);
    word = [];
    let cells = rest.reduce((sum, part) => sum + Bun.stringWidth(part.text), 0);
    if (cells === 0) return;
    while (cells > size) {
      if (line.length > 0) endLine();
      const [head, tail] = cutCells(rest, size);
      lines.push(head);
      rest = tail;
      cells = rest.reduce((sum, part) => sum + Bun.stringWidth(part.text), 0);
    }
    if (line.length > 0 && used + 1 + cells > size) endLine();
    if (line.length > 0) {
      line.push({ ...(gap ?? rest[0]!), text: " " });
      used += 1;
    }
    line.push(...rest);
    used += cells;
  };
  for (const part of chunks) {
    for (const piece of part.text.split(/(\n|[^\S\n]+)/)) {
      if (piece === "") continue;
      if (piece === "\n") {
        place();
        endLine();
      } else if (/^\s+$/.test(piece)) {
        place();
        gap = part;
      } else word.push({ ...part, text: piece });
    }
  }
  place();
  endLine();
  return lines;
}

/** The first `width` cells of a styled word, and the rest of it. */
function cutCells(word: ReadonlyArray<TextChunk>, width: number): [TextChunk[], TextChunk[]] {
  const head: TextChunk[] = [];
  let room = width;
  for (const [index, part] of word.entries()) {
    const taken = clipCells(part.text, room);
    if (taken.length < part.text.length) {
      if (taken !== "") head.push({ ...part, text: taken });
      return [head, [{ ...part, text: part.text.slice(taken.length) }, ...word.slice(index + 1)]];
    }
    head.push(part);
    room -= Bun.stringWidth(part.text);
  }
  return [head, []];
}

/** The `width` cells of a styled line that start `from` cells in. */
export function sliceChunks(text: StyledText, from: number, width: number): StyledText {
  const [, rest] = cutCells(text.chunks, from);
  const [head] = cutCells(rest, width);
  return { chunks: head };
}

const HEADING = /^[ \t]{0,3}(#{1,6})\s+(.*?)\s*#*\s*$/;
const RULE = /^[ \t]{0,3}([-*_])(?:\s*\1){2,}\s*$/;
const TABLE_ROW = /^\s*\|.*\|\s*$/;

const cellsIn = (parts: ReadonlyArray<TextChunk>) =>
  parts.reduce((sum, part) => sum + Bun.stringWidth(part.text), 0);

// Where a cell can break: at spaces, and around a character of a script written without them.
const WORD_BREAK =
  /\s+|(?<=[\p{sc=Han}\p{sc=Hiragana}\p{sc=Katakana}])|(?=[\p{sc=Han}\p{sc=Hiragana}\p{sc=Katakana}])/u;

/**
 * How wide a table's columns are in `inner` cells: equal when that holds every cell, else no
 * column narrower than its longest word, and the rest to the columns with the least. A table
 * whose words alone take more is wider than `inner` when it `scrolls`, else its words are cut.
 */
function columnWidths(
  columns: ReadonlyArray<ReadonlyArray<ReadonlyArray<TextChunk>>>,
  inner: number,
  scrolls: boolean,
): number[] {
  const count = columns.length;
  const equal = columns.map((_, at) => Math.floor(inner / count) + (at < inner % count ? 1 : 0));
  const widest = (at: number, separator: RegExp) =>
    columns[at]!.reduce(
      (most, cell) =>
        plainText({ chunks: cell })
          .split(separator)
          .reduce((max, part) => Math.max(max, Bun.stringWidth(part)), most),
      1,
    );
  const lines = columns.map((_, at) => widest(at, /\n/));
  if (lines.every((cells, at) => cells <= equal[at]!)) return equal;
  const words = columns.map((_, at) => widest(at, WORD_BREAK));
  let spare = inner - words.reduce((sum, cells) => sum + cells, 0);
  if (spare < 0)
    return scrolls
      ? words.map((cells, at) => Math.max(cells, Math.min(lines[at]!, equal[at]!)))
      : equal;
  const widths = [...words];
  for (; spare > 0; spare -= 1) {
    const short = widths.flatMap((cells, at) => (cells < lines[at]! ? [at] : []));
    const least = (short.length > 0 ? short : [...widths.keys()]).reduce((a, b) =>
      widths[b]! < widths[a]! ? b : a,
    );
    widths[least]! += 1;
  }
  return widths;
}

/**
 * A pipe table boxed across `width`, header cells in the list style, each cell's inline
 * Markdown drawn and aligned as its column says. A cell longer than its column wraps onto
 * more lines of its row, and a `<br>` starts one.
 */
function tableLines(
  table: MarkdownTable,
  width: number,
  palette: Palette,
  scrolls: boolean,
): StyledText[] {
  const count = Math.max(1, table.head.length);
  const parsed = (cells: ReadonlyArray<string>, style: ChunkStyle) =>
    Array.from({ length: count }, (_, index) =>
      inlineMarkdown(cells[index] ?? "", palette, { fg: palette.text, ...style }).map((part) =>
        "code" in part ? part : { ...part, text: part.text.replace(/\s*<br\s*\/?>\s*/gi, "\n") },
      ),
    );
  const head = parsed(table.head, { fg: palette.accent, bold: true });
  const body = table.body.map((cells) => parsed(cells, {}));
  const widths = columnWidths(
    head.map((cell, index) => [cell, ...body.map((cells) => cells[index]!)]),
    Math.max(count, width - count - 1),
    scrolls,
  );
  const border = (left: string, mid: string, right: string) =>
    styled(chunk(left + widths.map((w) => "─".repeat(w)).join(mid) + right, { fg: palette.faint }));
  const row = (cells: ReadonlyArray<TextChunk[]>): StyledText[] => {
    const wrapped = widths.map((w, index) => wrapChunks(cells[index]!, w, 1));
    const height = Math.max(1, ...wrapped.map((lines) => lines.length));
    return Array.from({ length: height }, (_, line) =>
      styled(
        ...widths.flatMap((w, index) => {
          const parts = wrapped[index]![line] ?? [];
          const spare = Math.max(0, w - cellsIn(parts));
          const align = table.alignments[index];
          const before = align === "right" ? spare : align === "center" ? Math.floor(spare / 2) : 0;
          return [
            chunk("│", { fg: palette.faint }),
            before > 0 && chunk(" ".repeat(before)),
            ...parts,
            spare - before > 0 && chunk(" ".repeat(spare - before)),
          ];
        }),
        chunk("│", { fg: palette.faint }),
      ),
    );
  };
  return [
    border("┌", "┬", "┐"),
    ...row(head),
    border("├", "┼", "┤"),
    ...body.flatMap(row),
    border("└", "┴", "┘"),
  ];
}

/** A cell's text on as many lines of `width` as it needs, broken at spaces where it can be. */
function wrapCell(text: string, width: number): string[] {
  const lines: string[] = [];
  let current = "";
  for (const word of text.split(/\s+/).filter((part) => part.length > 0)) {
    let rest = word;
    const joined = current === "" ? rest : `${current} ${rest}`;
    if (Bun.stringWidth(joined) <= width) {
      current = joined;
      continue;
    }
    if (current !== "") lines.push(current);
    // A word wider than the column is cut across lines.
    while (Bun.stringWidth(rest) > width) {
      const head = clipCells(rest, width);
      if (head === "") break;
      lines.push(head);
      rest = rest.slice(head.length);
    }
    current = rest;
  }
  if (current !== "" || lines.length === 0) lines.push(current);
  return lines;
}

/**
 * Markdown as styled lines, laid out like OpenTUI's Markdown renderable with
 * the TUI syntax style (theme.ts createTuiSyntaxStyle): headings bold in the
 * accent colour, list markers as written in bold accent, fenced code in its
 * language's colours (`colours`), or the code colour until it is read, set off
 * by a blank line on each side, quotes behind a faint
 * bar, rules and tables across `width`, inline emphasis, code spans and links.
 */
export function markdownLines(
  markdown: string,
  palette: Palette,
  width = 24,
  diagrams?: MarkdownDiagrams,
  colours?: CodeColouring,
): StyledText[] {
  return markdownBlockLines(markdown, palette, width, undefined, diagrams, colours).map(
    (entry) => entry.text,
  );
}

/**
 * The lines of a code block coloured as its fence's language (`codeColours.ts`): those read
 * so far, or null to show it in the code colour.
 */
export type CodeColouring = (
  info: string,
  source: string,
  closed: boolean,
  palette: Palette,
) => ReadonlyArray<ReadonlyArray<TextChunk>> | null;

/** How Markdown shows its `mermaid` code blocks; without it they are code blocks. */
export interface MarkdownDiagrams {
  /** What the MC said of a diagram's source; undefined until it answers (`mermaidDiagrams.ts`). */
  readonly get: (source: string) => MermaidRenderResult | undefined;
  /** The diagrams (counted from 0) the user switched to their source. */
  readonly showSource?: (index: number) => boolean;
}

/** A line of rendered Markdown, with the code block or table it belongs to. */
export interface MarkdownLine {
  readonly text: StyledText;
  /**
   * The fenced code block this line is in (counted from 0), its whole source, the
   * first word of its info string, and whether its closing fence was written.
   */
  readonly code?: {
    readonly index: number;
    readonly source: string;
    readonly language: string;
    readonly closed: boolean;
  };
  /** The table this line is in (counted from 0). */
  readonly table?: { readonly index: number; readonly table: MarkdownTable };
  /** Its paragraph, list, quote or heading reads right to left (`textDirection.ts`). */
  readonly rtl?: boolean;
  /** The alert this line titles (`> [!NOTE]`). */
  readonly alert?: string;
  /**
   * The Mermaid diagram this line is part of (counted from 0); its lines carry `code`
   * too, with the diagram's source. `title` is its first line; `drawable` when the
   * user can switch between its drawing and its source.
   */
  readonly diagram?: {
    readonly index: number;
    readonly title: boolean;
    readonly drawable: boolean;
  };
}

const ALERT = /^\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION|INSIGHT)\]\s*$/i;

// The bars Claude's explanatory styles draw above and below a note.
const INSIGHT = /^\s*`?★ Insight ─{3,}`?\s*$/;
const INSIGHT_END = /^\s*`?─{3,}`?\s*$/;

/** `markdown` with each of Claude's insights as an alert, quoted like GitHub's own. */
function withInsights(markdown: string): string {
  if (!markdown.includes("★ Insight")) return markdown;
  const read = codeFences();
  let inside = false;
  return markdown
    .split("\n")
    .map((line) => {
      const prose = read(line).kind === "prose";
      if (prose && (inside ? INSIGHT_END : INSIGHT).test(line)) {
        inside = !inside;
        return inside ? "\n> [!INSIGHT]" : "";
      }
      return inside ? `> ${line}` : line;
    })
    .join("\n");
}

// A fold's own tags, alone on a line: what it holds is drawn open, under its summary.
const FOLD =
  /^\s*(?:<\/details>|<details(?:\s[^<>]*)?>\s*(?:<summary>(?<opened>.*)<\/summary>)?|<summary>(?<summary>.*)<\/summary>)\s*$/i;

// What ends a list without a blank line before it: a heading, a quote, a code block, a table.
const LIST_END = /^(?:#{1,6}\s|>|`{3}|~{3}|\|)/;

// Code that is only text, which has no colours of its own.
const PLAIN_CODE = /^(?:text|txt|plain|plaintext)?$/i;

// Paragraphs as they were drawn in one set of colours. A reply being written is read again from
// its start for each piece of it, and only its last paragraph differs. Kept up to a size, each
// one counted as its characters and what drawing it takes at the least.
const PARAGRAPHS_SIZE = 1_000_000;
const paragraphSize = (raw: string) => raw.length + 200;
const paragraphs = new Map<string, StyledText>();
let paragraphsSize = 0;
let paragraphColours: ReadonlyArray<RGBA> = [];

function paragraph(raw: string, palette: Palette): StyledText {
  // What a link reads can change under the same text.
  if (raw.includes("model:") || (raw.includes("](") && (fileNames || raw.includes("hal-c2"))))
    return { chunks: inlineMarkdown(raw, palette) };
  // A palette is one object whose colours change with the theme.
  const colours = [palette.text, palette.accent, palette.warning, palette.dim];
  if (colours.some((colour, at) => colour !== paragraphColours[at])) {
    paragraphs.clear();
    paragraphsSize = 0;
    paragraphColours = colours;
  }
  const kept = paragraphs.get(raw);
  if (kept) {
    // The one drawn longest ago goes first.
    paragraphs.delete(raw);
    paragraphs.set(raw, kept);
    return kept;
  }
  // A copy: a part of a string keeps the whole of it in memory, here each version of the message.
  const own = Buffer.from(raw, "utf16le").toString("utf16le");
  const drawn = { chunks: inlineMarkdown(own, palette) };
  paragraphs.set(own, drawn);
  paragraphsSize += paragraphSize(own);
  for (const oldest of paragraphs.keys()) {
    if (paragraphsSize <= PARAGRAPHS_SIZE) break;
    paragraphs.delete(oldest);
    paragraphsSize -= paragraphSize(oldest);
  }
  return drawn;
}

/**
 * `markdownLines` with each line's block; with `tablesScroll` a table whose words do not fit
 * is wider than `width`, and `colours` colours code by its language. What a person `typed` keeps
 * its list numbers, folds and note bars as they typed them.
 */
export function markdownBlockLines(
  markdown: string,
  palette: Palette,
  width = 24,
  tablesScroll = false,
  diagrams?: MarkdownDiagrams,
  colours?: CodeColouring,
  typed = false,
): MarkdownLine[] {
  const before = fileNames;
  const source = withReferenceLinks(printable(typed ? markdown : withInsights(markdown)));
  fileNames = sharedNames(source);
  try {
    return blockLines(source, palette, width, tablesScroll, diagrams, colours, typed);
  } finally {
    fileNames = before;
  }
}

function blockLines(
  markdown: string,
  palette: Palette,
  width: number,
  tablesScroll: boolean,
  diagrams: MarkdownDiagrams | undefined,
  colours: CodeColouring | undefined,
  typed: boolean,
): MarkdownLine[] {
  const lines: MarkdownLine[] = [];
  const blankLast = () => lines.length === 0 || plainText(lines.at(-1)!.text) === "";
  const push = (...texts: StyledText[]) => {
    for (const text of texts) lines.push({ text });
  };
  // The paragraph, list, quote or heading being read, and its first line: it reads one way.
  let prose = null as { readonly kind: string; readonly from: number } | null;
  const anyRtl = hasRtl(markdown);
  const endProse = () => {
    if (prose === null) return;
    const block = lines.slice(prose.from);
    if (readsRtl(block.flatMap(({ text }) => [...text.chunks, chunk(" ")])))
      block.forEach((entry, offset) => (lines[prose!.from + offset] = { ...entry, rtl: true }));
    prose = null;
  };
  const inProse = (kind: string) => {
    if (!anyRtl || prose?.kind === kind) return;
    endProse();
    prose = { kind, from: lines.length };
  };
  const separate = () => {
    if (!blankLast()) push(styled(chunk("")));
  };
  const read = codeFences();
  const numbers = listNumbers();
  const markerOf = (item: RegExpExecArray) =>
    typed ? item[2]! : numbers.marker(indentOf(item[0]), item[2]!);
  // What stands before each line of the open code block and is no part of its code: the bar of
  // the quote it is in, or the indent its fence has under a list item.
  let codeMargin: TextChunk | null = null;
  let codeSource: string[] = [];
  let afterBlock = false;
  let table: string[] = [];
  let tableCount = 0;
  let codeCount = 0;
  let diagramCount = 0;
  // The open code block's lines: each carries the whole source once the block ends.
  let codeStart = -1;
  // The open block is a `mermaid` one (and diagrams are drawn).
  let mermaid = false;
  let language = "";
  const closeCode = (closed = false) => {
    if (codeStart < 0) return;
    const block = lines.slice(codeStart);
    const code = {
      index: codeCount,
      source: codeSource.join("\n"),
      language,
      closed,
    };
    if (mermaid && closed && diagrams) {
      // Drawn only once its fence closes: a diagram being written is code so far.
      const index = diagramCount;
      const shown = mermaidLines(
        code.source,
        diagrams.get(code.source),
        palette,
        width - (codeMargin ? cellsIn([codeMargin]) : 0),
        diagrams.showSource?.(index) ?? false,
      );
      lines.length = codeStart;
      shown.lines.forEach((text, offset) => {
        lines.push({
          text: styled(codeMargin, ...text.chunks),
          code,
          diagram: { index, title: offset === 0, drawable: shown.drawable },
        });
      });
      diagramCount += 1;
    } else {
      // Its lines read so far in their language's colours, the rest in the code colour.
      const coloured = colours?.(language, code.source, closed, palette);
      block.forEach((entry, offset) => {
        const parts = coloured?.[offset];
        const text = parts?.length ? styled(codeMargin, ...parts) : entry.text;
        lines[codeStart + offset] = { text, code };
      });
    }
    codeCount += 1;
    codeStart = -1;
    mermaid = false;
  };
  let quoteOpen = false;
  // The table being read sits inside a quote: it is boxed behind the quote's bar.
  let tableQuoted = false;
  const flushTable = () => {
    if (table.length === 0) return;
    // A quoted table needs no blank line of its own: the bar sets it off.
    if (!tableQuoted) separate();
    const parsed = parseMarkdownTable(table);
    const block = { index: tableCount, table: parsed };
    const boxed = tableLines(
      parsed,
      tableQuoted ? Math.max(8, width - 2) : width,
      palette,
      tablesScroll,
    );
    for (const text of boxed) {
      lines.push({
        text: tableQuoted ? styled(chunk("│ ", { fg: palette.faint }), ...text.chunks) : text,
        table: block,
      });
    }
    tableCount += 1;
    table = [];
    // A quote that goes on after its table keeps its bar unbroken, as the table's start does.
    afterBlock = !tableQuoted;
    tableQuoted = false;
  };
  for (const raw of markdown.split("\n")) {
    const quoted = raw.match(QUOTE);
    const place = read(raw);
    if (place.kind === "code") {
      codeSource.push(place.code);
      const fg = PLAIN_CODE.test(language) ? palette.text : palette.warning;
      push(styled(codeMargin, chunk(place.code, { fg })));
      continue;
    }
    if (codeStart >= 0) {
      // Its fence closed it, or the quote it is in ended.
      closeCode(true);
      afterBlock = !(place.kind === "close" && quoted);
      if (place.kind === "close") continue;
    }
    const startsQuote = quoted !== null && !quoteOpen;
    quoteOpen = quoted !== null;
    const quotedRow = quoted !== null && TABLE_ROW.test(quoted[1] ?? "");
    const item = place.kind === "prose" ? LIST_ITEM.exec(raw) : null;
    // Text at the left edge ends the lists above it, unless it goes on with an item's paragraph.
    if (!item && /^\S/.test(raw) && (LIST_END.test(raw) || afterBlock || blankLast()))
      numbers.end();
    if (TABLE_ROW.test(raw) || quotedRow) {
      if (table.length > 0 && tableQuoted !== quotedRow) flushTable();
      endProse();
      tableQuoted = quotedRow;
      table.push(quotedRow ? quoted![1]! : raw);
      continue;
    }
    flushTable();
    if (place.kind === "open") {
      const margin = (quoted ? "│ " : "") + " ".repeat(place.indent);
      codeMargin = margin === "" ? null : chunk(margin, { fg: palette.faint });
      codeSource = [];
      mermaid = isMermaidInfo(place.info);
      language = place.info.trim().split(/\s+/)[0] ?? "";
      endProse();
      // As with a table, the bar sets a quoted block off, and so does the item it starts.
      if (place.item === "" ? !quoted : afterBlock) separate();
      if (place.item !== "") {
        const bar = quoted && chunk("│ ", { fg: palette.faint });
        const started = LIST_ITEM.exec(place.item)!;
        const marker = quoted ? started[2]! : markerOf(started);
        push(styled(bar, chunk(`${started[1]}${marker}`, { fg: palette.accent, bold: true })));
      }
      codeStart = lines.length;
      continue;
    }
    if (raw.trim().length === 0) {
      // A list may have blank lines between its items.
      if (prose?.kind !== "list") endProse();
      // One blank line between blocks; none leading.
      if (!blankLast()) push(styled(chunk("")));
      afterBlock = false;
      continue;
    }
    if (afterBlock) separate();
    afterBlock = false;
    const heading = raw.match(HEADING);
    if (heading) {
      endProse();
      inProse("heading");
      push({
        chunks: inlineMarkdown(heading[2] ?? "", palette, { fg: palette.accent, bold: true }),
      });
      continue;
    }
    if (RULE.test(raw)) {
      endProse();
      push(styled(chunk("─".repeat(Math.max(1, width)), { fg: palette.dim })));
      continue;
    }
    if (item) {
      inProse("list");
      push(
        styled(
          item[1] ? chunk(item[1]) : null,
          chunk(markerOf(item), { fg: palette.accent, bold: true }),
          chunk(" "),
          ...inlineMarkdown(item[3] ?? "", palette),
        ),
      );
      continue;
    }
    if (quoted) {
      inProse("quote");
      // GitHub's alerts: a quote that opens with `[!NOTE]` alone on its line is titled by its kind.
      const alert = startsQuote ? ALERT.exec(quoted[1] ?? "")?.[1] : undefined;
      if (alert) {
        const title = alert[0]!.toUpperCase() + alert.slice(1).toLowerCase();
        lines.push({
          text: styled(
            chunk("│ ", { fg: alertColor(title, palette) }),
            chunk(title, { fg: alertColor(title, palette), bold: true }),
          ),
          alert: title,
        });
        continue;
      }
      push(
        styled(
          chunk("│ ", { fg: palette.faint }),
          ...inlineMarkdown(quoted[1] ?? "", palette, { fg: palette.dim, italic: true }),
        ),
      );
      continue;
    }
    const fold = typed ? null : FOLD.exec(raw);
    if (fold) {
      endProse();
      const summary = (fold.groups!.opened ?? fold.groups!.summary ?? "").trim();
      if (summary === "") continue;
      separate();
      inProse("summary");
      push(
        styled(
          chunk("▾ ", { fg: palette.accent }),
          ...inlineMarkdown(summary, palette, { bold: true }),
        ),
      );
      endProse();
      continue;
    }
    // An indented line under a list item goes on with it.
    if (prose?.kind !== "list" || !/^\s/.test(raw)) inProse("paragraph");
    push(paragraph(raw, palette));
  }
  // A code block still being written is a code block already.
  closeCode();
  endProse();
  flushTable();
  while (lines.length > 0 && plainText(lines.at(-1)!.text) === "") lines.pop();
  return lines;
}

/** A fence's info string names Mermaid (` ```mermaid `). */
const isMermaidInfo = (info: string) => info.trim().split(/\s+/)[0]?.toLowerCase() === "mermaid";

/**
 * The source of a Markdown text that is one `mermaid` code block and nothing else (a
 * page keeps such a block as written), or null.
 */
export function mermaidFenceSource(markdown: string): string | null {
  const lines = printable(markdown).replace(/\n+$/, "").split("\n");
  const open = lines[0]?.match(FENCE_PATTERN);
  if (!open?.[1] || lines.length < 2 || !isMermaidInfo(lines[0]!.slice(open[0].length))) {
    return null;
  }
  const fence = open[1];
  const closes = (line: string) => {
    const close = /^[ \t]{0,3}(`{3,}|~{3,})\s*$/.exec(line)?.[1];
    return close !== undefined && close[0] === fence[0] && close.length >= fence.length;
  };
  const end = lines.findIndex((line, index) => index > 0 && closes(line));
  return end === lines.length - 1 ? lines.slice(1, end).join("\n") : null;
}

/** The type a diagram's source names itself by: its first word past front matter and comments. */
function mermaidKind(source: string): string | null {
  let lines = source.split("\n").map((line) => line.trim());
  if (lines.find((line) => line !== "") === "---") {
    const start = lines.indexOf("---");
    const end = lines.indexOf("---", start + 1);
    lines = end < 0 ? [] : lines.slice(end + 1);
  }
  const first = lines.find((line) => line !== "" && !line.startsWith("%%"));
  return first?.split(/\s+/)[0] ?? null;
}

/** A Mermaid diagram as the terminal shows it: a title line, then its drawing or its source. */
export interface MermaidView {
  readonly lines: StyledText[];
  /** The MC drew it in characters that fit: the user may switch to the source and back. */
  readonly drawable: boolean;
}

/**
 * A Mermaid diagram from what the MC said of it (`result`, undefined while it is asked):
 * its title names its type, then comes its drawing in characters when there is one that
 * fits `width` and the user has not asked for the `source`, else the source under the
 * reason it is not drawn, wrapped to `width`. Drawing and source are never wrapped.
 */
export function mermaidLines(
  source: string,
  result: MermaidRenderResult | undefined,
  palette: Palette,
  width: number,
  showSource = false,
): MermaidView {
  const kind = result?.kind ?? mermaidKind(source) ?? "Mermaid";
  const drawing =
    result?.status === "drawn" && result.text !== undefined
      ? result.text
          .replace(/\s+$/, "")
          .split("\n")
          .map((line) => line.trimEnd())
      : null;
  const wide = drawing ? Math.max(0, ...drawing.map((line) => Bun.stringWidth(line))) : 0;
  const drawable = drawing !== null && wide <= width;
  const note = result === undefined ? " · drawing…" : drawable && showSource ? " · source" : "";
  const title = styled(
    chunk(`◇ ${kind} diagram`, { fg: palette.accent, bold: true }),
    note !== "" && chunk(note, { fg: palette.dim }),
  );
  const sourceLines = source
    .split("\n")
    .map((line) => styled(chunk(line, { fg: palette.warning })));
  if (drawable && !showSource) {
    return {
      drawable,
      lines: [title, ...drawing.map((line) => styled(chunk(line, { fg: palette.text })))],
    };
  }
  const reason =
    result === undefined || drawable
      ? null
      : drawing
        ? {
            text: `Drawn ${wide} columns wide, wider than the ${width} here: its source instead.`,
            fg: palette.dim,
          }
        : result.status === "drawn"
          ? null
          : {
              text:
                result.line != null
                  ? `Line ${result.line}${result.column != null ? `, column ${result.column}` : ""}: ${result.reason}`
                  : result.reason,
              fg: result.status === "unsupported" ? palette.dim : palette.error,
            };
  return {
    drawable,
    lines: [
      title,
      ...(reason
        ? wrapCell(reason.text, Math.max(8, width)).map((text) =>
            styled(chunk(text, { fg: reason.fg })),
          )
        : []),
      ...sourceLines,
    ],
  };
}

function alertColor(title: string, palette: Palette): RGBA {
  switch (title) {
    case "Tip":
      return palette.success;
    case "Warning":
      return palette.warning;
    case "Caution":
      return palette.error;
    default:
      return palette.accent;
  }
}

/** Layout rather than text: whitespace, and the lines of tables and quote bars. */
export const LAYOUT = /[\s\u2500-\u257f]/;

/** A place in lines of text: the line, and the code unit of it. */
export interface LinePlace {
  readonly line: number;
  readonly at: number;
}

export interface LineSpan {
  readonly from: LinePlace;
  /** Just past its end, on the line it ends on. */
  readonly to: LinePlace;
}

/**
 * Where the `nth` occurrence of `needle` (text without its layout, matched across line breaks)
 * is in `lines`; null when it is not there.
 */
export function findQuote(
  lines: ReadonlyArray<string>,
  needle: string,
  nth: number,
): LineSpan | null {
  let drawn = "";
  // Where each code unit of `drawn` is.
  const places: LinePlace[] = [];
  lines.forEach((text, line) => {
    for (let at = 0; at < text.length; at += 1) {
      if (LAYOUT.test(text[at]!)) continue;
      drawn += text[at];
      places.push({ line, at });
    }
  });
  let start = drawn.indexOf(needle);
  for (let i = 0; i < nth && start >= 0; i += 1) start = drawn.indexOf(needle, start + 1);
  if (needle === "" || start < 0) return null;
  const last = places[start + needle.length - 1]!;
  return { from: places[start]!, to: { line: last.line, at: last.at + 1 } };
}

/** `text`, line `line` of what `span` is in, with its part of the span drawn on `bg`. */
export function highlightSpan(
  text: StyledText,
  line: number,
  { from, to }: LineSpan,
  bg: RGBA,
): StyledText {
  if (line < from.line || line > to.line) return text;
  const start = line === from.line ? from.at : 0;
  const end = line === to.line ? to.at : Infinity;
  let at = 0;
  return {
    chunks: text.chunks.flatMap((part) => {
      const head = Math.max(0, start - at);
      const tail = end - at;
      at += part.text.length;
      if (head >= part.text.length || tail <= head) return [part];
      return [
        { ...part, text: part.text.slice(0, head) },
        // Underlined too: a theme's selection colour can be its background.
        {
          ...part,
          text: part.text.slice(head, tail),
          bg,
          attributes: (part.attributes ?? 0) | TextAttributes.UNDERLINE,
        },
        { ...part, text: part.text.slice(tail) },
      ].filter((piece) => piece.text !== "");
    }),
  };
}
