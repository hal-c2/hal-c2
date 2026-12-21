import type { UsageSummary } from "@hal-c2/contracts";
import { describe, expect, it } from "bun:test";

import * as NodeFS from "node:fs";
import * as NodePath from "node:path";

import {
  DEFAULT_USAGE_VIEW,
  fileUsageView,
  parseUsageView,
  USAGE_VIEW_FILE,
} from "../usageViewSetting.ts";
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

describe("the remembered usage view", () => {
  it("keeps a choice the page offers and falls back to a week of cost for anything else", () => {
    expect(parseUsageView({ metric: "tokens", days: 90 })).toEqual({ metric: "tokens", days: 90 });
    expect(parseUsageView({ metric: "limits", days: 3 })).toEqual(DEFAULT_USAGE_VIEW);
    expect(parseUsageView(null)).toEqual(DEFAULT_USAGE_VIEW);
  });

  it("is read back from its file, and a missing file is the default", () => {
    const dir = NodeFS.mkdtempSync(NodePath.join(process.env.TMPDIR ?? ".", "usage-view-"));
    try {
      const store = fileUsageView(NodePath.join(dir, "nested", USAGE_VIEW_FILE));
      expect(store.load()).toEqual(DEFAULT_USAGE_VIEW);
      store.save({ metric: "tokens", days: 1 });
      expect(store.load()).toEqual({ metric: "tokens", days: 1 });
    } finally {
      NodeFS.rmSync(dir, { recursive: true, force: true });
    }
  });
});
