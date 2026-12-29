// settings/usage.feature and providers/usage.feature: what a cost is made of, how models and
// providers are ranked, and the accounts and colours of limits.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { expectColour, textWithin } from "../design.ts";
import {
  chooseRow,
  fixture,
  linkMachine,
  mc,
  openSection,
  pageText,
  paneWords,
  type SettingsWorld,
} from "../settingsWorld.ts";
import { pressKey, resize, settle, typeText, type World } from "../world.ts";
import { THEME } from "../../../src/theme.ts";
import { composer } from "./composer.steps.ts";
import { bucket, countsUsage, type LimitsWorld, openThreadOn } from "./rest-usage.steps.ts";

const NOW_MS = Date.parse("2026-09-23T10:00:00.000Z");
const iso = (ms: number) => new Date(ms).toISOString();
const words = (ctx: SettingsWorld) => pageText(ctx).replace(/\s+/g, " ");

// --- What a cost is made of ------------------------------------------------------------------

step(
  "Claude ran at standard and Fast speed, Codex at standard, and {string} does not split its costs",
  (ctx: SettingsWorld, label: string) => {
    fixture(ctx);
    ctx.nowMs = NOW_MS;
    const older = linkMachine(ctx, label).id;
    mc(ctx).on("server.getUsageSummary", (payload, environmentId) => {
      const input = payload as { untilDay: string };
      const used = (provider: string, model: string, costUsd: number, costParts?: object) => ({
        ...bucket(provider, model, input.untilDay, [1000, 500, 200], costUsd),
        ...(costParts ? { costParts } : {}),
      });
      return {
        contractVersion: 6,
        readAt: iso(NOW_MS),
        ...input,
        buckets:
          environmentId === older
            ? [used("grok", "grok-code", 2.225)]
            : [
                // Thirds of a cent: each amount rounded alone would not add up.
                used("claude", "opus", 4.44, {
                  standard: { uncachedInputUsd: 1.114, cachedInputUsd: 0.114, outputUsd: 1.112 },
                  fast: { uncachedInputUsd: 0.8, outputUsd: 1 },
                  unsplitUsd: 0.3,
                }),
                used("codex", "gpt-5", 1.01, {
                  standard: { cacheCreationUsd: 0.004, outputUsd: 1.006 },
                }),
              ],
        sources: [],
        pricing: { status: "fresh", source: "litellm", fetchedAt: iso(NOW_MS), knownModels: 3 },
        scanDurationMs: 12,
      };
    });
  },
);

/** The amounts under a "Cost by …" heading by label, in cents, and the total the heading names. */
function costBlock(ctx: SettingsWorld, by: string) {
  const lines = pageText(ctx)
    .split("\n")
    .map((line) => line.trim());
  const at = lines.findIndex((line) => line.startsWith(`Cost by ${by} · `));
  if (at < 0) return null;
  const cents = (text: string) =>
    text.includes("less than $0.01")
      ? 0
      : Math.round(
          Number(/\$([\d.]+)/.exec(text.split("·").find((p) => p.includes("$"))!)![1]) * 100,
        );
  const end = lines.findIndex((line, index) => index > at && line === "");
  const rows = lines.slice(at + 1, end < 0 ? undefined : end).filter((line) => /\$/.test(line));
  return {
    total: cents(lines[at]!),
    parts: Object.fromEntries(rows.map((row) => [row.split(/ (?:less|\$)/)[0]!, cents(row)])),
  };
}

const sum = (parts: Record<string, number>) => Object.values(parts).reduce((all, c) => all + c, 0);

