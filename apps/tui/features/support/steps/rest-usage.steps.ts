// providers/usage-limits.feature and providers/usage.feature: "/usage-limits" answered
// above the prompt from what the MC knows, and the Usage page's totals per provider.
import { expect } from "bun:test";
import { DEFAULT_SERVER_SETTINGS, type OrchestrationThread } from "@hal-c2/contracts";

import type { TuiSelectState } from "../../../src/host/composerState.ts";
import { plural } from "../../../src/host/sections/shared.ts";
import { step } from "../../steps.ts";
import { objectRows } from "../design.ts";
import { PROVIDERS, thread } from "../fakeClient.ts";
import {
  chooseRow,
  openSection,
  pageText,
  paneWords,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";
import {
  findObject,
  geometry,
  pressKey,
  settle,
  typeText,
  useClient,
  type World,
} from "../world.ts";
import { callsTo, composer, openOnThread, type ComposerWorld } from "./composer.steps.ts";

const NOW_MS = Date.parse("2026-09-23T10:00:00.000Z");
const iso = (ms: number) => new Date(ms).toISOString();
const select = (ctx: World) => ctx.host!.state.get("select") as TuiSelectState;

// --- Subscription limits --------------------------------------------------------------------

const limits = (session: number, weekly: number) => ({
  checkedAt: iso(NOW_MS),
  windows: [
    {
      id: "primary",
      kind: "session",
      label: "5-hour",
      usedPercent: session,
      resetsAt: iso(NOW_MS + 2 * 3_600_000),
      windowDurationMins: 300,
    },
    {
      id: "secondary",
      kind: "weekly",
      label: "Weekly",
      usedPercent: weekly,
      resetsAt: iso(NOW_MS + 3 * 86_400_000),
      windowDurationMins: 10_080,
    },
  ],
});

const signedIn = (index: number, email: string, usage: unknown) => ({
  ...PROVIDERS[index]!,
  installed: true,
  status: "ready",
  auth: { status: "authenticated", email },
  slashCommands: [],
  usageLimits: usage,
});

/** Antigravity reports no limits; it has a command of its own. */
const ANTIGRAVITY = {
  instanceId: "antigravity",
  driver: "antigravity",
  displayName: "Antigravity",
  enabled: true,
  installed: true,
  status: "ready",
  auth: { status: "authenticated" },
  models: [{ slug: "gemini-pro", name: "Gemini Pro", isCustom: false, capabilities: null }],
  slashCommands: [{ name: "memory", description: "Show what the agent remembers" }],
};

export interface LimitsWorld extends ComposerWorld {
  limitProviders?: unknown[];
}

step(
  "a connected environment with Codex and Claude signed in with subscriptions",
  (ctx: LimitsWorld) => {
    ctx.nowMs = NOW_MS;
    ctx.limitProviders = [
      signedIn(0, "sam@example.com", limits(40, 10)),
      signedIn(1, "sam@example.com", limits(5, 20)),
      ANTIGRAVITY,
    ];
  },
);

/** Open the client on a thread of `instanceId`, with the MC's providers as the Background set them. */
export async function openThreadOn(ctx: LimitsWorld, instanceId: string, model: string) {
  const providers = ctx.limitProviders as never;
  await openOnThread(
    ctx,
    { ...thread(), modelSelection: { instanceId, model } } as unknown as OrchestrationThread,
    {
      providers,
      getServerConfig: async () =>
        ({ settings: DEFAULT_SERVER_SETTINGS, providers, usageLimitSources: [] }) as never,
    },
  );
  // What following the limits delivers: the same accounts, as the MC's config stream has them.
  ctx.fake!.settings.usageLimits = { providers, sources: [] };
  expect(composer(ctx).selectedModel).toBe(model);
}

step("a Codex thread", (ctx: LimitsWorld) => openThreadOn(ctx, "codex", "gpt-5"));
step("an Antigravity thread", (ctx: LimitsWorld) => openThreadOn(ctx, "antigravity", "gemini-pro"));

const LIMIT_ROWS = [
  "Codex 5-hour: 60% left · resets in 2h 0m",
  "Codex Weekly: 90% left · resets in 3d 0h",
];

step(
  "Codex's windows are shown above the composer without running the agent",
  async (ctx: World) => {
    expect(composer(ctx).limitLines).toEqual(LIMIT_ROWS);
    expect(geometry(findObject(ctx, "composerLimits")).visible).toBe(true);
    const rows = (await objectRows(ctx, "composerLimits")).map((row) => row.trim());
    expect(rows).toEqual(LIMIT_ROWS);
    // Above the prompt, which is clear again; only Codex's accounts, not Claude's.
    expect(composer(ctx).text).toBe("");
    expect(rows.join("\n")).not.toContain("Claude");
    // Answered by the client: nothing went to the agent.
    expect(callsTo(ctx, "sendReply")).toEqual([]);
    expect(composer(ctx).isRunning).toBe(false);
    expect(ctx.fake!.settings.usageLimitWatchers()).toBe(1);
  },
);

step("they close when the user sends the next message", async (ctx: World) => {
  await typeText(ctx, "Carry on with the tax line");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(callsTo(ctx, "sendReply").map((call) => call.args[1])).toEqual([
    "Carry on with the tax line",
  ]);
  expect(composer(ctx).limitLines).toEqual([]);
  expect(geometry(findObject(ctx, "composerLimits")).visible).toBe(false);
  expect(ctx.fake!.settings.usageLimitWatchers()).toBe(0);
});

step("the user opens the composer's command menu", async (ctx: World) => {
  await typeText(ctx, "/");
  await settle(ctx);
  // The provider's own commands are there, so the menu opens.
  expect(select(ctx)).toMatchObject({ open: true, title: "commands" });
  expect(select(ctx).options.map((option) => option.label)).toContain("/memory");
});

// --- Usage totals -----------------------------------------------------------------------------

export const bucket = (
  provider: string,
  model: string,
  day: string,
  tokens: [input: number, cached: number, output: number],
  costUsd: number,
) => ({
  day,
  provider,
  model,
  totals: {
    uncachedInputTokens: tokens[0],
    cachedInputTokens: tokens[1],
    cacheCreationTokens: 0,
    outputTokens: tokens[2],
    reasoningTokens: 0,
  },
  costUsd,
  cacheSavingsUsd: 0,
  costSource: "modelPriced",
  records: 10,
  unpricedRecords: 0,
  sessions: 2,
});

step("a connected environment with Codex, Claude and Grok history", (ctx: SettingsWorld) => {
  ctx.nowMs = NOW_MS;
  const fake = ctx.fake ?? useClient(ctx);
  fake.settings.on("server.getUsageSummary", (payload) => {
    const input = payload as { sinceDay: string; untilDay: string; timeZone: string };
    return {
      contractVersion: 6,
      readAt: iso(NOW_MS),
      ...input,
      buckets: [
        bucket("codex", "gpt-5", input.untilDay, [900_000, 300_000, 50_000], 4.2),
        bucket("codex", "gpt-5-codex", input.sinceDay, [200_000, 0, 50_000], 1.3),
        bucket("claude", "claude-opus", input.untilDay, [2_000_000, 500_000, 100_000], 31.75),
        bucket("grok", "grok-code", input.untilDay, [10_000, 0, 2_500], 0.04),
      ],
      sources: [],
      pricing: { status: "fresh", source: "litellm", fetchedAt: iso(NOW_MS), knownModels: 3 },
      scanDurationMs: 12,
    };
  });
});

step("the user opens Usage in the TUI", async (ctx: SettingsWorld) => {
  await openSection(ctx, "usage");
});

// A usage-source plugin's requests, which Codex's transcripts already count.
// The proxy answering beside Codex: its requests counted apart from the totals, and
// what each account it pools used as the MC sums them, most tokens first.
function proxySummary(
  ctx: SettingsWorld,
  requests: number,
  accounts: { account: string; requests: number; totalTokens: number; costUsd: number }[],
) {
  ctx.nowMs = NOW_MS;
  const fake = ctx.fake ?? useClient(ctx);
  fake.settings.on("server.getUsageSummary", (payload) => {
    const input = payload as { sinceDay: string; untilDay: string; timeZone: string };
    const source = (provider: string, home: string) => ({
      fingerprint: { hostId: "h", provider, resolvedHomePath: home, volumeId: "" },
      status: "ok",
      scannedFiles: 1,
      skippedFiles: 0,
      malformedRecords: 0,
      distinctSessions: 1,
      message: null,
    });
    return {
      contractVersion: 6,
      readAt: iso(NOW_MS),
      ...input,
      buckets: [
        bucket("codex", "gpt-5", input.untilDay, [900_000, 300_000, 50_000], 4.2),
        {
          ...bucket("cliproxyapi", "gpt-5", input.untilDay, [900_000, 0, 50_000], 3.1),
          records: requests,
        },
      ],
      sources: [
        source("codex", "/home/a/.codex"),
        {
          ...source("cliproxyapi", "/data/plugins/cliproxyapi"),
          label: "CLIProxyAPI",
          countsInTotals: false,
          accounts: accounts.toSorted((a, b) => b.totalTokens - a.totalTokens),
        },
      ],
      pricing: { status: "fresh", source: "litellm", fetchedAt: iso(NOW_MS), knownModels: 3 },
      scanDurationMs: 12,
    };
  });
}

step(
  "a connected environment whose CLIProxyAPI handed out {int} requests",
  (ctx: SettingsWorld, requests: number) => proxySummary(ctx, requests, []),
);

step(
  "a connected environment whose CLIProxyAPI pooled these accounts:",
  (ctx: SettingsWorld, table: string[][]) => {
    const accounts = table.slice(1).map(([account, requests, tokens, cost]) => ({
      account: account!,
      requests: Number(requests),
      totalTokens: Number(tokens),
      costUsd: Number(cost),
    }));
    proxySummary(
      ctx,
      accounts.reduce((sum, a) => sum + a.requests, 0),
      accounts,
    );
  },
);

step("the user opens Usage", async (ctx: SettingsWorld) => {
  await openSection(ctx, "usage");
});

step(
  "the proxy's {int} requests show beside the totals, not in them",
  (ctx: SettingsWorld, requests: number) => {
    const text = pageText(ctx);
    expect(text).toContain("CLIProxyAPI (not in total)");
    expect(text).toContain(`${requests} requests`);
    // Codex first, the proxy after it though it cost less; the total is Codex's alone.
    expect(text.indexOf("\nCodex")).toBeLessThan(text.indexOf("\nCLIProxyAPI (not in total)"));
    expect(text).toContain("Total $4.20 estimated");
  },
);

step(
  "the proxy's accounts show under it, the most used first:",
  async (ctx: SettingsWorld, table: string[][]) => {
    const text = pageText(ctx);
    const lines = text.split("\n").filter((line) => line.includes("@example.com"));
    expect(lines).toEqual(
      table
        .slice(1)
        .map(([account, requests]) =>
          expect.stringContaining(`${account} · ${plural(Number(requests), "request")}`),
        ),
    );
    // Under the proxy's heading, after the totals they are not part of.
    expect(text.indexOf("CLIProxyAPI (not in total)")).toBeLessThan(text.indexOf(lines[0]!));
    expect(text).toContain("Total $4.20 estimated");
    expect(await paneWords(ctx)).toContain(table[1]![0]!);
  },
);

step("tokens and estimated cost per provider are shown", async (ctx: SettingsWorld) => {
  // One read, of the last seven days in the user's own time zone.
  const [call] = ctx.fake!.settings.callsTo("server.getUsageSummary");
  const asked = call!.payload as { sinceDay: string; untilDay: string; timeZone: string };
  expect(asked.timeZone).toBe(Intl.DateTimeFormat().resolvedOptions().timeZone);
  expect(Date.parse(asked.untilDay) - Date.parse(asked.sinceDay)).toBe(6 * 86_400_000);
  const text = pageText(ctx);
  // The costliest provider first; a provider's models are added up.
  expect(text.indexOf("Claude")).toBeLessThan(text.indexOf("Codex"));
  expect(text.indexOf("Codex")).toBeLessThan(text.indexOf("Grok"));
  expect(text).toContain("2.60M tokens · 2.50M in · 100K out");
  expect(text).toContain("$31.75 estimated");
  expect(text).toContain("1.50M tokens · 1.40M in · 100K out");
  expect(text).toContain("$5.50 estimated");
  expect(text).toContain("12.5K tokens · 10K in · 2.50K out");
  expect(text).toContain("$0.04 estimated");
  expect(text).toContain("Total $37.29 estimated");
  const pane = await paneWords(ctx);
  expect(pane).toContain("Claude");
  expect(pane).toContain("$31.75 estimated");
  expect(pane).toContain("Total $37.29 estimated");
});

// --- What the MC counted of each model -----------------------------------------------------------
// providers/usage.feature: the buckets as usage_steps.exs finds them.

/** A bucket as an MC that counts the tokens without a price sends it. */
type Counted = ReturnType<typeof bucket> & { unpricedTokens?: number };
type ModelRule = { provider?: string; model: string };
interface ModelFilter {
  include?: ModelRule[];
  exclude?: ModelRule[];
}

interface CountedWorld extends SettingsWorld {
  /** The environment's own `usageModelFilter` setting. */
  modelFilter?: ModelFilter;
}

/**
 * An MC that counted `counted`, kept to the models its filter, or the request's own, names.
 * It read them from `homes`; `saved` is what it answers with first, while it reads them again.
 */
export function countsUsage(
  ctx: CountedWorld,
  counted: (day: string) => ReadonlyArray<Counted>,
  {
    homes = [],
    saved,
  }: {
    homes?: ReadonlyArray<readonly [provider: string, home: string]>;
    saved?: (day: string) => ReadonlyArray<Counted>;
  } = {},
): void {
  ctx.nowMs = NOW_MS;
  const fake = ctx.fake ?? useClient(ctx);
  fake.settings.on("server.getUsageSummary", (payload) => {
    const { modelFilter, provisional, ...input } = payload as {
      untilDay: string;
      modelFilter?: ModelFilter;
      provisional?: boolean;
    };
    const filter = modelFilter ?? ctx.modelFilter;
    const names = (rules: ModelRule[], { provider, model }: Counted) =>
      rules.some((rule) => rule.model === model && (rule.provider ?? provider) === provider);
    const refreshing = provisional === true && saved !== undefined;
    return {
      contractVersion: 6,
      readAt: iso(NOW_MS),
      ...input,
      buckets: (refreshing ? saved : counted)(input.untilDay).filter(
        (each) =>
          (!filter?.include || names(filter.include, each)) && !names(filter?.exclude ?? [], each),
      ),
      sources: homes.map(([provider, home]) => ({
        fingerprint: { hostId: "h", provider, resolvedHomePath: home, volumeId: "" },
        status: "ok",
        scannedFiles: 1,
        skippedFiles: 0,
        malformedRecords: 0,
        distinctSessions: 1,
        message: null,
        refreshing,
      })),
      pricing: { status: "fresh", source: "litellm", fetchedAt: iso(NOW_MS), knownModels: 3 },
      scanDurationMs: 12,
      ...(filter ? { modelFilter: filter } : {}),
    };
  });
}

step(
  "a model has a small priced turn of 100 tokens and a large unpriced turn of 9,900 tokens",
  (ctx: SettingsWorld) =>
    countsUsage(ctx, (day) => [
      {
        ...bucket("claude", "claude-mystery-9", day, [960, 8000, 1040], 0.0005),
        records: 2,
        unpricedRecords: 1,
        unpricedTokens: 9900,
      },
    ]),
);

/** What the page says of its only model, on the page and on the screen, however it wraps. */
async function modelLine(ctx: SettingsWorld, model: string): Promise<string> {
  const page = pageText(ctx).split(/\s+/).join(" ");
  const line =
    new RegExp(`${model} \\S+ tokens · .*?(?= Total | Read usage again)`).exec(page)?.[0] ?? "";
  expect(line, page).not.toBe("");
  expect(await paneWords(ctx)).toContain(line);
  return line;
}

step("the user opens Usage and inspects that model's details", async (ctx: SettingsWorld) => {
  await openSection(ctx, "usage");
  expect(await modelLine(ctx, "claude-mystery-9")).toContain("10K tokens");
});

step(
  "the unpriced token count is 9,900 rather than a record-share estimate",
  async (ctx: SettingsWorld) => {
    // Half of the two turns would be 5,000.
    expect(await modelLine(ctx, "claude-mystery-9")).toContain(
      " · 9.90K tokens without a known price",
    );
    expect(pageText(ctx)).toContain("The cost leaves out 99.0% of the tokens");
  },
);

step(
  "the cost per million tokens reflects only the 100 priced tokens",
  async (ctx: SettingsWorld) => {
    // $0.0005 over 100 tokens; over all 10,000 it would be five cents.
    expect(await modelLine(ctx, "claude-mystery-9")).toContain(" · $5.00/1M · ");
  },
);

step(
  "turns on {string}, {string} and {string} in one environment",
  (ctx: SettingsWorld, first: string, second: string, third: string) =>
    countsUsage(ctx, (day) => [
      bucket("claude", first, day, [1000, 0, 10_000], 1),
      bucket("claude", second, day, [2000, 0, 20_000], 2),
      bucket("claude", third, day, [4000, 0, 40_000], 4),
      bucket("codex", first, day, [8000, 0, 80_000], 8),
    ]),
);

step(
  "that environment's settings include only {string} from Claude",
  (ctx: CountedWorld, model: string) => {
    ctx.modelFilter = { include: [{ provider: "claude", model }] };
  },
);

step("that environment's settings exclude {string}", (ctx: CountedWorld, model: string) => {
  ctx.modelFilter = { exclude: [{ model }] };
});

step(/^the totals count only (.+)$/, async (ctx: CountedWorld, counted: string) => {
  // What is left of the four turns: 11K tokens for $1, and twice as much each time.
  const only = counted.endsWith(" from Claude");
  const models = [...counted.matchAll(/"([^"]+)"/g)].map((match) => match[1]!);
  const turns = { "orbit-1": [11, 1], "orbit-2": [22, 2], "drift-9": [44, 4] } as const;
  const claude = models.map((model) => [model, ...turns[model as keyof typeof turns]] as const);
  const whole = claude.reduce((sum, [, , cost]) => sum + cost, only ? 0 : 8);
  const line = (model: string, thousands: number, cost: number) => {
    // Alone it is all there is, and says no share.
    const share = cost === whole ? "" : ` (${((cost / whole) * 100).toFixed(1)}%)`;
    return `${model} ${thousands}K tokens · $${cost}.00${share} · $90.91/1M`;
  };
  const expected = [
    ...(only ? [] : [line("orbit-1", 88, 8)]),
    ...claude.toReversed().map(([model, thousands, cost]) => line(model, thousands, cost)),
  ];
  const shown = sectionState(ctx).lines.map((each) => each.trim().replace(/\s+/g, " "));
  expect(shown.filter((each) => /^(orbit|drift)-/.test(each))).toEqual(expected);
  const claudeCost = claude.reduce((sum, [, , cost]) => sum + cost, 0);
  expect(shown).toContain(`$${claudeCost}.00 estimated`);
  if (only) {
    expect(pageText(ctx)).not.toContain("Codex");
  } else {
    expect(shown).toContain(`Total $${claudeCost + 8}.00 estimated`);
  }
  const words = await paneWords(ctx);
  for (const each of expected) {
    expect(words).toContain(each);
  }
  // The environment's own choice counts: the terminal asks for no other.
  const asked = ctx.fake!.settings.callsTo("server.getUsageSummary");
  expect(asked.length).toBeGreaterThan(0);
  for (const { payload } of asked) {
    expect(payload).not.toHaveProperty("modelFilter");
  }
});

// settings/usage.feature: a model's own page.

step("a model with priced usage on two days, and one without a known price", (ctx: SettingsWorld) =>
  countsUsage(ctx, (day) => {
    const before = new Date(Date.parse(day) - 86_400_000).toISOString().slice(0, 10);
    const turn = (on: string, times: number) => {
      const each = bucket("claude", "orbit-1", on, [1000, 3000, 500], 0.55 * times);
      const totals = { ...each.totals, cacheCreationTokens: 1000, reasoningTokens: 200 };
      return {
        ...each,
        totals: Object.fromEntries(
          Object.entries(totals).map(([type, tokens]) => [type, tokens * times]),
        ) as typeof totals,
      };
    };
    return [
      turn(before, 1),
      turn(day, 2),
      // Another agent's use of the same model is not this one's.
      bucket("codex", "orbit-1", day, [7000, 0, 0], 7),
      {
        ...bucket("claude", "drift-9", day, [400, 0, 100], 0),
        unpricedRecords: 10,
        unpricedTokens: 500,
      },
    ];
  }),
);

step("the user opens the Usage tab", async (ctx: SettingsWorld) => {
  await openSection(ctx, "usage");
  await settle(ctx);
});

const ORBIT = "orbit-1 16.5K tokens · $1.65 (19.1%) · $100.00/1M";

step(
  "opening a model shows its cost, tokens, cost per million tokens, cache hit rate and trend",
  async (ctx: SettingsWorld) => {
    expect(await paneWords(ctx)).toContain(ORBIT);
    await chooseRow(ctx, "16.5K tokens");
    const words = await paneWords(ctx);
    expect(words).toContain("usage · orbit-1");
    for (const figure of [
      "Cost $1.65 · $100.00 per 1M",
      "Tokens 16.5K",
      "Input 3K · 18.2%",
      "Cached input 9K · 54.5%",
      "Cache writes 3K · 18.2%",
      "Output 1.50K · 9.1% · 600 reasoning",
      "Cache hit rate 60.0% of input tokens",
      "By day ·····▅█ most $1.10",
    ])
      expect(words).toContain(figure);
    // A priced model has nothing to set.
    expect(words).not.toContain("Set price");
  },
);

step(
  "what is not counted by token type or speed is named, not estimated",
  async (ctx: SettingsWorld) => {
    const words = await paneWords(ctx);
    expect(words).toContain("The cost of each token type and speed is not counted.");
    // The only amounts are the model's own cost, its rate and the most of a day.
    expect(words.match(/\$[\d.]+/g)).toEqual(["$1.65", "$100.00", "$1.10"]);
    await pressKey(ctx, "Esc");
    // Back on the row it was opened from.
    expect(await paneWords(ctx)).toContain(`▸ ${ORBIT}`);
  },
);

step("an unpriced model offers Set price", async (ctx: SettingsWorld) => {
  await chooseRow(ctx, "drift-9");
  expect(await paneWords(ctx)).toContain("Cost no known price Tokens 500");
  await chooseRow(ctx, "Set price");
  // The rates of that very model, and Esc back to it.
  expect(await paneWords(ctx)).toContain("model prices · drift-9");
  await pressKey(ctx, "Esc");
  expect(await paneWords(ctx)).toContain("usage · drift-9");
  await pressKey(ctx, "Esc");
  expect(await paneWords(ctx)).toContain("▸ drift-9 500 tokens · no known price");
});

// providers/usage.feature and providers/opencode.feature: what usage_steps.exs and
// opencode_usage_steps.exs prove the MC counts, as the page then shows it.

const PER_TOKEN = { fiveMinutes: 6.25e-6, oneHour: 1e-5 };

interface CacheWritesWorld extends SettingsWorld {
  cacheWrites?: { fiveMinutes: number; oneHour: number };
}

step(
  "a Claude transcript records 400,000 five-minute cache-write tokens and 600,000 one-hour cache-write tokens",
  (ctx: CacheWritesWorld) => {
    ctx.cacheWrites = { fiveMinutes: 400_000, oneHour: 600_000 };
  },
);

step("the model has a distinct 1-hour cache-write rate", (ctx: CacheWritesWorld) => {
  const { fiveMinutes, oneHour } = ctx.cacheWrites!;
  const cost = fiveMinutes * PER_TOKEN.fiveMinutes + oneHour * PER_TOKEN.oneHour;
  countsUsage(ctx, (day) => {
    const each = bucket("claude", "claude-opus-4-5", day, [0, 0, 0], cost);
    return [
      { ...each, records: 1, totals: { ...each.totals, cacheCreationTokens: 1_000_000 } },
      bucket("codex", "gpt-5", day, [1000, 0, 0], 1),
    ];
  });
});

const seesUsage = async (ctx: SettingsWorld) => {
  await openSection(ctx, "usage");
};
step("the user views Claude Code usage cost", seesUsage);
step("the user checks the usage report", seesUsage);
step("the user checks usage across both threads", seesUsage);

step(
  "the 600,000 one-hour cache-write tokens are billed at the 1-hour rate and the 400,000 at the 5-minute rate",
  async (ctx: SettingsWorld) => {
    // $6.00 and $2.50. All at the 5-minute rate would be $6.25, all at the 1-hour one $10.00.
    const row = "claude-opus-4-5 1M tokens · $8.50 (89.5%) · $8.50/1M";
    const words = await paneWords(ctx);
    expect(words).toContain(row);
    expect(words).toContain("1M tokens · 1M in · 0 out $8.50 estimated");
    await chooseRow(ctx, "claude-opus-4-5");
    const model = await paneWords(ctx);
    expect(model).toContain("Cost $8.50 · $8.50 per 1M");
    expect(model).toContain("Cache writes 1M · 100.0%");
  },
);

step("Codex repeats an earlier cumulative total after newer usage records", (ctx: SettingsWorld) =>
  countsUsage(
    ctx,
    // 20 tokens, then 4, 6 and 8 more; the repeat of the first is no record.
    (day) => [{ ...bucket("codex", "gpt-repeated", day, [0, 0, 38], 0.38), records: 4 }],
    {
      homes: [["codex", "/home/sam/.codex"]],
      saved: (day) => [{ ...bucket("codex", "gpt-repeated", day, [0, 0, 20], 0.2), records: 1 }],
    },
  ),
);

step(
  "the repeated snapshot adds no tokens and later increases count only once",
  async (ctx: SettingsWorld) => {
    // The page got the 20 it had saved first; the 38 take their place.
    expect(ctx.fake!.settings.callsTo("server.getUsageSummary")).toHaveLength(2);
    const words = await paneWords(ctx);
    expect(words).toContain("Codex 38 tokens · 0 in · 38 out · 1 session $0.38 estimated");
    expect(words).toContain("gpt-repeated 38 tokens · $0.38");
    expect(words).not.toContain("refreshing");
  },
);

const DEFAULT_HOMES = [
  ["claude", "/home/sam/.claude"],
  ["codex", "/home/sam/.codex"],
  ["grok", "/home/sam/.grok"],
] as const;
const inDefaultHomes = (day: string) => [
  bucket("claude", "claude-default", day, [0, 0, 11], 0.11),
  bucket("codex", "gpt-default", day, [5, 0, 22], 0.22),
  bucket("grok", "grok-default", day, [5, 0, 33], 0.33),
];

step("the provider's default home contains usage history", async (ctx: SettingsWorld) => {
  countsUsage(ctx, inDefaultHomes, { homes: DEFAULT_HOMES });
  await openSection(ctx, "usage");
  expect(await paneWords(ctx)).toContain("Codex · 33.3% of cost 27 tokens");
});

// The desktop's Settings, or the MC's settings file, moves an account; the MC then reads both homes.
step("the user changes the default account to use another home", async (ctx: SettingsWorld) => {
  countsUsage(
    ctx,
    (day) => [...inDefaultHomes(day), bucket("codex", "gpt-moved", day, [5, 0, 44], 0.44)],
    { homes: [...DEFAULT_HOMES, ["codex", "/home/sam/work/codex"]] },
  );
  await chooseRow(ctx, "Read usage again");
});

step("the usage report still includes the original home's history", async (ctx: SettingsWorld) => {
  const words = await paneWords(ctx);
  // Both homes of Codex are added up, each its own directory with its own session.
  expect(words).toContain("76 tokens · 10 in · 66 out · 2 sessions $0.66 estimated");
  expect(words).toContain("gpt-moved 49 tokens · $0.44");
  expect(words).toContain("gpt-default 27 tokens · $0.22");
  expect(words).toContain("claude-default 11 tokens · $0.11");
  expect(words).toContain("grok-default 38 tokens · $0.33");
  expect(words).toContain("Total $1.10 estimated · 4 sessions");
  expect(words).not.toContain("Counted once");
});

step("an OpenCode fork copied earlier replies under new message IDs", (ctx: SettingsWorld) =>
  countsUsage(
    ctx,
    // Two replies before the fork, one after it; the copies are none.
    (day) => [
      { ...bucket("opencode", "deepseek-v4", day, [4300, 0, 30], 0.875), records: 3, sessions: 2 },
    ],
    {
      homes: [["opencode", "/home/sam/.local/share/opencode"]],
      saved: (day) => [
        { ...bucket("opencode", "deepseek-v4", day, [300, 0, 20], 0.75), records: 2, sessions: 1 },
      ],
    },
  ),
);

step(
  "only requests after the fork add tokens and cost to the original totals",
  async (ctx: SettingsWorld) => {
    const words = await paneWords(ctx);
    expect(words).toContain("OpenCode 4.33K tokens · 4.30K in · 30 out");
    expect(words).toContain("$0.88 estimated");
    expect(words).toContain("deepseek-v4 4.33K tokens · $0.88");
  },
);
