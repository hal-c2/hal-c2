import { describe, expect, it } from "bun:test";

import { linkifyTimelineUrls } from "./timelineLinks.ts";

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
