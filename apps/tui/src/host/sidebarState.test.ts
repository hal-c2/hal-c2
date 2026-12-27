import { describe, expect, it } from "bun:test";

import { fitNames } from "./sidebarState.ts";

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
