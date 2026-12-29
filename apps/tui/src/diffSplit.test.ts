import { describe, expect, it } from "bun:test";

import { filetypeForPath, isCutDiff, splitUnifiedDiff, withoutCut } from "./diffSplit.ts";

describe("filetypeForPath", () => {
  it("maps known extensions to OpenTUI grammars", () => {
    expect(filetypeForPath("src/app.ts")).toBe("typescript");
    expect(filetypeForPath("a/Component.tsx")).toBe("typescript");
    expect(filetypeForPath("lib/util.js")).toBe("javascript");
    expect(filetypeForPath("README.md")).toBe("markdown");
    expect(filetypeForPath("build.zig")).toBe("zig");
    expect(filetypeForPath("lib/cart.exs")).toBe("elixir");
  });

  it("reads a dialect with its language's grammar", () => {
    for (const name of ["start.asm", "start.s", "start.S", "start.nasm"]) {
      expect(filetypeForPath(`boot/${name}`)).toBe("asm");
    }
    expect(filetypeForPath("game/player.luau")).toBe("lua");
    expect(filetypeForPath("site/page.xsl")).toBe("xml");
    expect(filetypeForPath("site/page.XSLT")).toBe("xml");
  });

  it("returns undefined for unknown or extensionless paths", () => {
    expect(filetypeForPath("data.toml")).toBeUndefined();
    expect(filetypeForPath("Makefile")).toBeUndefined();
    expect(filetypeForPath("odd.constructor")).toBeUndefined();
    expect(filetypeForPath(".gitignore")).toBeUndefined();
  });
});

describe("splitUnifiedDiff", () => {
  it("splits a multi-file git diff into per-file sections with filetypes", () => {
    const diff = [
      "diff --git a/src/a.ts b/src/a.ts",
      "index 111..222 100644",
      "--- a/src/a.ts",
      "+++ b/src/a.ts",
      "@@ -1 +1 @@",
      "-const a = 1;",
      "+const a = 2;",
      "diff --git a/docs/readme.md b/docs/readme.md",
      "index 333..444 100644",
      "--- a/docs/readme.md",
      "+++ b/docs/readme.md",
      "@@ -1 +1 @@",
      "-old",
      "+new",
    ].join("\n");

    const files = splitUnifiedDiff(diff);
    expect(files.map((f) => f.path)).toEqual(["src/a.ts", "docs/readme.md"]);
    expect(files.map((f) => f.filetype)).toEqual(["typescript", "markdown"]);
    // Each section keeps its own hunk and nothing leaks across files.
    expect(files[0]?.body).toContain("+const a = 2;");
    expect(files[0]?.body).not.toContain("readme");
    expect(files[1]?.body).toContain("+new");
  });

  it("uses the old path for a pure deletion (+++ /dev/null)", () => {
    const diff = [
      "diff --git a/src/gone.ts b/src/gone.ts",
      "deleted file mode 100644",
      "--- a/src/gone.ts",
      "+++ /dev/null",
      "@@ -1 +0,0 @@",
      "-was here",
    ].join("\n");
    expect(splitUnifiedDiff(diff)[0]?.path).toBe("src/gone.ts");
  });

  it("treats a diff with no `diff --git` header as a single section", () => {
    const diff = ["--- a/x.js", "+++ b/x.js", "@@ -1 +1 @@", "-1", "+2"].join("\n");
    const files = splitUnifiedDiff(diff);
    expect(files).toHaveLength(1);
    expect(files[0]?.path).toBe("x.js");
    expect(files[0]?.filetype).toBe("javascript");
  });

  it("returns an empty array for blank input", () => {
    expect(splitUnifiedDiff("")).toEqual([]);
    expect(splitUnifiedDiff("   \n  ")).toEqual([]);
  });

  it("ignores hunk content lines that render as `+++ `/`--- ` when finding the path", () => {
    const added = [
      "diff --git a/notes.md b/notes.md",
      "--- a/notes.md",
      "+++ b/notes.md",
      "@@ -1 +1,2 @@",
      " existing",
      "++ new bullet item",
    ].join("\n");
    expect(splitUnifiedDiff(added)[0]?.path).toBe("notes.md");
    expect(splitUnifiedDiff(added)[0]?.filetype).toBe("markdown");

    const deleted = [
      "diff --git a/legacy.sql b/legacy.sql",
      "deleted file mode 100644",
      "--- a/legacy.sql",
      "+++ /dev/null",
      "@@ -1,2 +0,0 @@",
      "-- legacy comment line",
      "-DROP TABLE users;",
    ].join("\n");
    expect(splitUnifiedDiff(deleted)[0]?.path).toBe("legacy.sql");
  });

  it("decodes quoted Git paths with spaces and UTF-8 octal escapes", () => {
    const diff = [
      'diff --git "a/src/my file.ts" "b/src/my file.ts"',
      '--- "a/src/my file.ts"',
      '+++ "b/src/my file.ts"',
      "@@ -1 +1 @@",
      "-old",
      "+new",
      'diff --git "a/src/\\360\\237\\230\\200.ts" "b/src/\\360\\237\\230\\200.ts"',
      '--- "a/src/\\360\\237\\230\\200.ts"',
      '+++ "b/src/\\360\\237\\230\\200.ts"',
    ].join("\n");
    expect(splitUnifiedDiff(diff).map((file) => file.path)).toEqual([
      "src/my file.ts",
      "src/😀.ts",
    ]);
  });

  it("gives a blank context line written empty its space back, and keeps the diff's own end", () => {
    const diff = [
      "diff --git a/a.ts b/a.ts",
      "--- a/a.ts",
      "+++ b/a.ts",
      "@@ -1,4 +1,4 @@",
      " one",
      "",
      "-two",
      "+2",
      " three",
      "",
    ].join("\n");
    expect(splitUnifiedDiff(diff)[0]?.body.split("\n")).toEqual([
      "diff --git a/a.ts b/a.ts",
      "--- a/a.ts",
      "+++ b/a.ts",
      "@@ -1,4 +1,4 @@",
      " one",
      " ",
      "-two",
      "+2",
      " three",
      "",
    ]);
  });
});

