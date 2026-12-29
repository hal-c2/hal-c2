import { describe, expect, it } from "bun:test";
import { TextAttributes } from "@opentui/core";

import { THEME } from "../theme.ts";
import { linkifyTimelineUrls } from "../timelineLinks.ts";
import type { MermaidRenderResult } from "@hal-c2/contracts";

import {
  chipFile,
  chunk,
  fileLink,
  inlineMarkdown,
  markdownBlockLines,
  markdownLines,
  mermaidFenceSource,
  plainText,
  sliceChunks,
  styled,
  withLinkLabels,
  wrapChunks,
} from "./styledText.ts";

const render = (markdown: string) => markdownLines(linkifyTimelineUrls(markdown), THEME);
const links = (markdown: string) =>
  render(markdown).flatMap((line) =>
    line.chunks.filter((part) => part.link).map((part) => [part.text, part.link!.url]),
  );

describe("markdownLines", () => {
  it("drops the markup and keeps one blank line between blocks", () => {
    const lines = render("# Title\n\n\n\nSome **bold** text\n\n- one\n2. two\n\n---\n> quoted");
    expect(lines.map(plainText)).toEqual([
      "Title",
      "",
      "Some bold text",
      "",
      "- one",
      "2. two",
      "",
      "─".repeat(24),
      "│ quoted",
    ]);
    const bold = lines[2]!.chunks.find((part) => part.text === "bold")!;
    expect((bold.attributes ?? 0) & TextAttributes.BOLD).toBe(TextAttributes.BOLD);
  });

  it("keeps a fenced block verbatim in the code colour", () => {
    const lines = render("```ts\nconst a = **b**; // https://example.com\n```");
    expect(lines.map(plainText)).toEqual(["const a = **b**; // https://example.com"]);
    expect(lines[0]!.chunks).toHaveLength(1);
    expect(lines[0]!.chunks[0]!.fg).toEqual(THEME.warning);
  });

  it("reads a line that starts with inline triple-backtick code as prose", () => {
    const lines = render("```npm ci``` installs it.\n\n**Two.**");
    expect(lines.map(plainText)).toEqual(["npm ci installs it.", "", "Two."]);
  });

  it("keeps list markers as written, bold in the accent colour", () => {
    const [star, number] = render("* star\n10. ten");
    expect([star, number].map((line) => plainText(line!))).toEqual(["* star", "10. ten"]);
    const marker = number!.chunks.find((part) => part.text === "10.")!;
    expect(marker.fg).toEqual(THEME.accent);
    expect((marker.attributes ?? 0) & TextAttributes.BOLD).toBe(TextAttributes.BOLD);
  });

  it("sets a fenced block off from the text around it", () => {
    expect(render("before\n```\ncode\n```\nafter").map(plainText)).toEqual([
      "before",
      "",
      "code",
      "",
      "after",
    ]);
  });

  it("boxes a pipe table across the width with its header in the accent colour", () => {
    const lines = markdownLines("| A | B |\n|---|---|\n| 1 | 2 |", THEME, 11);
    expect(lines.map(plainText)).toEqual([
      "┌────┬────┐",
      "│A   │B   │",
      "├────┼────┤",
      "│1   │2   │",
      "└────┴────┘",
    ]);
    expect(lines[1]!.chunks.find((part) => part.text === "A")!.fg).toEqual(THEME.accent);
  });

  it("boxes a pipe table inside a quote behind the quote's bar", () => {
    const lines = markdownLines("> Rates\n> | A | B |\n> |---|---|\n> | 1 | 2 |", THEME, 13);
    expect(lines.map(plainText)).toEqual([
      "│ Rates",
      "│ ┌────┬────┐",
      "│ │A   │B   │",
      "│ ├────┼────┤",
      "│ │1   │2   │",
      "│ └────┴────┘",
    ]);
  });

  it("keeps the quote's bar unbroken when the quote goes on after its table", () => {
    const lines = markdownLines("> | A | B |\n> |---|---|\n> | 1 | 2 |\n> Total", THEME, 13);
    expect(lines.map(plainText)).toEqual([
      "│ ┌────┬────┐",
      "│ │A   │B   │",
      "│ ├────┼────┤",
      "│ │1   │2   │",
      "│ └────┴────┘",
      "│ Total",
    ]);
  });

  it("aligns each column as its divider says and draws the cells' inline Markdown", () => {
    const lines = markdownLines(
      "| L | C | R |\n|:--|:-:|--:|\n| **a** | `b` | a \\| b |",
      THEME,
      22,
    );
    expect(lines.map(plainText)).toEqual([
      "┌──────┬──────┬──────┐",
      "│L     │  C   │     R│",
      "├──────┼──────┼──────┤",
      "│a     │  b   │ a | b│",
      "└──────┴──────┴──────┘",
    ]);
    const bold = lines[3]!.chunks.find((part) => part.text === "a")!;
    expect((bold.attributes ?? 0) & TextAttributes.BOLD).toBe(TextAttributes.BOLD);
    expect(lines[3]!.chunks.find((part) => part.text === "b")!.fg).toEqual(THEME.warning);
  });

  it("links bare URLs without their trailing punctuation", () => {
    expect(links("See https://example.com/docs.")).toEqual([
      ["https://example.com/docs", "https://example.com/docs"],
    ]);
    expect(links("[the docs](https://example.com/a) and <https://example.com/b>")).toEqual([
      ["the docs", "https://example.com/a"],
      ["https://example.com/b", "https://example.com/b"],
    ]);
  });

  it("never links inside inline code", () => {
    expect(links("Run `curl https://example.com/api` now")).toEqual([]);
  });
});

