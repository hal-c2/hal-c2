// Splits a multi-file git unified diff into per-file sections so each can render
// in its own <diff> with the file's language highlighting (OpenTUI's <diff> takes
// a single `filetype`, so one component per file is the only way to colour each
// file's code correctly). Mirrors the web DiffPanel's per-file rendering.

/** What happened to a file whose content was not only edited. */
export type DiffChange = "added" | "deleted" | "renamed";

export interface DiffFile {
  /** Display path (the new path; the old path for pure deletions). */
  readonly path: string;
  /** OpenTUI syntax-highlight grammar for this file, or undefined (no language). */
  readonly filetype: string | undefined;
  /** Null for an ordinary edit. */
  readonly change: DiffChange | null;
  /** The lines its hunks add and delete. */
  readonly additions: number;
  readonly deletions: number;
  /** The file's diff text, fed to <diff>. */
  readonly body: string;
}

// The languages with a tree-sitter grammar: OpenTUI's own and those in `apps/tui/grammars`
// (`host/codeColours.ts` registers them). A dialect is read with its language's grammar;
// anything else keeps the generic diff (+/-) colouring with no code highlighting.
const FILETYPE_BY_EXT: Readonly<Record<string, string>> = {
  ts: "typescript",
  tsx: "typescript",
  mts: "typescript",
  cts: "typescript",
  js: "javascript",
  jsx: "javascript",
  mjs: "javascript",
  cjs: "javascript",
  md: "markdown",
  markdown: "markdown",
  zig: "zig",
  py: "python",
  pyi: "python",
  ex: "elixir",
  exs: "elixir",
  qml: "qml",
  lua: "lua",
  luau: "lua",
  xml: "xml",
  xsd: "xml",
  xsl: "xml",
  xslt: "xml",
  svg: "xml",
  asm: "asm",
  nasm: "asm",
  s: "asm",
};

/** The highlight grammar for a file name's extension, or undefined. */
export function filetypeForExtension(extension: string): string | undefined {
  const name = extension.toLowerCase();
  return Object.hasOwn(FILETYPE_BY_EXT, name) ? FILETYPE_BY_EXT[name] : undefined;
}

/** Map a path to a highlight grammar (by extension), or undefined. */
export function filetypeForPath(path: string): string | undefined {
  const base = path.split("/").pop() ?? path;
  const dot = base.lastIndexOf(".");
  if (dot <= 0) return undefined;
  return filetypeForExtension(base.slice(dot + 1));
}

/** Strip a leading `a/` or `b/` (git prefix) from a diff path. */
function stripGitPrefix(path: string): string {
  return path.startsWith("a/") || path.startsWith("b/") ? path.slice(2) : path;
}

const GIT_ESCAPE_BYTES: Readonly<Record<string, number>> = {
  a: 0x07,
  b: 0x08,
  t: 0x09,
  n: 0x0a,
  v: 0x0b,
  f: 0x0c,
  r: 0x0d,
  '"': 0x22,
  "\\": 0x5c,
};

/** Decode Git's C-style quoted pathname, including UTF-8 octal byte escapes. */
function decodeGitPath(value: string): string {
  // Git ends a name holding a space with a tab. The name's own spaces are part of it.
  const name = value.replace(/[\t\r]+$/, "");
  if (name.length < 2 || !name.startsWith('"') || !name.endsWith('"')) return name;
  const source = name.slice(1, -1);
  const bytes: number[] = [];
  const encoder = new TextEncoder();
  for (let index = 0; index < source.length; index += 1) {
    const char = source[index] as string;
    if (char !== "\\") {
      const codePoint = source.codePointAt(index);
      const literal = codePoint === undefined ? char : String.fromCodePoint(codePoint);
      bytes.push(...encoder.encode(literal));
      if (literal.length > 1) index += 1;
      continue;
    }
    const escaped = source[index + 1];
    if (escaped === undefined) {
      bytes.push(0x5c);
      continue;
    }
    if (/[0-7]/.test(escaped)) {
      const octal = source.slice(index + 1).match(/^[0-7]{1,3}/)?.[0] ?? escaped;
      bytes.push(Number.parseInt(octal, 8));
      index += octal.length;
      continue;
    }
    bytes.push(GIT_ESCAPE_BYTES[escaped] ?? encoder.encode(escaped)[0] ?? 0);
    index += 1;
  }
  return new TextDecoder().decode(Uint8Array.from(bytes));
}

