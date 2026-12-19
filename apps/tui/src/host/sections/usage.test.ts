import type { UsageSummary } from "@hal-c2/contracts";
import { describe, expect, it } from "bun:test";

import { usageByProvider } from "./usage.ts";

// Only the fields usageByProvider reads.
const bucket = (provider: string, outputTokens: number, costUsd: number, records = 1) => ({
  provider,
  costUsd,
  records,
  unpricedRecords: 0,
  totals: { uncachedInputTokens: 10, cachedInputTokens: 0, cacheCreationTokens: 0, outputTokens },
});
const source = (provider: string, label?: string, countsInTotals?: boolean) => ({
  fingerprint: { provider },
  ...(label === undefined ? {} : { label }),
  ...(countsInTotals === undefined ? {} : { countsInTotals }),
});
const summary = (sources: object[], buckets: object[]) =>
  ({ sources, buckets }) as unknown as UsageSummary;

describe("usage per provider", () => {
  it("lists a plugin source that counts among the agents, by cost and under its label", () => {
    const totals = usageByProvider(
      summary(
        [source("codex"), source("gateway", "Gateway")],
        [bucket("codex", 5, 1), bucket("gateway", 7, 3, 4)],
      ),
    );
    expect(totals.map((t) => [t.label, t.inTotals, t.requests])).toEqual([
      ["Gateway", true, 4],
      ["Codex", true, 1],
    ]);
  });

  it("puts a plugin source the agents already count after them, however costly", () => {
    const totals = usageByProvider(
      summary(
        [source("cliproxyapi", "CLIProxyAPI", false), source("codex")],
        [bucket("cliproxyapi", 9, 30, 4), bucket("codex", 5, 1)],
      ),
    );
    expect(totals.map((t) => [t.label, t.inTotals])).toEqual([
      ["Codex", true],
      ["CLIProxyAPI", false],
    ]);
  });
});
