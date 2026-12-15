// providers/codex.feature: a shadow home's usage is the configured CODEX_HOME's, as the
// MC reads it (HalC2.Usage); the TUI's Usage page shows what the MC reports.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { openSection, pageText, type SettingsWorld } from "../settingsWorld.ts";
import { pressKey, settle, typeText, useClient } from "../world.ts";
import { PROVIDERS, thread } from "../fakeClient.ts";
import { callsTo, openOnThread, type ComposerWorld } from "./composer.steps.ts";

const NOW_MS = Date.parse("2026-09-23T10:00:00.000Z");
const HOME = "/work/custom-codex";

step(
  "a Codex instance specifies CODEX_HOME and uses a shadow home",
  (ctx: SettingsWorld & ComposerWorld) => {
    ctx.nowMs = NOW_MS;
    const fake = ctx.fake ?? useClient(ctx, { detail: thread(), providers: PROVIDERS });
    // The MC read the turn's session where the instance's CODEX_HOME keeps it.
    fake.settings.on("server.getUsageSummary", (payload) => {
      const input = payload as { sinceDay: string; untilDay: string; timeZone: string };
      return {
        contractVersion: 5,
        readAt: new Date(NOW_MS).toISOString(),
        ...input,
        buckets: [
          {
            day: input.untilDay,
            provider: "codex",
            model: "gpt-6-luna",
            totals: {
              uncachedInputTokens: 1000,
              cachedInputTokens: 500,
              cacheCreationTokens: 0,
              outputTokens: 321,
              reasoningTokens: 0,
            },
            costUsd: 0.5,
            cacheSavingsUsd: 0,
            costSource: "modelPriced",
            records: 1,
            unpricedRecords: 0,
            sessions: 1,
          },
        ],
        sources: [
          {
            fingerprint: { hostId: "local", provider: "codex", resolvedHomePath: HOME },
            status: "ok",
            scannedFiles: 1,
            distinctSessions: 1,
          },
        ],
        pricing: { status: "fresh" },
        scanDurationMs: 3,
      };
    });
  },
);

step("the user runs a turn and checks usage", async (ctx: SettingsWorld & ComposerWorld) => {
  await openOnThread(ctx);
  await typeText(ctx, "hello");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(callsTo(ctx, "sendReply")).toHaveLength(1);
  await openSection(ctx, "usage");
});

step(
  "the session and usage for that turn come from the configured CODEX_HOME",
  (ctx: SettingsWorld) => {
    expect(ctx.fake!.settings.callsTo("server.getUsageSummary")).toHaveLength(1);
    expect(pageText(ctx)).toContain("1.82K tokens · 1.50K in · 321 out");
  },
);