describe("blocks inside other blocks", () => {
  const drawn = (markdown: string, width = 40) => markdownBlockLines(markdown, THEME, width);
  const texts = (markdown: string, width?: number) =>
    drawn(markdown, width).map((line) => plainText(line.text));

  it("takes the quote's bar and the list's indent out of the code", () => {
    const quoted = drawn("> See:\n> ```ts\n> a  \n>\n> b\n> ```\n> done");
    expect(quoted.map((line) => [plainText(line.text), line.code?.source])).toEqual([
      ["│ See:", undefined],
      ["│ a  ", "a  \n\nb"],
      ["│ ", "a  \n\nb"],
      ["│ b", "a  \n\nb"],
      ["│ done", undefined],
    ]);
    const nested = drawn("- one\n  - two\n    ```sh\n    ls\n      -a\n    ```\n- three");
    expect(nested.flatMap((line) => line.code?.source ?? [])).toEqual(["ls\n  -a", "ls\n  -a"]);
    expect(plainText(nested.at(-1)!.text)).toBe("- three");
  });

  it("ends a quoted code block with its quote", () => {
    expect(texts("> ```\n> a\nafter")).toEqual(["│ a", "", "after"]);
  });

  it.each([
    ["a reply", "", ""],
    ["a quote", "> ", "> "],
    ["a list item", "1. Run:\n   ", "   "],
    ["a nested list item", "- one\n  - two\n    ", "    "],
    ["a list item in a quote", "> - one\n>   ", ">   "],
  ])("keeps a deeper fence inside the code of %s", (_place, first, rest) => {
    const code = [
      "def f():",
      '    """',
      "    ```",
      "    f()",
      "    ```",
      '    """',
      "    return 1",
    ];
    const markdown = `${first}\`\`\`python\n${code.map((line) => rest + line).join("\n")}\n${rest}\`\`\`\n\nAfter it.`;
    const lines = drawn(markdown, 60);
    const blocks = lines.filter((line) => line.code);
    expect(blocks.map((line) => line.code!.source)).toEqual(code.map(() => code.join("\n")));
    expect(blocks[0]!.code).toMatchObject({ index: 0, closed: true });
    expect(plainText(lines.at(-1)!.text)).toBe("After it.");
    expect(lines.at(-1)!.code).toBeUndefined();
  });

  it("starts a code block on its list item's own line", () => {
    const address = "https://example.com";
    const lines = drawn(
      linkifyTimelineUrls(`1. \`\`\`sh\n   curl ${address}\n   \`\`\`\n2. See ${address}`),
    );
    expect(lines.map((line) => [plainText(line.text), line.code?.source])).toEqual([
      ["1.", undefined],
      [`   curl ${address}`, `curl ${address}`],
      ["", undefined],
      [`2. See ${address}`, undefined],
    ]);
  });

  it("closes a fence that is as deep as the one that opened it", () => {
    for (const markdown of [
      "- one\n      ```\n      a\n      ```\nafter",
      "- one\n\t```\n\ta\n\t```\nafter",
      "```\na\n   ```\nafter",
    ]) {
      const lines = drawn(markdown);
      expect(lines.flatMap((line) => line.code?.source ?? [])).toEqual(["a"]);
      expect(plainText(lines.at(-1)!.text)).toBe("after");
    }
  });

  it.each([
    ["a quote", "> See:\n> ", "> "],
    ["a list item two levels down", "- one\n  - two\n    ", "    "],
    ["a list item in a quote", "> - one\n>   - two\n>     ", ">     "],
  ])("leaves addresses and brackets in the code of %s as they are", (_place, first, rest) => {
    const code = ["curl https://example.com", "open www.example.com", "echo [x] *a*"];
    const markdown = `${first}\`\`\`sh\n${code.map((line) => rest + line).join("\n")}\n${rest}\`\`\`\n\nSee [x] at https://example.com\n\n[x]: https://x.example`;
    const lines = drawn(linkifyTimelineUrls(markdown), 60);
    const blocks = lines.filter((line) => line.code);
    expect(blocks[0]!.code!.source).toBe(code.join("\n"));
    expect(
      blocks.map((line) =>
        plainText(line.text)
          .trimStart()
          .replace(/^│ +/, ""),
      ),
    ).toEqual(code);
    expect(lines.at(-1)!.text.chunks.flatMap((part) => part.link?.url ?? [])).toEqual([
      "https://x.example",
      "https://example.com",
    ]);
  });

  it("breaks a table cell between the characters of a script without spaces", () => {
    const rows = texts("| 名前 | b |\n|---|---|\n| 線性代數考試線性代數考試 | word |", 24);
    expect(rows.every((row) => Bun.stringWidth(row) <= 24)).toBe(true);
    expect(rows.join("").match(/[線性代數考試]/gu)).toHaveLength(12);
    expect(rows.some((row) => row.includes("word"))).toBe(true);
  });
});

