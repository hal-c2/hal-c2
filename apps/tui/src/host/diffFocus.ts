import * as NodeCrypto from "node:crypto";

import type { LinkedLine } from "../mergeRequestLinks.ts";
import type { DiffSection } from "./diffSections.ts";

/** Where in a diff the viewer is asked to open. */
export interface DiffFocus {
  /** A file's path, or the start of its path's SHA-1. */
  readonly file: string;
  readonly line: LinkedLine | null;
}

/** Where that is in the diff that came: the section, the line to mark, or what is missing. */
export interface DiffPlace {
  readonly key: string | null;
  readonly line: { readonly side: "old" | "new"; readonly number: number } | null;
  readonly notice: string;
}

const HUNK = /^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@/;
const HASH = /^[0-9a-f]{8,40}$/;

const isNamed = (file: string) => {
  const hash = file.toLowerCase();
  if (!HASH.test(hash)) return (path: string) => path === file;
  return (path: string) =>
    path === file || NodeCrypto.createHash("sha1").update(path).digest("hex").startsWith(hash);
};

/** The row of a file's diff a link names, as the viewer numbers it: a removed line by its old number. */
function lineOf(body: string, line: LinkedLine): DiffPlace["line"] {
  let old = 0;
  let next = 0;
  let inHunk = false;
  for (const row of body.split("\n")) {
    const header = HUNK.exec(row);
    if (header) {
      old = Number(header[1]);
      next = Number(header[2]);
      inHunk = true;
      continue;
    }
    const mark = row[0];
    if (!inHunk || (mark !== "+" && mark !== "-" && mark !== " ")) continue;
    const named =
      line.at === "code"
        ? line.old === old && line.new === next
        : line.side === "old"
          ? mark !== "+" && line.line === old
          : mark !== "-" && line.line === next;
    if (named) return mark === "-" ? { side: "old", number: old } : { side: "new", number: next };
    if (mark !== "+") old += 1;
    if (mark !== "-") next += 1;
  }
  return null;
}

/**
 * Finds what a link names among the files that came. A link's file is only ever compared with
 * their paths, so it cannot name anything outside the diff. `whole` is false when the host
 * held some changes back, so a file that is not there may still be part of them.
 */
export function placeInDiff(
  sections: ReadonlyArray<DiffSection>,
  focus: DiffFocus,
  whole: boolean,
): DiffPlace {
  const named = isNamed(focus.file);
  const files = sections.filter((section) => named(section.path));
  if (files.length === 0) {
    const notice = whole
      ? "The file the link names is not in these changes."
      : "The file the link names is not in the part of the changes that was read.";
    return { key: null, line: null, notice };
  }
  if (!focus.line) return { key: files[0]!.key, line: null, notice: "" };
  for (const file of files) {
    const line = lineOf(file.body, focus.line);
    if (line) return { key: file.key, line, notice: "" };
  }
  return {
    key: files[0]!.key,
    line: null,
    notice: "The line the link names is not in this file's changes.",
  };
}