/** Parse the two possibly quoted paths from a `diff --git` header. */
function diffGitPaths(value: string): string[] {
  // Unquoted, one name twice: the halves tell it apart where it has spaces of its own.
  const half = (value.length - 1) / 2;
  if (value[0] !== '"' && value[half] === " " && value.slice(2, half) === value.slice(half + 3)) {
    return [value.slice(0, half), value.slice(half + 1)];
  }
  const paths: string[] = [];
  let index = 0;
  while (index < value.length && paths.length < 2) {
    while (/\s/.test(value[index] ?? "")) index += 1;
    if (index >= value.length) break;
    const start = index;
    if (value[index] === '"') {
      index += 1;
      while (index < value.length) {
        if (value[index] === "\\") {
          index += 2;
          continue;
        }
        if (value[index] === '"') {
          index += 1;
          break;
        }
        index += 1;
      }
    } else {
      while (index < value.length && !/\s/.test(value[index] ?? "")) index += 1;
    }
    paths.push(decodeGitPath(value.slice(start, index)));
  }
  return paths;
}

function pathForSection(lines: ReadonlyArray<string>): string {
  let newPath: string | null = null;
  let oldPath: string | null = null;
  for (const line of lines) {
    // Headers only appear before the first hunk; content lines rendered as
    // `++ …`/`-- …` additions/removals must not override the real path.
    if (line.startsWith("@@")) break;
    if (line.startsWith("+++ ")) newPath = decodeGitPath(line.slice(4));
    else if (line.startsWith("--- ")) oldPath = decodeGitPath(line.slice(4));
    // A rename without edits has no +++ line; this one names it whole, without the prefix.
    else if (line.startsWith("rename to ")) newPath = `b/${decodeGitPath(line.slice(10))}`;
    else if (line.startsWith("diff --git ")) {
      // `diff --git a/x b/y` — fall back to the b-path when no +++ is present.
      const parts = diffGitPaths(line.slice("diff --git ".length));
      if (parts.length === 2 && newPath === null) newPath = parts[1] ?? null;
    }
  }
  // Prefer the new path; for deletions (+++ /dev/null) use the old path.
  const chosen =
    newPath && newPath !== "/dev/null"
      ? newPath
      : oldPath && oldPath !== "/dev/null"
        ? oldPath
        : newPath;
  return chosen ? stripGitPrefix(chosen) : "(unknown)";
}

/** What the file's header lines, before its first hunk, say happened to it. */
function changeOfSection(lines: ReadonlyArray<string>): DiffChange | null {
  for (const line of lines) {
    if (line.startsWith("@@")) break;
    // A tool call's own diff has no mode lines: the missing side says it.
    if (line.startsWith("new file mode ") || line === "--- /dev/null") return "added";
    if (line.startsWith("deleted file mode ") || line === "+++ /dev/null") return "deleted";
    if (line.startsWith("rename from ")) return "renamed";
  }
  return null;
}

/** The lines the file's hunks, past its header, add and delete. */
function countsOfSection(lines: ReadonlyArray<string>) {
  const start = lines.findIndex((line) => line.startsWith("@@"));
  const hunks = start < 0 ? [] : lines.slice(start);
  return {
    additions: hunks.filter((line) => line.startsWith("+")).length,
    deletions: hunks.filter((line) => line.startsWith("-")).length,
  };
}

const HUNK_HEADER = /^@@ -\d+(?:,(\d+))? \+\d+(?:,(\d+))? @@/;