describe("Mermaid blocks", () => {
  const FLOW = "flowchart LR\n  Cart --> Paid";
  const DRAWN = "┌──────┐     ┌──────┐\n│ Cart │────►│ Paid │\n└──────┘     └──────┘";
  const diagrams = (answers: Record<string, MermaidRenderResult>) => {
    const asked: string[] = [];
    return {
      asked,
      get: (source: string) => {
        asked.push(source);
        return answers[source];
      },
    };
  };
  const shown = (markdown: string, answers: Record<string, MermaidRenderResult>, width = 80) =>
    markdownLines(markdown, THEME, width, diagrams(answers)).map(plainText);

  it("draws a closed block as the MC drew it, named by its type", () => {
    const lines = markdownBlockLines(
      `Before\n\n\`\`\`mermaid\n${FLOW}\n\`\`\``,
      THEME,
      80,
      undefined,
      diagrams({ [FLOW]: { status: "drawn", kind: "flowchart", text: `${DRAWN}\n` } }),
    );
    expect(lines.map((line) => plainText(line.text))).toEqual([
      "Before",
      "",
      "◇ flowchart diagram",
      ...DRAWN.split("\n"),
    ]);
    expect(lines.slice(2).every((line) => line.code?.source === FLOW)).toBe(true);
    expect(lines[2]!.diagram).toEqual({ index: 0, title: true, drawable: true });
  });

  it("does not ask while the block is still being written", () => {
    const writing = diagrams({});
    const lines = markdownLines("```mermaid\nflowchart LR\n  Cart -->", THEME, 80, writing);
    expect(lines.map(plainText)).toEqual(["flowchart LR", "  Cart -->"]);
    expect(writing.asked).toEqual([]);
  });

  it("says it is drawing until the MC answers", () => {
    expect(shown(`\`\`\`mermaid\n${FLOW}\n\`\`\``, {})).toEqual([
      "◇ flowchart diagram · drawing…",
      "flowchart LR",
      "  Cart --> Paid",
    ]);
  });

  it("shows the source under where the mistake is", () => {
    const broken = "flowchart LR\n  A[Cart --> B";
    expect(
      shown(`\`\`\`mermaid\n${broken}\n\`\`\``, {
        [broken]: {
          status: "invalid",
          kind: "flowchart",
          reason: "expected EOI",
          line: 2,
          column: 4,
        },
      }),
    ).toEqual([
      "◇ flowchart diagram",
      "Line 2, column 4: expected EOI",
      "flowchart LR",
      "  A[Cart --> B",
    ]);
  });

  it("shows the source of a type with no text drawing, with the MC's reason", () => {
    const gantt = "gantt\n  title Launch";
    expect(
      shown(`~~~mermaid\n${gantt}\n~~~`, {
        [gantt]: {
          status: "unsupported",
          kind: "gantt",
          reason: "gantt diagrams have no text drawing yet.",
        },
      }),
    ).toEqual([
      "◇ gantt diagram",
      "gantt diagrams have no text drawing yet.",
      "gantt",
      "  title Launch",
    ]);
  });

  it("shows the source of a drawing too wide for the pane", () => {
    const lines = shown(
      `\`\`\`mermaid\n${FLOW}\n\`\`\``,
      { [FLOW]: { status: "drawn", kind: "flowchart", text: DRAWN } },
      12,
    );
    expect(lines).toEqual([
      "◇ flowchart diagram",
      "Drawn 21",
      "columns",
      "wide, wider",
      "than the 12",
      "here: its",
      "source",
      "instead.",
      "flowchart LR",
      "  Cart --> Paid",
    ]);
  });

  it("switches a drawn diagram to its source and back", () => {
    const answers = { [FLOW]: { status: "drawn", kind: "flowchart", text: DRAWN } } as const;
    const markdown = `\`\`\`mermaid\n${FLOW}\n\`\`\``;
    const lines = (source: boolean) =>
      markdownLines(markdown, THEME, 80, {
        get: (text) => answers[text as typeof FLOW],
        showSource: () => source,
      }).map(plainText);
    expect(lines(true)).toEqual([
      "◇ flowchart diagram · source",
      "flowchart LR",
      "  Cart --> Paid",
    ]);
    expect(lines(false)[1]).toBe(DRAWN.split("\n")[0]);
  });

  it("leaves a mermaid block as code where diagrams are not drawn", () => {
    expect(markdownLines(`\`\`\`mermaid\n${FLOW}\n\`\`\``, THEME).map(plainText)).toEqual(
      FLOW.split("\n"),
    );
  });

  it("finds the source of text that is one Mermaid block", () => {
    expect(mermaidFenceSource(`\`\`\`mermaid\n${FLOW}\n\`\`\`\n`)).toBe(FLOW);
    expect(mermaidFenceSource(`\`\`\`\` mermaid\n${FLOW}\n\`\`\`\``)).toBe(FLOW);
    expect(mermaidFenceSource(`\`\`\`ts\n${FLOW}\n\`\`\``)).toBeNull();
    expect(mermaidFenceSource(`\`\`\`mermaid\n${FLOW}`)).toBeNull();
    expect(mermaidFenceSource(`\`\`\`mermaid\n${FLOW}\n\`\`\`\nafter`)).toBeNull();
  });
});

