import { describe, expect, it } from "bun:test";

import { linkifyTimelineUrls, withReferenceLinks } from "./timelineLinks.ts";

describe("timeline URL links", () => {
  it("Given bare HTTP links, when preparing timeline markdown, then it uses explicit autolinks and trims prose punctuation", () => {
    expect(
      linkifyTimelineUrls("Open https://example.com/docs?q=one, then http://localhost:5173."),
    ).toBe("Open <https://example.com/docs?q=one>, then <http://localhost:5173>.");
  });

  it("Given Chinese or Japanese punctuation after an address, then the address ends there", () => {
    expect(linkifyTimelineUrls("https://example.com。_next_、https://example.com/人々（〇）")).toBe(
      "<https://example.com>。_next_、<https://example.com/人々>（〇）",
    );
    expect(linkifyTimelineUrls("https://example.com/〇")).toBe("<https://example.com/〇>");
  });

  it("Given existing Markdown links and autolinks, then their syntax is preserved", () => {
    const markdown =
      "[docs](https://example.com/docs) · [https://label.example](https://target.example) · [https://reference.example][docs] · <https://already.example>";
    expect(linkifyTimelineUrls(markdown)).toBe(markdown);
  });

  it("Given URLs inside code, then only prose URLs become links", () => {
    const markdown = [
      "Visit https://example.com.",
      "",
      "`https://inline.example`",
      "",
      "```text",
      "https://fenced.example",
      "```",
      "",
      "    https://indented.example",
    ].join("\n");

    expect(linkifyTimelineUrls(markdown)).toBe(
      [
        "Visit <https://example.com>.",
        "",
        "`https://inline.example`",
        "",
        "```text",
        "https://fenced.example",
        "```",
        "",
        "    https://indented.example",
      ].join("\n"),
    );
  });

  it("Given URLs in the code of a quote or a list item, then only the prose around it is linked", () => {
    const address = "https://example.com";
    for (const [first, rest] of [
      ["> ", "> "],
      ["- a\n  - b\n    ", "    "],
      ["- a\n  ", "  "],
    ]) {
      const code = `${first}\`\`\`sh\n${rest}curl ${address}\n${rest}    \`\`\`\n${rest}curl ${address}\n${rest}\`\`\``;
      expect(linkifyTimelineUrls(`${code}\n\nSee ${address}`)).toBe(`${code}\n\nSee <${address}>`);
    }
    // The quote's end is its code's too.
    expect(linkifyTimelineUrls(`> \`\`\`\n> a\nSee ${address}`)).toBe(
      `> \`\`\`\n> a\nSee <${address}>`,
    );
  });

  it("Given a line that starts with inline triple-backtick code, then links after it still work", () => {
    expect(linkifyTimelineUrls("```npm ci``` installs it.\n\nSee https://example.com")).toBe(
      "```npm ci``` installs it.\n\nSee <https://example.com>",
    );
  });

  it("Given a bold or italic address, then the emphasis stays outside its link", () => {
    expect(
      linkifyTimelineUrls("Read **https://example.com/a** or *see https://example.com/b*."),
    ).toBe("Read **<https://example.com/a>** or *see <https://example.com/b>*.");
  });

  it("Given an address that ends in a star, then the star stays in its link", () => {
    expect(
      linkifyTimelineUrls("* **Allow** `*` on https://example.com/* and https://example.com/?q=a*"),
    ).toBe("* **Allow** `*` on <https://example.com/*> and <https://example.com/?q=a*>");
    expect(linkifyTimelineUrls("**see https://example.com/***")).toBe(
      "**see <https://example.com/*>**",
    );
  });

  it("Given an oversized message, then it is left untouched instead of scanning it twice", () => {
    const markdown = `${"a".repeat(256 * 1024)} https://example.com`;
    expect(linkifyTimelineUrls(markdown)).toBe(markdown);
  });
});

describe("reference links", () => {
  it("writes out each kind of reference, and leaves the used definition out", () => {
    expect(
      withReferenceLinks(
        'See [the docs][Docs  Site], [docs site][] and ![logo].\n\n[docs site]: https://x.dev/a "Docs"\n[Logo]: <my logo.png>',
      ),
    ).toBe(
      "See [the docs](<https://x.dev/a>), [docs site](<https://x.dev/a>) and ![logo](<my logo.png>).\n",
    );
  });

  it("takes the first definition of a label, wherever it is", () => {
    const fold = "<details>\n<summary>A</summary>\n\n";
    for (const [reply, drawn] of [
      [`[d]\n\n${fold}[d]: a.ts\n\n</details>`, `[d](<a.ts>)\n\n${fold}\n</details>`],
      [`${fold}[d]\n\n</details>\n[d]: a.ts`, `${fold}[d](<a.ts>)\n\n</details>`],
      ["[d]\n\n> [d]: a.ts", "[d](<a.ts>)\n"],
      ["[d]\n\n[d]: a.ts\n[D]: b.ts", "[d](<a.ts>)\n"],
      ["[c][a\\]b]\n\n[a\\]b]: C:\\work\\.t3\\a.json", "[c](<C:\\work\\.t3\\a.json>)\n"],
    ] as const)
      expect(withReferenceLinks(reply)).toBe(drawn);
  });

  it("leaves what only looks like a reference or a definition as written", () => {
    for (const text of [
      // Nothing uses it, so it may be a sentence.
      "[bug]: login.ts",
      // The second line of a paragraph defines nothing.
      "See [d].\nand\n[d]: a.ts",
      "`[d]`\n\n[d]: a.ts",
      "```\n[d]\n```\n\n[d]: a.ts",
      "[d]\n\n```\n[d]: a.ts\n```",
      "[d](b.ts)\n\n[d]: a.ts",
      "Noted.[^1]\n\n[^1]: a.ts",
      "[d]\n\n[d]: remember this one",
    ])
      expect(withReferenceLinks(text)).toBe(text);
  });
});
