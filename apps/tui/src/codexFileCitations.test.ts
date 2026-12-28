import { describe, expect, it } from "bun:test";

import { withCodexFileCitations } from "./codexFileCitations.ts";
import { fileReferences } from "./host/features/conversation.ts";
import { markdownLines, plainText } from "./host/styledText.ts";
import { THEME } from "./theme.ts";

const cite = (path: string, line = "7") =>
  `:codex-file-citation{path="${path.replaceAll("&", "&amp;").replaceAll('"', "&quot;")}" line_range_start="${line}"}`;

describe("withCodexFileCitations", () => {
  it.each([
    "src/main.ts",
    "a&copy;.txt",
    "/tmp/report%5C.md",
    "notes #2/plan?.md",
    "reports/*draft*_[copy]`<&~~.txt",
    'the "plan" {1}.md',
  ])("cites %s so that the link opens it and reads its name", (path) => {
    const markdown = withCodexFileCitations(`See ${cite(path)}.`);
    expect(fileReferences(markdown)).toEqual([{ path, line: 7 }]);
    expect(markdownLines(markdown, THEME).map(plainText)).toEqual([
      `See ${path.split("/").at(-1)}.`,
    ]);
  });

  it("opens a Windows path", () => {
    const markdown = withCodexFileCitations(cite("C:\\Users\\test\\[draft]\\report.md"));
    expect(fileReferences(markdown)).toEqual([
      { path: "C:/Users/test/[draft]/report.md", line: 7 },
    ]);
  });

  it("names no line for a citation without a usable one", () => {
    expect(withCodexFileCitations(':codex-file-citation{path="a.ts" purpose="output"}')).toBe(
      "[a.ts](<a.ts>)",
    );
    expect(withCodexFileCitations(cite("a.ts", "none"))).toBe("[a.ts](<a.ts>)");
  });

  it("leaves citations in code, and those with no path, as written", () => {
    const written = [
      `Write \`${cite("a.ts")}\` or`,
      "```",
      cite("a.ts"),
      "```",
      ':codex-file-citation{purpose="output"}',
      `x${cite("a.ts")}`,
    ].join("\n");
    expect(withCodexFileCitations(written)).toBe(written);
  });
});