describe("inlineMarkdown", () => {
  const spans = (text: string) =>
    inlineMarkdown(text, THEME).map((part) => [part.text, part.attributes ?? 0, part.link?.url]);

  it("draws GitHub's struck text, underscored italic, link titles and www addresses", () => {
    expect(
      spans('~~gone~~ _so_ [a](https://example.com "Title") www.example.com/a, snake_case_name'),
    ).toEqual([
      ["gone", TextAttributes.STRIKETHROUGH, undefined],
      [" ", 0, undefined],
      ["so", TextAttributes.ITALIC, undefined],
      [" ", 0, undefined],
      ["a", TextAttributes.UNDERLINE, "https://example.com"],
      [" ", 0, undefined],
      ["www.example.com/a", TextAttributes.UNDERLINE, "http://www.example.com/a"],
      [", snake_case_name", 0, undefined],
    ]);
  });

  it("keeps the underscores of a file's name, in a path or as a mention's label", () => {
    const literal = ["pkg/__init__.py", "__init__.py", "@src/__test__.tsx", "a/__tests__/b.ts"];
    for (const text of [...literal, "mcp__a__b"])
      expect(spans(text)).toEqual([[text, 0, undefined]]);
    expect(spans("[__tests__](src/__tests__)").map(([text]) => text)).toEqual(["__tests__"]);
    expect(spans("So __bold__. And __this__")).toEqual([
      ["So ", 0, undefined],
      ["bold", TextAttributes.BOLD, undefined],
      [". And ", 0, undefined],
      ["this", TextAttributes.BOLD, undefined],
    ]);
  });

  it("shows character references as their characters, but not in code", () => {
    expect(spans("Tom &amp; Jerry &copy; 2026 &#8212; ok")).toEqual([
      ["Tom & Jerry © 2026 — ok", 0, undefined],
    ]);
    expect(spans("`&amp;` &unknown;")).toEqual([
      ["&amp;", 0, undefined],
      [" &unknown;", 0, undefined],
    ]);
  });

  it("reads a backslash as an escape outside Windows paths and as itself inside one", () => {
    expect(
      spans(String.raw`A \*literal\* star`)
        .map(([text]) => text)
        .join(""),
    ).toBe("A *literal* star");
    expect(
      spans(String.raw`Open C:\a\_b and C:\Users\me`)
        .map(([text]) => text)
        .join(""),
    ).toBe(String.raw`Open C:\a\_b and C:\Users\me`);
  });

  it("keeps a Windows path whose first separator precedes punctuation, and a UNC path", () => {
    const plain = (text: string) =>
      spans(text)
        .map(([part]) => part)
        .join("");
    expect(plain(String.raw`Open C:\_b now`)).toBe(String.raw`Open C:\_b now`);
    expect(plain(String.raw`Open \\server\share\_b now`)).toBe(
      String.raw`Open \\server\share\_b now`,
    );
    expect(plain(String.raw`\*x\*`)).toBe("*x*");
  });

  it("leaves inherited property names as written instead of decoding them as entities", () => {
    expect(spans("&constructor; &toString; &amp;")).toEqual([
      ["&constructor; &toString; &", 0, undefined],
    ]);
  });

  it("links the web, mail and paths, but no other scheme and no network path", () => {
    const linked = (url: string) =>
      inlineMarkdown(`[x](${url})`, THEME).some((part) => part.link || chipFile(part));
    for (const url of ["https://a.dev", "mailto:dev@a.dev", "src/cart.ts", "/etc/hosts"])
      expect(linked(url)).toBe(true);
    for (const url of [
      "javascript:alert(1)",
      "file:///etc/hosts",
      "smb://host/share",
      "//host/share/notes.md",
      String.raw`\\host\share\notes.md`,
      String.raw`/\host\share`,
      String.raw`\/host/share`,
      "d:alert(1)",
      String.raw`\/\/host/share`,
      "&#47;/host/share",
      "foo&#27;bar",
      "https://a.dev/&#7;x",
      "src/&#x9b;31m",
      "foo&#10;",
      "&#9;https://a.dev/",
      "https://a.dev/&#13;",
    ])
      expect(linked(url)).toBe(false);
  });

  const chipsOf = (markdown: string) =>
    Object.fromEntries(
      inlineMarkdown(markdown, THEME).flatMap((part) => {
        const file = chipFile(part);
        return file ? [[part.text, file.path]] : [];
      }),
    );

  it("makes a chip of a link to a file, and of nothing else", () => {
    const file = (destination: string) => {
      const named = fileLink(destination);
      return named && `${named.path}:${named.line}`;
    };
    expect(file("./notes/plan.md")).toBe("notes/plan.md:null");
    expect(file("src/cart.ts#L42-L50")).toBe("src/cart.ts:42");
    expect(file("cart.ts:12:3")).toBe("cart.ts:12");
    expect(file("notes/README.md#install")).toBe("notes/README.md:null");
    expect(file("app/(shop)/a%23b.ts")).toBe("app/(shop)/a#b.ts:null");
    expect(file("node_modules/@scope/pkg/index.ts")).toBe("node_modules/@scope/pkg/index.ts:null");
    expect(file("http.ts:42-64")).toBe("http.ts:42");
    // Windows' separators, but not Markdown's escapes nor a full path's.
    expect(file(String.raw`src\app\main.ts:3`)).toBe("src/app/main.ts:3");
    expect(file(String.raw`my\_file.ts`)).toBe("my_file.ts:null");
    expect(file(String.raw`C:\work\a.ts`)).toBe(String.raw`C:\work\a.ts:null`);
    for (const other of [
      "https://a.dev/x.md",
      "https://a.dev:80",
      "mailto:me@a.dev",
      "me@example.com",
      "www.example.com",
      "hal-c2://thread/local/t1.a",
      "javascript:a.ts",
      "//host/a.md",
      "%2F/host/a.md",
      "#install",
      "docs/",
      "docs",
    ])
      expect(file(other)).toBeNull();
    expect(chipsOf("[[id].tsx](a/[id].tsx) [y](b.dev/)")).toEqual({ "[id].tsx": "a/[id].tsx" });
  });

  it("makes a chip of an image that is a file of the MC's machine", () => {
    expect(chipsOf("![x](a.png) ![](<C:/Users/ana/a b%231.png>)")).toEqual({
      x: "a.png",
      "a b#1.png": "C:/Users/ana/a b#1.png",
    });
    // The one address on a share is an image's; a link to one is no link, nor is a bare path there.
    expect(chipsOf("![](<file://host/share/fox.png>)")).toEqual({
      "fox.png": String.raw`\\host\share\fox.png`,
    });
    // A name's line break draws no second line.
    expect(Object.keys(chipsOf("![](a%0Ab.png)"))).toEqual(["a b.png"]);
    for (const other of [
      "[a](file://host/share/fox.png)",
      "![a](//host/share/fox.png)",
      "![a](file://host/share/%1b%5D8.png)",
      "![a](file:///share/fox.png)",
      "![a](https://example.com/fox.png)",
      "![a](data:image/png;base64,AAAA.png)",
    ])
      expect(chipsOf(other)).toEqual({});
  });

  it("makes a chip of inline code that cites a file's line, and of no other code", () => {
    const chip = (code: string) => {
      const [part] = inlineMarkdown(`\`${code}\``, THEME);
      const file = chipFile(part!);
      return file && `${part!.text} ${file.path}:${file.line}`;
    };
    expect(chip("src/app.ts:12")).toBe("src/app.ts:12 src/app.ts:12");
    expect(chip("src/http.ts:42-64")).toBe("http.ts L42–64 src/http.ts:42");
    expect(chip("http.ts#L42-L64")).toBe("http.ts L42–64 http.ts:42");
    expect(chip("./bin/run:12")).toBe("./bin/run:12 bin/run:12");
    expect(chip("docs/README:12")).toBe("docs/README:12 docs/README:12");
    for (const other of [
      "src/app.ts",
      "I/W217:220",
      "bin/run:12",
      "localhost:3000",
      "example.com:443",
      "www.example.org:80",
      "me@example.co:22",
      "http://a.dev:80",
      "a.ts:1 b.ts:2",
      "1.5:2",
      "//host/a.ts:3",
    ])
      expect(chip(other)).toBeNull();
    // A link's label opens what the link names, whatever it cites.
    const [label] = inlineMarkdown("[`src/app.ts:12`](https://a.dev)", THEME);
    expect(chipFile(label!)).toBeNull();
  });

  it("keeps a Windows destination's backslashes and decodes its character references once", () => {
    const linkOf = (text: string) =>
      inlineMarkdown(text, THEME).flatMap((part) => part.link?.url ?? chipFile(part)?.path ?? []);
    expect(linkOf(String.raw`![shot](C:\Users\me\.t3\shot.png)`)).toEqual([
      String.raw`C:\Users\me\.t3\shot.png`,
    ]);
    expect(linkOf(String.raw`[x](<C:\R&amp;D folder\.t3\shot.png>)`)).toEqual([
      String.raw`C:\R&D folder\.t3\shot.png`,
    ]);
    expect(linkOf(String.raw`[x](<C:\R&amp;amp;D\a.png>)`)).toEqual([String.raw`C:\R&amp;D\a.png`]);
    expect(linkOf("[x](C:/work/a.ts)")).toEqual(["C:/work/a.ts"]);
    // An escaped & cannot start a reference (CommonMark: `\&copy;` stays `&copy;`).
    expect(linkOf(String.raw`[x](a\&amp;b)`)).toEqual(["a&amp;b"]);
    expect(linkOf(String.raw`[x](/f\&ouml;\&auml;)`)).toEqual(["/f&ouml;&auml;"]);
    expect(linkOf(String.raw`[x](<C:\R\&amp;D\a.png>)`)).toEqual([String.raw`C:\R\&amp;D\a.png`]);
    // Elsewhere a backslash escapes punctuation, as Markdown reads it.
    expect(linkOf(String.raw`[x](src/a\_b.ts)`)).toEqual(["src/a_b.ts"]);
  });

  it("opens only the author's URL over a label that is itself an address", () => {
    const linkOf = (text: string) =>
      inlineMarkdown(text, THEME)
        .filter((part) => part.link)
        .map((part) => [part.text, part.link!.url]);
    expect(linkOf("[www.example.com/docs](https://docs.example.com/x)")).toEqual([
      ["www.example.com/docs", "https://docs.example.com/x"],
    ]);
    const split = inlineMarkdown("[see <https://a.dev>](https://b.dev)", THEME);
    expect(split.map((part) => part.text).join("")).toBe("see <https://a.dev>");
    expect(split.every((part) => part.link?.url === "https://b.dev")).toBe(true);
    const styled = inlineMarkdown(String.raw`[**a\_b** &amp; _c_](https://b.dev)`, THEME);
    expect(styled.map((part) => part.text).join("")).toBe("a_b & c");
    expect(styled.every((part) => part.link?.url === "https://b.dev")).toBe(true);
    expect(styled.some((part) => ((part.attributes ?? 0) & TextAttributes.BOLD) !== 0)).toBe(true);
  });

  it("reads escapes and entities inside styled spans and link labels", () => {
    const plain = (text: string) =>
      spans(text)
        .map(([part]) => part)
        .join("");
    expect(plain(String.raw`**snake\_case**`)).toBe("snake_case");
    expect(
      spans(String.raw`**snake\_case**`).every(
        ([, attributes]) => attributes === TextAttributes.BOLD,
      ),
    ).toBe(true);
    expect(plain("**Tom &amp; Jerry**")).toBe("Tom & Jerry");
    expect(plain(String.raw`*a\_b* ~~c\_d~~ [e\_f](https://example.com)`)).toBe("a_b c_d e_f");
    expect(
      spans(String.raw`*a\_b*`).every(([, attributes]) => attributes === TextAttributes.ITALIC),
    ).toBe(true);
    expect(
      spans(String.raw`~~c\_d~~`).every(
        ([, attributes]) => attributes === TextAttributes.STRIKETHROUGH,
      ),
    ).toBe(true);
    const label = spans(String.raw`[e\_f](https://example.com)`);
    expect(label.every(([, , url]) => url === "https://example.com")).toBe(true);
  });

  it("keeps a balanced paren in a www address and leaves an unbalanced one out", () => {
    expect(spans("see www.example.com/a_(b) ok (www.example.com/c).")).toEqual([
      ["see ", 0, undefined],
      ["www.example.com/a_(b)", TextAttributes.UNDERLINE, "http://www.example.com/a_(b)"],
      [" ok (", 0, undefined],
      ["www.example.com/c", TextAttributes.UNDERLINE, "http://www.example.com/c"],
      [").", 0, undefined],
    ]);
  });
});