step(
  "cost is split by token type, and by speed when Fast or Ultrafast was used",
  async (ctx: SettingsWorld) => {
    expect(words(ctx)).toContain("Total $7.68 estimated");
    expect(Object.keys(costBlock(ctx, "token type")!.parts)).toEqual([
      "Input",
      "Cached input",
      "Cache writes",
      "Output",
      "Not split",
    ]);
    expect(Object.keys(costBlock(ctx, "speed")!.parts)).toEqual([
      "Standard speed",
      "Fast",
      "Not split",
    ]);
    expect(costBlock(ctx, "speed")!.parts.Fast).toBe(180);
    await resize(ctx, 120, 60);
    const screen = await paneWords(ctx);
    expect(screen).toContain("Cost by token type · $7.68");
    expect(screen).toContain("Cost by speed · $7.68");
    // Without Claude nothing ran faster than standard.
    await chooseRow(ctx, "Claude");
    expect(costBlock(ctx, "speed")).toBeNull();
    expect(costBlock(ctx, "token type")!.total).toBe(324);
    await chooseRow(ctx, "Claude");
    // A model's own page has its own.
    await chooseRow(ctx, "opus");
    expect(costBlock(ctx, "token type")).toMatchObject({ total: 444, parts: { "Not split": 30 } });
    expect(words(ctx)).not.toContain("is not counted");
    await pressKey(ctx, "Esc");
  },
);

step(
  "what is only known as a total is named as not split, and the parts add up to the total",
  async (ctx: SettingsWorld) => {
    for (const by of ["token type", "speed"]) {
      const { total, parts } = costBlock(ctx, by)!;
      expect(total).toBe(768);
      expect(sum(parts)).toBe(total);
    }
    // Claude's own and the older MC's whole cost.
    expect([252, 253]).toContain(costBlock(ctx, "speed")!.parts["Not split"]!);
    expect(words(ctx)).toContain("· known only as a total");
    // An MC that splits nothing: the page as it was.
    await chooseRow(ctx, "Claude");
    await chooseRow(ctx, "Codex");
    expect(words(ctx)).toContain("Total $2.23 estimated");
    expect(words(ctx)).not.toContain("Cost by");
    await chooseRow(ctx, "grok-code");
    expect(words(ctx)).toContain("The cost of each token type and speed is not counted.");
  },
);

// --- Ranked by the metric --------------------------------------------------------------------

const show = async (ctx: SettingsWorld, metric: "cost" | "tokens") => {
  const wanted = `Show ${metric === "cost" ? "estimated cost" : "tokens"}`;
  if (!words(ctx).includes(wanted)) await chooseRow(ctx, "Show");
  expect(words(ctx)).toContain(wanted);
};

const listedModels = (ctx: SettingsWorld) =>
  pageText(ctx)
    .split("\n")
    .map((line) => line.trim().replace(/\s+/g, " "))
    .filter((line) => /^(orbit|drift|mystery)-/.test(line));

step("the Usage page shows model shares", async (ctx: SettingsWorld) => {
  countsUsage(ctx, (day) => [
    bucket("claude", "orbit-1", day, [90_000, 0, 10_000], 9),
    bucket("claude", "drift-9", day, [290_000, 0, 10_000], 1),
    {
      ...bucket("claude", "mystery-3", day, [590_000, 0, 10_000], 0),
      unpricedRecords: 10,
      unpricedTokens: 600_000,
    },
  ]);
  await openSection(ctx, "usage");
  await settle(ctx);
  expect(listedModels(ctx)).toEqual([
    "orbit-1 100K tokens · $9.00 (90.0%) · $90.00/1M",
    "drift-9 300K tokens · $1.00 (10.0%) · $3.33/1M",
    "mystery-3 600K tokens · no known price",
  ]);
});

step("the user switches the metric from cost to tokens", (ctx: SettingsWorld) =>
  show(ctx, "tokens"),
);

step("each model's share and the order of the list are by tokens", async (ctx: SettingsWorld) => {
  expect(listedModels(ctx).slice(1)).toEqual([
    "drift-9 300K tokens (30.0%) · $1.00 · $3.33/1M",
    "orbit-1 100K tokens (10.0%) · $9.00 · $90.00/1M",
  ]);
  const screen = await paneWords(ctx);
  expect(screen.indexOf("drift-9")).toBeLessThan(screen.indexOf("orbit-1"));
});

