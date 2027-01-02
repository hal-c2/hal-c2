import { describe, expect, it } from "bun:test";

import { fitNames, saidAround } from "./sidebarState.ts";

describe("the words around what a filter found in a message", () => {
  it.each([
    ["short ones whole", "rate limits", "limits", "rate limits"],
    [
      "a match near the start from the start",
      "rate limits are per user and day",
      "rate",
      "rate limits are per…",
    ],
    [
      "a later match with the words before it",
      "we agreed that the rate limits are per user",
      "rate",
      "…that the rate limi…",
    ],
    [
      "a word where the phrase is not whole",
      "users pay per seat, and the limits are high",
      "limits seat",
      "…and the limits are…",
    ],
    [
      "however the match is written",
      "部署 the long way round to John’s service",
      "john's",
      "…round to John’s se…",
    ],
    [
      "from the start when only the MC knows why",
      "nothing here is written like that at all",
      "x",
      "nothing here is wri…",
    ],
    ["wide characters by their cells", "我们先部署再测试然后再部署一次", "一次", "…一次"],
  ])("shows %s", (_, said, query, shown) => {
    expect(saidAround(said, query, 20)).toBe(shown);
    expect(Bun.stringWidth(shown)).toBeLessThanOrEqual(20);
  });
});

describe("fitNames", () => {
  it("names as many projects as fit and counts the rest", () => {
    const names = ["docs", "infra", "shop"];
    expect(fitNames(names, 17)).toBe("docs, infra, shop");
    expect(fitNames(names, 16)).toBe("docs, infra +1");
    expect(fitNames(names, 13)).toBe("docs +2");
    expect(fitNames(["documentation", "shop"], 9)).toBe("docum… +1");
    expect(fitNames(["docs"], 2)).toBe("docs");
  });
});