describe("wrapChunks", () => {
  it("breaks styled text at spaces as wrapWords does, keeping each style", () => {
    const lines = wrapChunks(
      [chunk("one two "), chunk("three four", { bold: true }), chunk("\nfive")],
      8,
    );
    expect(lines.map((parts) => parts.map((part) => part.text))).toEqual([
      ["one two"],
      ["three"],
      ["four"],
      ["five"],
    ]);
    expect(lines[1]![0]!.attributes).toBe(TextAttributes.BOLD);
  });

  it("joins a word's styles on one line and cuts a word wider than a line", () => {
    const lines = wrapChunks([chunk("ab"), chunk("cd", { italic: true }), chunk("efghijk ok")], 8);
    expect(lines.map((parts) => parts.map((part) => part.text))).toEqual([
      ["ab", "cd", "efgh"],
      ["ijk ok"],
    ]);
  });
});

describe("sliceChunks", () => {
  it("keeps the cells from a column on, across styled parts", () => {
    const text = styled(chunk("abcd", { fg: THEME.accent }), chunk("efgh"));
    expect(plainText(sliceChunks(text, 2, 4))).toBe("cdef");
    expect(plainText(sliceChunks(text, 6, 10))).toBe("gh");
    expect(plainText(sliceChunks(text, 20, 4))).toBe("");
  });
});

