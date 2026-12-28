import { describe, expect, it } from "bun:test";
import * as NodeCrypto from "node:crypto";

import { placeInDiff } from "./diffFocus.ts";
import { createDiffSections } from "./diffSections.ts";

const sha1 = (path: string) => NodeCrypto.createHash("sha1").update(path).digest("hex");
const PATCH = [
  "diff --git a/src/a.ts b/src/a.ts",
  "--- a/src/a.ts",
  "+++ b/src/a.ts",
  "@@ -10,3 +10,3 @@",
  " ten",
  "-eleven",
  "+ELEVEN",
  " twelve",
  "@@ -40,2 +40,1 @@",
  " forty",
  "--- a/not a header, a removed line",
  "\\ No newline at end of file",
  "diff --git a/src/b.ts b/src/b.ts",
  "--- a/src/b.ts",
  "+++ b/src/b.ts",
  "@@ -1 +1 @@",
  "-x",
  "+y",
  "",
].join("\n");
const sections = createDiffSections().of(PATCH);
const place = (
  file: string,
  line: Parameters<typeof placeInDiff>[1]["line"] = null,
  whole = true,
) => placeInDiff(sections, { file, line }, whole);
const key = (path: string) => sections.find((section) => section.path === path)!.key;

describe("placeInDiff", () => {
  it("finds a file by its path, its SHA-1 and the start of it", () => {
    for (const file of ["src/b.ts", sha1("src/b.ts"), sha1("src/b.ts").slice(0, 9).toUpperCase()])
      expect(place(file)).toEqual({ key: key("src/b.ts"), line: null, notice: "" });
  });

  it("finds the row a line code stands at, a removed one by its old number", () => {
    const at = (old: number, next: number) =>
      place("src/a.ts", { at: "code", old, new: next }).line;
    expect(at(10, 10)).toEqual({ side: "new", number: 10 });
    expect(at(11, 11)).toEqual({ side: "old", number: 11 });
    expect(at(12, 11)).toEqual({ side: "new", number: 11 });
    // Lines between the hunks are counted from each hunk's own header.
    expect(at(41, 41)).toEqual({ side: "old", number: 41 });
  });

  it("finds a line by its side", () => {
    const on = (side: "old" | "new", line: number) =>
      place("src/a.ts", { at: "side", side, line }).line;
    expect(on("old", 11)).toEqual({ side: "old", number: 11 });
    expect(on("new", 11)).toEqual({ side: "new", number: 11 });
    expect(on("old", 12)).toEqual({ side: "new", number: 12 });
  });

  it("says what is missing", () => {
    expect(place("src/a.ts", { at: "side", side: "new", line: 25 })).toEqual({
      key: key("src/a.ts"),
      line: null,
      notice: "The line the link names is not in this file's changes.",
    });
    expect(place("../../etc/passwd")).toMatchObject({
      key: null,
      notice: "The file the link names is not in these changes.",
    });
    expect(place("src/c.ts", null, false).notice).toContain(
      "the part of the changes that was read",
    );
  });
});
