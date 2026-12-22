import { describe, expect, test } from "bun:test";

import { readIdleCompaction } from "./idleCompaction.ts";

describe("readIdleCompaction", () => {
  test("the choice wins over the on/off switch it replaced", () => {
    expect(readIdleCompaction({ idleCompaction: "off", compactIdleThreads: true })).toBe("off");
  });

  test("a document with only the old switch reads as one of the three choices", () => {
    expect(readIdleCompaction({ compactIdleThreads: true })).toBe("beforeCacheExpires");
    expect(readIdleCompaction({ compactIdleThreads: false })).toBe("onReturn");
  });

  test("a missing or unknown choice reads as When you return", () => {
    expect(readIdleCompaction({})).toBe("onReturn");
    expect(readIdleCompaction({ idleCompaction: "sometimes" })).toBe("onReturn");
  });
});