describe("what a reply's blocks say", () => {
  const blocks = (markdown: string, typed = false) =>
    markdownBlockLines(
      linkifyTimelineUrls(markdown),
      THEME,
      20,
      false,
      undefined,
      undefined,
      typed,
    ).map((line) => plainText(line.text));

  it("numbers an agent's list as Markdown does, and leaves a person's as they typed it", () => {
    expect(blocks("1. a\n1. b\n1. c")).toEqual(["1. a", "2. b", "3. c"]);
    expect(blocks("3. a\n5. b", true)).toEqual(["3. a", "5. b"]);
  });

  it("draws a fold open under its summary, and leaves the tags in code and in what is typed", () => {
    const fold = "<details>\n<summary>More</summary>\n\nInside\n\n</details>\nAfter";
    expect(blocks(fold)).toEqual(["▾ More", "", "Inside", "", "After"]);
    expect(blocks("<details><summary>More</summary>\nInside\n</details>")).toContain("▾ More");
    expect(blocks(`\`\`\`\n${fold}\n\`\`\``)).toEqual(fold.split("\n"));
    expect(blocks(fold, true)[0]).toBe("<details>");
  });

  it("quotes Claude's insight up to its lower bar, and one still being written to its end", () => {
    const bar = "─".repeat(12);
    const open = `Before\n\`★ Insight ${bar}\`\nOne\n\nTwo`;
    const shown = ["Before", "", "│ Insight", "│ One", "│", "│ Two"];
    expect(blocks(open).map((row) => row.trimEnd())).toEqual(shown);
    expect(blocks(`${open}\n\`${bar}\`\nAfter`).map((row) => row.trimEnd())).toEqual([
      ...shown,
      "",
      "After",
    ]);
  });

  it("draws code without a language in the text's own colour, and other code in code's", () => {
    const colour = (fence: string) =>
      markdownBlockLines(`\`\`\`${fence}\nx\n\`\`\``, THEME, 20)[0]!.text.chunks[0]!.fg;
    for (const fence of ["", "text", "txt", "plain", "plaintext"])
      expect(colour(fence)).toBe(THEME.text);
    expect(colour("ts")).toBe(THEME.warning);
  });

  it("takes one space from each end of inline code, unless it is all spaces", () => {
    const code = (markdown: string) => plainText(markdownLines(markdown, THEME)[0]!);
    expect(code("a `` `b` `` c")).toBe("a `b` c");
    expect(code("a `  b  ` c")).toBe("a  b  c");
    expect(code("a ` b` c")).toBe("a  b c");
    expect(code("a `  ` c")).toBe("a    c");
  });

  it("keeps the paragraphs it has drawn, until a colour changes", () => {
    const palette = { ...THEME };
    const first = () => markdownBlockLines("One **bold** line.\n\nMore", palette, 20)[0]!.text;
    const drawn = first();
    expect(first()).toBe(drawn);
    palette.accent = THEME.error;
    expect(first()).not.toBe(drawn);
  });

  it("draws a paragraph that names a model by the name the model has now", () => {
    const shown = (name: string) =>
      withLinkLabels(
        () => name,
        () => plainText(markdownBlockLines("Ask model:codex/gpt-5.5 again", THEME, 60)[0]!.text),
      );
    expect(shown("GPT-5.5")).toBe("Ask GPT-5.5 again");
    expect(shown("GPT-5.5 Pro")).toBe("Ask GPT-5.5 Pro again");
  });
});