describe("what the headers say of a file", () => {
  const section = (...lines: string[]) => splitUnifiedDiff(lines.join("\n"))[0]!;

  it("tells an added, a deleted, a renamed and an edited file apart", () => {
    const changes = splitUnifiedDiff(
      [
        "diff --git a/new.ts b/new.ts",
        "new file mode 100644",
        "--- /dev/null",
        "+++ b/new.ts",
        "@@ -0,0 +1 @@",
        "+deleted file mode 100644",
        "diff --git a/gone.ts b/gone.ts",
        "deleted file mode 100644",
        "--- a/gone.ts",
        "+++ /dev/null",
        "@@ -1 +0,0 @@",
        "-gone",
        "diff --git a/old.ts b/moved.ts",
        "similarity index 100%",
        "rename from old.ts",
        "rename to moved.ts",
        "diff --git a/edited.ts b/edited.ts",
        "--- a/edited.ts",
        "+++ b/edited.ts",
        "@@ -1 +1 @@",
        "-new file mode 1",
        "+new file mode 2",
      ].join("\n"),
    ).map(({ path, change }) => [path, change]);
    expect(changes).toEqual([
      ["new.ts", "added"],
      ["gone.ts", "deleted"],
      ["moved.ts", "renamed"],
      ["edited.ts", null],
    ]);
  });

  it("tells an added and a deleted file by the missing side when no mode line says it", () => {
    expect(
      section("diff --git a/n b/n", "--- /dev/null", "+++ b/n", "@@ -0,0 +1 @@", "+n").change,
    ).toBe("added");
    expect(
      section("diff --git a/g b/g", "--- a/g", "+++ /dev/null", "@@ -1 +0,0 @@", "-g").change,
    ).toBe("deleted");
    // Inside a hunk the same text is a changed line.
    expect(
      section("diff --git a/e b/e", "--- a/e", "+++ b/e", "@@ -1 +0,0 @@", "--- /dev/null").change,
    ).toBeNull();
  });

  it("keeps the spaces of a file's own name", () => {
    expect(
      section("diff --git a/ lead b.ts b/ lead b.ts", "old mode 100644", "new mode 100755").path,
    ).toBe(" lead b.ts");
    expect(
      section(
        "diff --git a/plain.ts b/ lead.ts",
        "similarity index 100%",
        "rename from plain.ts",
        "rename to  lead.ts",
      ).path,
    ).toBe(" lead.ts");
    expect(
      section(
        "diff --git a/ lead.ts b/ lead.ts",
        "--- a/ lead.ts\t",
        "+++ b/ lead.ts\t",
        "@@ -1 +1 @@",
        "-a",
        "+b",
      ).path,
    ).toBe(" lead.ts");
  });
});

describe("withoutCut", () => {
  const head = (path: string) => [
    `diff --git a/${path} b/${path}`,
    `--- a/${path}`,
    `+++ b/${path}`,
  ];
  const cut = (...lines: string[]) => `${lines.join("\n")}\n\n[truncated]`;

  it("leaves a whole diff alone", () => {
    const diff = [...head("a.ts"), "@@ -1 +1 @@", "-a", "+b", ""].join("\n");
    expect(isCutDiff(diff)).toBe(false);
    expect(withoutCut(diff)).toBe(diff);
  });

  it("drops the half line and counts what is left of the hunk", () => {
    const diff = cut(
      ...head("a.ts"),
      "@@ -3,9 +3,8 @@ fn()",
      " kept",
      "-one",
      "-two",
      "+uno",
      "+do",
    );
    expect(isCutDiff(diff)).toBe(true);
    expect(withoutCut(diff)).toBe(
      [...head("a.ts"), "@@ -3,3 +3,2 @@ fn()", " kept", "-one", "-two", "+uno"].join("\n"),
    );
  });

  it("drops a file it was cut in before any of its lines", () => {
    const whole = [...head("a.ts"), "@@ -1 +1 @@", "-a", "+b"];
    expect(withoutCut(cut(...whole, "diff --git a/b.ts b/b.ts", "--- a/b"))).toBe(whole.join("\n"));
    expect(withoutCut(cut(...whole, "diff --git a/b.ts b/b."))).toBe(
      whole.join("\n").replace("@@ -1 +1 @@", "@@ -1,1 +1,1 @@"),
    );
  });
});
