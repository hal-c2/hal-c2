import { describe, expect, it } from "bun:test";

import { heavyUseAmounts, heavyUseWords } from "./heavyUse.ts";

const GB = 1024 ** 3;

describe("what a thread uses a lot of", () => {
  it("names each heavy resource, memory first, with how much of what there is", () => {
    const use = {
      cpu: { used: 7.52, total: 8 },
      memory: { used: 12.4 * GB, total: 16 * GB },
      processes: { used: 1900, total: 2000 },
    };
    expect(heavyUseWords(use)).toBe("a lot of memory, CPU and processes");
    expect(heavyUseAmounts(use)).toBe("12.4 GB of 16.0 GB, 7.5 of 8 cores, 1900 of 2000 processes");
    expect(heavyUseWords({ cpu: use.cpu })).toBe("a lot of CPU");
  });

  it("says nothing when the MC says nothing", () => {
    expect(heavyUseWords(undefined)).toBeNull();
    expect(heavyUseWords({})).toBeNull();
  });
});