describe("links to files of one name", () => {
  const labels = (markdown: string) => plainText(render(markdown)[0]!);

  it("shows as much of each folder path as tells them apart", () => {
    expect(labels("[a.ts](x/lib/a.ts) [a.ts](y/lib/a.ts) [b.ts](y/lib/b.ts)")).toMatch(
      /x\/lib\/a\.ts .*y\/lib\/a\.ts \S*\s?b\.ts$/,
    );
    expect(labels("[[id].ts](x/[id].ts) [\\[id\\].ts](y/[id].ts)")).toMatch(
      /x\/\[id\]\.ts .*y\/\[id\]\.ts$/,
    );
  });

  it("leaves one file linked twice, and a label of the agent's own, as they are", () => {
    expect(labels("[a.ts](x/a.ts) [a.ts](x/a.ts)")).not.toContain("x/");
    expect(labels("[first](x/a.ts) [second](y/a.ts)")).toMatch(/first .*second$/);
  });
});

describe("an address before Arabic punctuation", () => {
  it("ends before the mark, in bold text too", () => {
    for (const mark of ["،", "؛", "؟", "۔"]) {
      expect(links(`See https://example.com/a${mark} then`)).toEqual([
        ["https://example.com/a", "https://example.com/a"],
      ]);
      expect(links(`**See https://example.com/a${mark}**`)).toEqual([
        ["https://example.com/a", "https://example.com/a"],
      ]);
      expect(links(`See www.example.com/a${mark}`)[0]![0]).toBe("www.example.com/a");
    }
  });
});