step("a model with an unknown price shows its real token share", async (ctx: SettingsWorld) => {
  const row = "mystery-3 600K tokens (60.0%) · no known price";
  expect(listedModels(ctx)[0]).toBe(row);
  expect(await paneWords(ctx)).toContain(row);
});

step(
  "the usage shows Claude at $15 and 1M tokens and Codex at $5 and 2M tokens",
  async (ctx: SettingsWorld) => {
    countsUsage(ctx, (day) => {
      const before = iso(Date.parse(day) - 86_400_000).slice(0, 10);
      return [
        bucket("codex", "gpt-5", before, [500_000, 0, 0], 4),
        bucket("codex", "gpt-5", day, [1_400_000, 0, 100_000], 1),
        bucket("claude", "opus", day, [900_000, 0, 100_000], 15),
      ];
    });
    await openSection(ctx, "usage");
    await settle(ctx);
  },
);

/** Whether Claude's summary comes before Codex's: their headings, with their shares. */
const claudeFirst = (ctx: SettingsWorld) => {
  const [claude, codex] = ["Claude", "Codex"].map((name) =>
    pageText(ctx).search(new RegExp(`^${name} · [\\d.]+% of`, "m")),
  );
  expect(Math.min(claude!, codex!)).toBeGreaterThanOrEqual(0);
  return claude! < codex!;
};

step("the user views it by cost", (ctx: SettingsWorld) => show(ctx, "cost"));
step("Claude's summary comes before Codex's", (ctx: SettingsWorld) => {
  expect(claudeFirst(ctx)).toBe(true);
});
step("by tokens Codex's summary comes before Claude's", async (ctx: SettingsWorld) => {
  await show(ctx, "tokens");
  expect(claudeFirst(ctx)).toBe(false);
});

step(
  "the chart and the per-day table keep each provider in the same place",
  async (ctx: SettingsWorld) => {
    const eachDay = async (metric: "cost" | "tokens") => {
      await show(ctx, metric);
      await chooseRow(ctx, "Each day");
      const text = await paneWords(ctx);
      await pressKey(ctx, "Esc");
      return text;
    };
    const byTokens = await eachDay("tokens");
    expect(byTokens).toContain("······▆ Claude · most 1M tokens ·····▃█ Codex · most 1.50M tokens");
    expect(byTokens).toContain("2026-09-23 Claude 1M tokens · Codex 1.50M tokens");
    expect(byTokens).toContain("2026-09-22 Claude 0 tokens · Codex 500K tokens");
    const byCost = await eachDay("cost");
    expect(byCost).toContain("······█ Claude · most $15.00 ·····▃▁ Codex · most $4.00");
    expect(byCost).toContain("2026-09-23 Claude $15.00 · Codex $1.00");
    expect(byCost).toContain("2026-09-22 Claude $0.00 · Codex $4.00");
  },
);

// --- Accounts in limits ----------------------------------------------------------------------

const limits = (usedPercent: number) => ({
  checkedAt: iso(NOW_MS),
  windows: [
    {
      id: "five_hour",
      kind: "session",
      label: "5-hour",
      usedPercent,
      resetsAt: iso(NOW_MS + 2 * 3_600_000),
      windowDurationMins: 300,
    },
  ],
});

const account = (driver: string, displayName: string, usedPercent: number, extra: object = {}) => ({
  instanceId: `${driver}_${displayName.toLowerCase()}`,
  driver,
  displayName,
  enabled: true,
  installed: true,
  status: "ready",
  auth: { status: "authenticated", type: "chatgpt", email: `${displayName}@example.com` },
  models: [{ slug: "opus", name: "Opus", isCustom: false, capabilities: null }],
  slashCommands: [],
  usageLimits: limits(usedPercent),
  ...extra,
});

