import type { SimpleHighlight } from "@opentui/core";

// Python, Elixir and QML, which OpenTUI's tree-sitter ships no grammar for. A small scanner
// reads them into the same scopes tree-sitter would give (`keyword`, `string`, `comment`,
// `number`, `boolean`, `function`, `type`, `attribute`), so `codeColours` maps them to the
// palette like any other language. It makes one linear pass over the text and keeps no
// state between calls.

interface Language {
  readonly keywords: ReadonlySet<string>;
  readonly literals: ReadonlySet<string>;
  /** Comment openers that run to the end of the line. */
  readonly lineComments: ReadonlyArray<string>;
  /** `/* ... *\/` comments. */
  readonly blockComments: boolean;
  /** Quote characters; a tripled one opens a string that spans lines (`tripleQuotes`). */
  readonly quotes: string;
  readonly tripleQuotes: boolean;
  /** A word starting with this is an attribute (a decorator, a module attribute). */
  readonly attributeMark?: string;
  /** `foo` before `(` is a call, and `foo?` / `foo!` are names (Elixir). */
  readonly nameSuffix?: RegExp;
}

const words = (list: string) => new Set(list.split(/\s+/).filter(Boolean));

const LANGUAGES: Record<string, Language> = {
  python: {
    keywords: words(
      `and as assert async await break class continue def del elif else except finally for from
       global if import in is lambda match case nonlocal not or pass raise return try while with yield`,
    ),
    literals: words("True False None"),
    lineComments: ["#"],
    blockComments: false,
    quotes: `"'`,
    tripleQuotes: true,
    attributeMark: "@",
  },
  elixir: {
    keywords: words(
      `alias and case catch cond def defdelegate defexception defguard defimpl defmacro defmacrop
       defmodule defp defprotocol defstruct do else end fn for if import in not or quote raise
       receive require rescue reraise return super throw try unless unquote use when with`,
    ),
    literals: words("true false nil"),
    lineComments: ["#"],
    blockComments: false,
    quotes: `"'`,
    tripleQuotes: true,
    attributeMark: "@",
    nameSuffix: /[?!]/y,
  },
  qml: {
    keywords: words(
      `as break case catch continue default delete do else enum finally for function if import in
       instanceof new of pragma property readonly required return signal switch this throw try
       typeof var let const while with alias component`,
    ),
    literals: words("true false null undefined"),
    lineComments: ["//"],
    blockComments: true,
    quotes: "\"'`",
    tripleQuotes: false,
  },
};

const NUMBER =
  /(?:0[xX][\da-fA-F_]+|0[bB][01_]+|0[oO][0-7_]+|(?:\d[\d_]*\.?[\d_]*|\.\d[\d_]*)(?:[eE][+-]?\d+)?)/y;
const WORD = /[A-Za-z_][A-Za-z0-9_]*/y;

/** Whether `filetype` is one this scanner reads. */
export const scansFiletype = (filetype: string): boolean => filetype in LANGUAGES;

/** The scopes of `text` read as `filetype`, in the order tree-sitter gives them. */
export function scanCode(text: string, filetype: string): SimpleHighlight[] {
  const language = LANGUAGES[filetype];
  if (!language) return [];
  const found: SimpleHighlight[] = [];
  const end = text.length;
  let at = 0;
  while (at < end) {
    const ch = text[at]!;
    const lineComment = language.lineComments.find((opener) => text.startsWith(opener, at));
    if (lineComment) {
      const stop = lineEnd(text, at);
      found.push([at, stop, "comment"]);
      at = stop;
    } else if (language.blockComments && text.startsWith("/*", at)) {
      const close = text.indexOf("*/", at + 2);
      const stop = close < 0 ? end : close + 2;
      found.push([at, stop, "comment"]);
      at = stop;
    } else if (language.quotes.includes(ch)) {
      const stop = stringEnd(text, at, language);
      found.push([at, stop, "string"]);
      at = stop;
    } else if (language.attributeMark === ch && /[A-Za-z_]/.test(text[at + 1] ?? "")) {
      WORD.lastIndex = at + 1;
      const stop = WORD.exec(text) ? WORD.lastIndex : at + 1;
      found.push([at, stop, "attribute"]);
      at = stop;
    } else if (/\d/.test(ch) || (ch === "." && /\d/.test(text[at + 1] ?? ""))) {
      NUMBER.lastIndex = at;
      const stop = NUMBER.exec(text) ? NUMBER.lastIndex : at + 1;
      found.push([at, stop, "number"]);
      at = stop;
    } else if (/[A-Za-z_]/.test(ch)) {
      WORD.lastIndex = at;
      WORD.exec(text);
      let stop = WORD.lastIndex;
      if (language.nameSuffix) {
        language.nameSuffix.lastIndex = stop;
        if (language.nameSuffix.test(text)) stop += 1;
      }
      const word = text.slice(at, stop);
      // A property read after a dot is not a keyword (`self.import`, `Map.fn`).
      const member = text[at - 1] === ".";
      if (!member && language.keywords.has(word)) found.push([at, stop, "keyword"]);
      else if (!member && language.literals.has(word)) found.push([at, stop, "boolean"]);
      else if (/^[A-Z]/.test(word)) found.push([at, stop, "type"]);
      else if (text[stop] === "(") found.push([at, stop, "function"]);
      at = stop;
    } else {
      at += 1;
    }
  }
  return found;
}

const lineEnd = (text: string, from: number) => {
  const stop = text.indexOf("\n", from);
  return stop < 0 ? text.length : stop;
};

/** Where the string opening at `from` ends: past its closing quote, or the text's end. */
function stringEnd(text: string, from: number, language: Language): number {
  const quote = text[from]!;
  const triple = language.tripleQuotes && text.startsWith(quote.repeat(3), from);
  const closer = triple ? quote.repeat(3) : quote;
  // A backtick string spans lines in QML; other single strings stop at the line's end.
  const spans = triple || quote === "`";
  let at = from + closer.length;
  while (at < text.length) {
    const ch = text[at]!;
    if (ch === "\\") at += 2;
    else if (text.startsWith(closer, at)) return at + closer.length;
    else if (ch === "\n" && !spans) return at;
    else at += 1;
  }
  return text.length;
}