/** What the MC ends a patch with that it cut at its size limit. */
const CUT_MARK = "\n\n[truncated]";

/** Whether the MC cut `diff` short. */
export const isCutDiff = (diff: string): boolean => diff.endsWith(CUT_MARK);

/**
 * A cut patch up to its last whole line, with the hunk the cut fell in counted anew: its header
 * still counts the lines that are gone, and the viewer refuses a hunk that does not add up.
 * A file cut before its first hunk has nothing to show and goes.
 */
export function withoutCut(diff: string): string {
  if (!isCutDiff(diff)) return diff;
  const lines = diff.slice(0, -CUT_MARK.length).split("\n").slice(0, -1);
  const at = lines.findLastIndex(
    (line) => line.startsWith("@@ ") || line.startsWith("diff --git "),
  );
  const header = /^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@(.*)$/.exec(lines[at] ?? "");
  if (!header) return lines.slice(0, Math.max(at, 0)).join("\n");
  const hunk = lines.slice(at + 1).filter((line) => !line.startsWith("\\"));
  const added = hunk.filter((line) => line.startsWith("+")).length;
  const deleted = hunk.filter((line) => line.startsWith("-")).length;
  const kept = hunk.length - added - deleted;
  const [, oldStart, newStart, heading] = header;
  lines[at] = `@@ -${oldStart},${kept + deleted} +${newStart},${kept + added} @@${heading}`;
  return lines.join("\n");
}

/**
 * Under `diff.suppressBlankEmpty` git writes a blank context line as an empty row, not " ";
 * the hunk's own counts tell it from the blank row that ends the diff. Without the space
 * the viewer drops the row and numbers every later line of the hunk wrong.
 */
function restoreBlankContext(lines: ReadonlyArray<string>): string[] {
  let oldLeft = 0;
  let newLeft = 0;
  return lines.map((line) => {
    const header = HUNK_HEADER.exec(line);
    if (header) {
      oldLeft = Number(header[1] ?? 1);
      newLeft = Number(header[2] ?? 1);
      return line;
    }
    if (oldLeft <= 0 && newLeft <= 0) return line;
    if (line.startsWith("-")) oldLeft -= 1;
    else if (line.startsWith("+")) newLeft -= 1;
    else if (line.startsWith(" ")) {
      oldLeft -= 1;
      newLeft -= 1;
    } else if (line === "") {
      oldLeft -= 1;
      newLeft -= 1;
      return " ";
    }
    return line;
  });
}

/**
 * Split a unified diff into per-file sections. Files are delimited by `diff --git`
 * lines; a diff with none (a bare `--- / +++` patch) is returned as one section.
 * Returns an empty array for blank input.
 */
export function splitUnifiedDiff(diff: string): DiffFile[] {
  if (diff.trim().length === 0) return [];
  const lines = diff.split("\n");

  // Collect index ranges of each `diff --git` header.
  const starts: number[] = [];
  for (let i = 0; i < lines.length; i += 1) {
    if (lines[i]?.startsWith("diff --git ")) starts.push(i);
  }

  if (starts.length === 0) {
    const path = pathForSection(lines);
    return [
      {
        path,
        filetype: filetypeForPath(path),
        change: changeOfSection(lines),
        ...countsOfSection(lines),
        body: restoreBlankContext(lines).join("\n"),
      },
    ];
  }

  const files: DiffFile[] = [];
  for (let s = 0; s < starts.length; s += 1) {
    const from = starts[s] ?? 0;
    const to = s + 1 < starts.length ? (starts[s + 1] ?? lines.length) : lines.length;
    const sectionLines = restoreBlankContext(lines.slice(from, to));
    const path = pathForSection(sectionLines);
    files.push({
      path,
      filetype: filetypeForPath(path),
      change: changeOfSection(sectionLines),
      ...countsOfSection(sectionLines),
      body: sectionLines.join("\n"),
    });
  }
  return files;
}