function setAccounts(ctx: LimitsWorld, providers: object[]) {
  ctx.nowMs = NOW_MS;
  ctx.limitProviders = providers;
}

step(
  "two Codex instances {string} and {string} connected with ChatGPT on {string}",
  (ctx: SettingsWorld, first: string, second: string, label: string) => {
    fixture(ctx).local.label = label;
    ctx.nowMs = NOW_MS;
    mc(ctx).usageLimits = {
      providers: [
        account("codex", first, 20),
        account("codex", second, 60),
        // Neither is a ChatGPT account the limits cover.
        account("codex", "Key", 0, { auth: { status: "authenticated", type: "apiKey" } }),
        account("codex", "Broken", 0, {
          usageLimits: { ...limits(0), unavailable: { reason: "probeFailed" } },
        }),
      ] as never,
      sources: [],
    };
  },
);

step(
  "the ChatGPT usage card lists {string} and {string}",
  async (ctx: SettingsWorld, first: string, second: string) => {
    expect(pageText(ctx)).toContain(`ChatGPT accounts: ${first}, ${second}\n`);
    expect(await paneWords(ctx)).toContain(`ChatGPT accounts: ${first}, ${second}`);
  },
);

const BLUE = "#2563eb";

step("two Claude accounts, one with a blue accent and one with no accent", (ctx: LimitsWorld) => {
  const providers = [
    account("claudeAgent", "Work", 60, { accentColor: BLUE }),
    account("claudeAgent", "Home", 30),
  ];
  setAccounts(ctx, providers);
  mc(ctx).usageLimits = { providers: providers as never, sources: [] };
});

step(
  "a Claude account with a blue accent that has {int}% of its 5-hour allowance left",
  (ctx: LimitsWorld, left: number) =>
    setAccounts(ctx, [account("claudeAgent", "Work", 100 - left, { accentColor: BLUE })]),
);

step("the user views the limits shown above the composer", async (ctx: LimitsWorld) => {
  const [first] = ctx.limitProviders as Array<{ instanceId: string }>;
  // The thread's client is its own: it reads the accounts as it opens.
  delete ctx.fake;
  await openThreadOn(ctx, first!.instanceId, "opus");
  await typeText(ctx, "/usage-limits");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(composer(ctx).limitLines.length).toBeGreaterThan(0);
  // An account's email is not shown there.
  expect(composer(ctx).limitLines.join("\n")).not.toContain("@");
});

/** The red, green and blue `text` is drawn in, wherever it is on the screen. */
async function drawnIn(ctx: World, text: string) {
  await resize(ctx, 120, 60);
  const { span } = await textWithin(ctx, { x: 0, y: 0, width: 120, height: 60 }, text);
  const [r, g, b] = span.fg.toInts();
  return { r: r!, g: g!, b: b!, fg: span.fg };
}

/** The account's limit where the scenario shows it: its line on the page, or its part of the row. */
const limitText = (ctx: World, name: string, left: number) =>
  composer(ctx).limitLines.length > 0 ? `5-hour ${left}% left` : `${name} · ${left}% left`;

step("the blue account's limits are drawn in blue", async (ctx: World) => {
  const { r, g, b } = await drawnIn(ctx, limitText(ctx, "Work", 40));
  expect(b).toBeGreaterThan(Math.max(r, g) + 60);
});

step("the other account's limits are drawn in Claude's colour", async (ctx: World) => {
  // Orange, in a tone that reads on black and on white alike.
  const { r, g, b } = await drawnIn(ctx, limitText(ctx, "Home", 70));
  expect(r).toBeGreaterThan(g + 50);
  expect(g).toBeGreaterThan(b);
});

step("that limit is drawn in the warning colour, not blue", async (ctx: World) => {
  const row = "5-hour: 10% left · nearly spent";
  expect(composer(ctx).limitLines).toEqual([`Work ${row} · resets in 2h 0m`]);
  expectColour((await drawnIn(ctx, row)).fg, THEME.warning);
});
