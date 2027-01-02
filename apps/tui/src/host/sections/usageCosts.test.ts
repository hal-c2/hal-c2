import type { UsageBucket } from "@hal-c2/contracts";
import { formatUsd } from "@hal-c2/shared/usageFormat";
import { describe, expect, it } from "bun:test";

import { partTexts, splitCost } from "./usageCosts.ts";

const bucket = (costUsd: number, costParts?: object) =>
  ({ costUsd, ...(costParts ? { costParts } : {}) }) as unknown as UsageBucket;
const amounts = (parts: ReadonlyArray<{ label: string; usd: number }>) =>
  Object.fromEntries(parts.map(({ label, usd }) => [label, Number(usd.toFixed(6))]));

describe("the parts of a cost", () => {
  it("are summed over buckets, with what is known only as a total named", () => {
    const split = splitCost([
      bucket(3, { standard: { uncachedInputUsd: 1, outputUsd: 1 }, unsplitUsd: 1 }),
      bucket(2, { ultrafast: { outputUsd: 1.5, cacheCreationUsd: 0.5 } }),
      bucket(4),
    ])!;
    expect(amounts(split.byType)).toEqual({
      Input: 1,
      "Cache writes": 0.5,
      Output: 2.5,
      "Not split": 5,
    });
    expect(amounts(split.bySpeed)).toEqual({ "Standard speed": 2, Ultrafast: 2, "Not split": 5 });
  });

  it("have no speeds while nothing ran faster than standard", () => {
    expect(splitCost([bucket(1, { standard: { outputUsd: 1 } })])!.bySpeed).toEqual([]);
  });

  it("are nothing when no MC split any of it", () => {
    expect(splitCost([bucket(4), bucket(1, { unsplitUsd: 1 }), bucket(0)])).toBeNull();
  });

  it("that are not the cost leave the rest, or all of it, not split", () => {
    const less = splitCost([bucket(3, { standard: { outputUsd: 1 } })])!;
    expect(amounts(less.byType)).toEqual({ Output: 1, "Not split": 2 });
    const more = splitCost([
      bucket(1, { fast: { outputUsd: 5 } }),
      bucket(1, { fast: { outputUsd: 1 } }),
    ])!;
    expect(amounts(more.byType)).toEqual({ Output: 1, "Not split": 1 });
  });

  it("are written so that they add up to the total as it is written", () => {
    // Park and Miller's generator: the same amounts on every run.
    let seed = 7;
    const random = () => (seed = (seed * 48_271) % 2_147_483_647) / 2_147_483_647;
    for (let run = 0; run < 500; run += 1) {
      const parts = Array.from({ length: 1 + Math.floor(random() * 5) }, (_, at) => ({
        label: String(at),
        usd: random() ** 4 * 10 ** Math.floor(random() * 5),
      }));
      const total = parts.reduce((all, { usd }) => all + usd, 0);
      const cents = (text: string) =>
        text === "less than $0.01" ? 0 : Math.round(Number(text.replace(/[$,]/g, "")) * 100);
      const texts = partTexts(total, parts);
      expect(texts.reduce((all, text) => all + cents(text), 0)).toBe(cents(formatUsd(total)));
      texts.forEach((text, at) =>
        expect(Math.abs(cents(text) - parts[at]!.usd * 100)).toBeLessThan(1.000001),
      );
    }
  });
});
