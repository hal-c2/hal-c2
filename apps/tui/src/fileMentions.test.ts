import { describe, expect, it } from "bun:test";

import { fileLink, withFileLinks, withoutFileLinks } from "./fileMentions.ts";

describe("withFileLinks", () => {
  it("writes a mention as a link named by the file, whatever its path holds", () => {
    for (const [path, link] of [
      ["src/cart.ts", "[cart.ts](src/cart.ts)"],
      ["app/[id]/page.tsx", "[page.tsx](app/%5Bid%5D/page.tsx)"],
      ["app/(shop)/my page.tsx", "[my page.tsx](app/%28shop%29/my%20page.tsx)"],
      ["routes/[id].$tab.tsx", "[\\[id\\].$tab.tsx](routes/%5Bid%5D.$tab.tsx)"],
      ["pkg/__init__.py", "[\\_\\_init\\_\\_.py](pkg/__init__.py)"],
      ["snake_case.py", "[snake_case.py](snake_case.py)"],
    ] as const) {
      expect(withFileLinks(`see @${path}`, [path])).toBe(`see ${link}`);
    }
  });

  it("links only what was picked, where the whole path stands", () => {
    const picked = ["src/a", "src/a.ts"];
    expect(withFileLinks("@src/a.ts, @src/a. @src/a.tsx x@src/a @src/b", picked)).toBe(
      "[a.ts](src/a.ts), [a](src/a). @src/a.tsx x@src/a @src/b",
    );
    expect(withFileLinks("@src/a.ts")).toBe("@src/a.ts");
  });
});

describe("withoutFileLinks", () => {
  it("gives back what was typed, with the files it names", () => {
    const paths = ["app/[id]/page.tsx", "pkg/__init__.py", "my notes.md"];
    const typed = `compare ${paths.map((path) => `@${path}`).join(" and ")}.`;
    expect(withoutFileLinks(withFileLinks(typed, paths))).toEqual({
      text: typed,
      references: paths,
    });
  });

  it("leaves other links, and one whose mention would not read back, as they were sent", () => {
    for (const text of [
      "[docs](https://example.com/a.ts)",
      "[the cart](src/cart.ts)",
      "[a.ts](/etc/a.ts)",
      `${fileLink("src/a")}-old`,
    ]) {
      expect(withoutFileLinks(text)).toEqual({ text, references: [] });
    }
  });
});
