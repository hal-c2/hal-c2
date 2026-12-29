// Steps for settings/usage.feature, "Reading usage": the metric and window the page is
// read over, the view it remembers, and the machines it adds up. Other machines are the
// MC's cluster members; each answers `server.getUsageSummary` as its own environment.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import {
  chooseRow,
  fixture,
  linkMachine,
  mc,
  openSection,
  pageText,
  paneWords,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";
import { THEME } from "../../../src/theme.ts";
import { expectColour, textWithin } from "../design.ts";
import { pressKey, resize, settle } from "../world.ts";

const NOW_MS = Date.parse("2026-09-23T10:00:00.000Z");

/** What one machine's usage holds: its provider and cost, the contract it answers in, and a gate. */
interface Machine {
  provider: string;
  costUsd: number;
  contractVersion: number;
  /** Records its transcripts held that could not be understood. */
  malformedRecords: number;
  /** What its other providers used. */
  more: Array<{ provider: string; costUsd: number; unpriced?: boolean }>;
  /** The cost its last scan saved and the providers still to be read; null keeps none. */
  saved: { costUsd: number; refreshing: string[] } | null;
  gate: Promise<void> | null;
  release: () => void;
}

/** Worlds whose scenario answers usage itself (a failing MC): the machines below stay out of it. */
export const usageAnsweredBy = new WeakSet<SettingsWorld>();

const machinesOf = new WeakMap<SettingsWorld, Map<string, Machine>>();

/** Worlds whose machines all read one more directory, Claude's on a shared disk, at $7.77. */
const sharedDirectory = new WeakSet<SettingsWorld>();

const usageBucket = (day: string, provider: string, costUsd: number) => ({
  day,
  provider,
  model: "model",
  totals: {
    uncachedInputTokens: 1000,
    cachedInputTokens: 0,
    cacheCreationTokens: 0,
    outputTokens: 500,
    reasoningTokens: 0,
  },
  costUsd,
  cacheSavingsUsd: 0,
  costSource: "modelPriced",
  records: 3,
  unpricedRecords: 0,
  sessions: 1,
});

/** 400 tokens in and 100 out over three responses, none with a known price. */
const UNPRICED = {
  model: "unlisted",
  totals: {
    uncachedInputTokens: 400,
    cachedInputTokens: 0,
    cacheCreationTokens: 0,
    outputTokens: 100,
    reasoningTokens: 0,
  },
  unpricedRecords: 3,
  unpricedTokens: 500,
};

/** A transcript directory as the MC fingerprints it: by host, provider, path and disk. */
const usageSource = (hostId: string, provider: string, home: string, malformedRecords = 0) => ({
  fingerprint: { hostId, provider, resolvedHomePath: home, volumeId: "disk" },
  status: malformedRecords > 0 ? "partial" : "ok",
  scannedFiles: 1,
  skippedFiles: 0,
  malformedRecords,
  distinctSessions: 1,
  message: null,
});

/** A machine's usage by its environment id: this one's Codex, the laptop's Claude, any other's Grok. */
function machineFor(machines: Map<string, Machine>, id: string): Machine {
  let machine = machines.get(id);
  if (!machine) {
    const laptop = id === "env-laptop";
    machine = {
      provider: id === "" ? "codex" : laptop ? "claude" : "grok",
      costUsd: id === "" ? 1.11 : laptop ? 2.22 : 5.55,
      contractVersion: 6,
      malformedRecords: 0,
      more: [],
      saved: null,
      gate: null,
      release: () => {},
    };
    machines.set(id, machine);
  }
  return machine;
}

/** The scenario's machines, answering by the environment they are asked as ("" is this one). */
function usageMachines(ctx: SettingsWorld): Map<string, Machine> {
  let machines = machinesOf.get(ctx);
  if (machines) return machines;
  const made = new Map<string, Machine>();
  machinesOf.set(ctx, made);
  machines = made;
  ctx.nowMs = NOW_MS;
  if (usageAnsweredBy.has(ctx)) return made;
  mc(ctx).on("server.getUsageSummary", async (payload, environmentId) => {
    const machine = machineFor(made, environmentId ?? "");
    const { provisional, ...input } = payload as {
      sinceDay: string;
      untilDay: string;
      timeZone: string;
      provisional?: boolean;
    };
    const saved = provisional ? machine.saved : null;
    if (machine.gate && !saved) await machine.gate;
    const host = environmentId || "this";
    const buckets = [
      usageBucket(input.untilDay, machine.provider, saved?.costUsd ?? machine.costUsd),
    ];
    const sources = [
      usageSource(
        host,
        machine.provider,
        `/home/sam/.${machine.provider}`,
        machine.malformedRecords,
      ),
    ];
    for (const { provider, costUsd, unpriced } of machine.more) {
      buckets.push({
        ...usageBucket(input.untilDay, provider, costUsd),
        ...(unpriced ? UNPRICED : {}),
      });
      if (provider !== machine.provider)
        sources.push(usageSource(host, provider, `/home/sam/.${provider}`));
    }
    if (sharedDirectory.has(ctx)) {
      buckets.push(usageBucket(input.untilDay, "claude", 7.77));
      sources.push(usageSource("nas", "claude", "/srv/shared/.claude"));
    }
    return {
      contractVersion: machine.contractVersion,
      readAt: new Date(NOW_MS).toISOString(),
      ...input,
      buckets,
      sources: sources.map((source) =>
        saved?.refreshing.includes(source.fingerprint.provider)
          ? { ...source, refreshing: true }
          : source,
      ),
      pricing: { status: "fresh", source: "litellm", knownModels: 1 },
      scanDurationMs: 1,
    };
  });
  return made;
}

/** A cluster member, which answers with its own provider and cost. */
function addMachine(ctx: SettingsWorld, label: string, online = true): Machine {
  fixture(ctx);
  const machines = usageMachines(ctx);
  return machineFor(machines, linkMachine(ctx, label, online).id);
}

/** Choose the row's next value until the page shows `value` (the rows cycle through their choices). */
async function setRow(ctx: SettingsWorld, row: string, value: string): Promise<void> {
  for (let turn = 0; turn < 6; turn += 1) {
    const text = pageText(ctx).replace(/\s+/g, " ");
    if (text.includes(`${row} ${value}`)) return;
    await chooseRow(ctx, row);
  }
  expect(pageText(ctx).replace(/\s+/g, " ")).toContain(`${row} ${value}`);
}

const METRICS: Record<string, string> = { cost: "estimated cost", tokens: "tokens" };

/** The usage page open, over the machines the scenario linked. */
async function openUsage(ctx: SettingsWorld): Promise<void> {
  usageMachines(ctx);
  await openSection(ctx, "usage");
}

step(
  /^the user views (cost|tokens) for the past (24 hours|7 days|90 days)$/,
  async (ctx: SettingsWorld, metric: string, window: string) => {
    await openUsage(ctx);
    await setRow(ctx, "Show", METRICS[metric]!);
    await setRow(ctx, "Window", `past ${window}`);
    await settle(ctx);
    (ctx as SettingsWorld & { viewed?: string }).viewed = window;
  },
);

step("the numbers cover that window", async (ctx: SettingsWorld) => {
  const window = (ctx as SettingsWorld & { viewed?: string }).viewed!;
  const calls = ctx.fake!.settings.callsTo("server.getUsageSummary");
  const asked = calls.at(-1)!.payload as {
    sinceDay: string;
    untilDay: string;
    sinceTime?: string;
    untilTime?: string;
    resolution?: string;
  };
  if (window === "24 hours") {
    expect(asked.resolution).toBe("hour");
    expect(Date.parse(asked.untilTime!) - Date.parse(asked.sinceTime!)).toBe(24 * 3_600_000);
  } else {
    const days = Number(window.split(" ")[0]);
    expect(asked.resolution).toBeUndefined();
    expect(Date.parse(asked.untilDay) - Date.parse(asked.sinceDay)).toBe((days - 1) * 86_400_000);
  }
  expect(pageText(ctx)).toContain(`past ${window}`);
  expect(await paneWords(ctx)).toContain(`past ${window}`);
});

step("the user switched usage to tokens", async (ctx: SettingsWorld) => {
  await openUsage(ctx);
  await setRow(ctx, "Show", "tokens");
  await pressKey(ctx, "Esc");
  await settle(ctx);
  expect(sectionState(ctx).id).not.toBe("usage");
});

step("the user opens usage again", async (ctx: SettingsWorld) => {
  await openSection(ctx, "usage");
});

step("it shows tokens", async (ctx: SettingsWorld) => {
  expect(pageText(ctx).replace(/\s+/g, " ")).toContain("Show tokens");
  expect(await paneWords(ctx)).toContain("Show tokens");
});

// --- Several environments ---------------------------------------------------------------------

step(
  "{string} is still scanning and {string} has finished",
  (ctx: SettingsWorld, scanning: string, finished: string) => {
    addMachine(ctx, finished);
    const machine = addMachine(ctx, scanning);
    machine.gate = new Promise<void>((resolve) => (machine.release = resolve));
    // The scan is under way: settling does not wait for it.
    ctx.held = (ctx.held ?? 0) + 1;
  },
);

step("{string} runs an older server version", (ctx: SettingsWorld, label: string) => {
  addMachine(ctx, label).contractVersion = 3;
});

step(
  "{string} reports usage in a newer format than this app reads",
  (ctx: SettingsWorld, label: string) => {
    addMachine(ctx, label).contractVersion = 7;
  },
);

step(
  /^"([^"]+)" skipped (\d+) unreadable Codex records? and "([^"]+)" skipped (\d+)$/,
  (ctx: SettingsWorld, first: string, firstCount: string, second: string, secondCount: string) => {
    for (const [label, count] of [
      [first, firstCount],
      [second, secondCount],
    ] as const) {
      const machine = addMachine(ctx, label);
      machine.provider = "codex";
      machine.malformedRecords = Number(count);
    }
    // Every machine also reads one directory on a shared disk.
    sharedDirectory.add(ctx);
  },
);

step(/^usage gives one notice of (\d+) skipped records$/, (ctx: SettingsWorld, count: string) => {
  // A long notice wraps across lines of the page.
  const text = sectionState(ctx)
    .lines.map((line) => line.trim())
    .join(" ");
  expect(text.match(/Skipped/g)).toHaveLength(1);
  expect(text).toContain(`Skipped ${count} session records that could not be read.`);
});

step("a source reported by two connections is counted once", async (ctx: SettingsWorld) => {
  const text = pageText(ctx);
  // The shared directory's $7.77 once, and every machine's own Codex history.
  expect(text).toContain("$7.77 estimated");
  expect(text).not.toContain("$15.54");
  expect(text).not.toContain("$23.31");
  expect(text).toContain("$8.88 estimated");
  expect(text.replace(/\s+/g, " ")).toContain(
    "Counted once across environments sharing a transcript directory",
  );
  expect(await paneWords(ctx)).toContain("$7.77 estimated");
});

step("no share of usage left out is given", (ctx: SettingsWorld) => {
  const text = pageText(ctx);
  expect(text).toContain("$7.77 estimated");
  expect(text).not.toContain("leaves out");
  expect(text).not.toContain("without a known price");
});

step("the user views usage for all environments", async (ctx: SettingsWorld) => {
  await openUsage(ctx);
  await setRow(ctx, "Environment", "All environments");
});

step("the user views usage for {string}", async (ctx: SettingsWorld, label: string) => {
  await openUsage(ctx);
  await setRow(ctx, "Environment", label);
});

const provider = (label: string) => (label === "laptop" ? "Claude" : "Grok");
const cost = (label: string) => (label === "laptop" ? "$2.22" : "$5.55");

step("{string} usage is shown", async (ctx: SettingsWorld, label: string) => {
  expect(pageText(ctx)).toContain(`${cost(label)} estimated`);
  expect(await paneWords(ctx)).toContain(`${cost(label)} estimated`);
});

step("the usage of {string} is shown", async (ctx: SettingsWorld, label: string) => {
  expect(pageText(ctx)).toContain(`${cost(label)} estimated`);
  expect(await paneWords(ctx)).toContain(`${cost(label)} estimated`);
});

step("the usage of {string} is not counted", (ctx: SettingsWorld, label: string) => {
  expect(pageText(ctx)).not.toContain(provider(label));
  expect(pageText(ctx)).not.toContain(`${cost(label)} estimated`);
});

step("the usage of this environment is not counted", (ctx: SettingsWorld) => {
  expect(pageText(ctx)).not.toContain("Codex");
  expect(pageText(ctx)).not.toContain("$1.11");
});

step("{string} is shown as still scanning", async (ctx: SettingsWorld, label: string) => {
  expect(pageText(ctx)).toContain(`${label} is still scanning.`);
  expect(await paneWords(ctx)).toContain(`${label} is still scanning.`);
});

step("the user is told some environments could not report usage", async (ctx: SettingsWorld) => {
  expect(pageText(ctx)).toContain("server could not report usage.");
  expect(await paneWords(ctx)).toContain("server could not report usage.");
});

// --- Unknown providers and prices ------------------------------------------------------------

/** The page as one line: long notes wrap. */
const pageWords = (ctx: SettingsWorld): string => pageText(ctx).replace(/\s+/g, " ");

const thisMachine = (ctx: SettingsWorld): Machine => machineFor(usageMachines(ctx), "");

step(
  "{string} reports usage for a provider this app does not know, alongside Claude",
  (ctx: SettingsWorld, label: string) => {
    const machine = addMachine(ctx, label);
    machine.provider = "claude";
    machine.more = [{ provider: "futurebot", costUsd: 9.99 }];
  },
);

step("the Claude usage of {string} is shown", async (ctx: SettingsWorld, label: string) => {
  expect(pageText(ctx)).toContain("\nClaude · ");
  expect(pageText(ctx)).toContain(`${cost(label)} estimated`);
  expect(await paneWords(ctx)).toContain("Claude");
});

step("the unknown provider's usage is left out", (ctx: SettingsWorld) => {
  const words = pageWords(ctx);
  expect(words).not.toContain("futurebot");
  expect(words).not.toContain("$9.99");
  // $1.11 of this machine's Codex and $5.55 of the server's Claude, two sessions in all.
  expect(words).toContain("Total $6.66 estimated · 2 sessions");
  expect(words).toContain("Usage of a provider this app does not know is left out.");
});

step("some usage in the past 90 days has no price", (ctx: SettingsWorld) => {
  fixture(ctx);
  thisMachine(ctx).more = [{ provider: "codex", costUsd: 0, unpriced: true }];
});

step("the cost is labelled as an API estimate", async (ctx: SettingsWorld) => {
  expect(pageWords(ctx)).toContain("past 90 days · estimated at API prices");
  expect(pageWords(ctx)).toContain("$1.11 estimated");
  expect(await paneWords(ctx)).toContain("estimated at API prices");
});

step("the estimate says what share of the usage it leaves out", async (ctx: SettingsWorld) => {
  // 500 of the 2,000 tokens; of the responses it would be half.
  const share = "The cost leaves out 25.0% of the tokens: their models have no known price.";
  expect(pageWords(ctx)).toContain(share);
  expect(await paneWords(ctx)).toContain(share);
});

// --- Hidden providers ------------------------------------------------------------------------

step("usage has Codex and Claude sessions", (ctx: SettingsWorld) => {
  fixture(ctx);
  thisMachine(ctx).more = [{ provider: "claude", costUsd: 3.33 }];
  const limits = (driver: string, usedPercent: number) => ({
    instanceId: driver,
    driver,
    displayName: driver === "codex" ? "Codex" : "Claude",
    enabled: true,
    installed: true,
    status: "ready",
    auth: { status: "authenticated", email: `${driver}@example.com` },
    models: [],
    usageLimits: {
      checkedAt: new Date(NOW_MS).toISOString(),
      windows: [{ id: "primary", kind: "session", label: "5-hour", usedPercent }],
    },
  });
  mc(ctx).usageLimits = {
    providers: [limits("codex", 10), limits("claudeAgent", 40)] as never,
    sources: [],
  };
});

step("the user filters usage to Claude only", async (ctx: SettingsWorld) => {
  await openUsage(ctx);
  const before = pageWords(ctx);
  expect(before).toContain("Codex · 25.0% of cost");
  expect(before).toContain("Claude · 75.0% of cost");
  expect(before).toContain("Total $4.44 estimated · 2 sessions");
  await chooseRow(ctx, "Codex");
  expect(pageWords(ctx)).toContain("Codex hidden");
});

/** Usage of Claude's $3.33 alone: nothing of Codex but the row that shows it again. */
function expectClaudeAlone(ctx: SettingsWorld): void {
  const words = pageWords(ctx);
  expect(words).toContain("Codex hidden");
  expect(words.split("Codex")).toHaveLength(2);
  expect(words).toContain("Total $3.33 estimated · 1 session ");
  // Its bars, and its models.
  expect(words).toContain("By day ······█ most $3.33");
  expect(words.match(/model · 1.50K tokens · \$3.33/g)).toHaveLength(1);
  expect(words).not.toContain("$1.11");
  expect(words).not.toContain("$4.44");
}

step(
  "the totals, sessions, shares, chart, tables and limits count Claude alone",
  async (ctx: SettingsWorld) => {
    expectClaudeAlone(ctx);
    await pressKey(ctx, "Esc");
    await openSection(ctx, "usageLimits");
    expect(pageWords(ctx)).toContain("Claude · 1 account 5-hour: 60% left");
    expect(pageWords(ctx)).toContain("Codex hidden from usage");
    expect(pageWords(ctx)).not.toContain("90% left");
    await pressKey(ctx, "Esc");
    await openSection(ctx, "usage");
  },
);

step("the shares are worked out again among what is shown", (ctx: SettingsWorld) => {
  expect(pageWords(ctx)).toContain("Claude · 100.0% of cost");
});

step("the choice is kept after usage is opened again", async (ctx: SettingsWorld) => {
  await pressKey(ctx, "Esc");
  expect(sectionState(ctx).id).not.toBe("usage");
  await openSection(ctx, "usage");
  expectClaudeAlone(ctx);
  // Shown again from the limits page, it counts on both.
  await pressKey(ctx, "Esc");
  await openSection(ctx, "usageLimits");
  await chooseRow(ctx, "Codex");
  expect(pageWords(ctx)).toContain("Codex · 1 account 5-hour: 90% left");
  await pressKey(ctx, "Esc");
  await openSection(ctx, "usage");
  expect(pageWords(ctx)).toContain("Total $4.44 estimated · 2 sessions");
});

step("the user hid Codex from usage", async (ctx: SettingsWorld) => {
  fixture(ctx);
  thisMachine(ctx).more = [{ provider: "claude", costUsd: 3.33 }];
  await openUsage(ctx);
  await chooseRow(ctx, "Codex");
});

step("OpenCode reports usage for the first time", async (ctx: SettingsWorld) => {
  thisMachine(ctx).more.push({ provider: "opencode", costUsd: 4.44 });
  await chooseRow(ctx, "Read usage again");
});

step(
  "OpenCode is shown alongside the other providers the user did not hide",
  (ctx: SettingsWorld) => {
    const words = pageWords(ctx);
    expect(words).toContain("OpenCode shown");
    expect(words).toContain("$4.44 estimated");
    expect(words).toContain("$3.33 estimated");
    expect(words).toContain("Total $7.77 estimated");
    expect(words).toContain("Codex hidden");
    expect(words).not.toContain("$1.11");
  },
);

// --- Figures still being read ----------------------------------------------------------------

/** Holds the machine's exact answers back until released; a step then does not wait for them. */
function hold(ctx: SettingsWorld, machine: Machine): void {
  machine.gate = new Promise<void>((resolve) => {
    machine.release = () => {
      machine.gate = null;
      ctx.held = (ctx.held ?? 1) - 1;
      resolve();
    };
  });
  ctx.held = (ctx.held ?? 0) + 1;
}

/** The colour each text of the page starts in, on a screen tall enough for all of it. */
async function expectTexts(
  ctx: SettingsWorld,
  role: "dim" | "text" | "accent",
  texts: readonly string[],
): Promise<void> {
  await resize(ctx, 120, 60);
  for (const text of texts) {
    const { span } = await textWithin(ctx, { x: 0, y: 0, width: 120, height: 60 }, text);
    expectColour(span.fg, THEME[role]);
  }
}

step("Cursor's usage is refreshing and the other providers have answered", (ctx: SettingsWorld) => {
  fixture(ctx);
  const machine = thisMachine(ctx);
  machine.more = [{ provider: "cursor", costUsd: 3.33 }];
  machine.saved = { costUsd: 1.11, refreshing: ["cursor"] };
  hold(ctx, machine);
});

step("the user views usage", openUsage);

step("Cursor's row, its models and the totals are dimmed", async (ctx: SettingsWorld) => {
  await expectTexts(ctx, "dim", [
    // In words too, for a terminal without colours.
    "Cursor · 75.0% of cost · refreshing",
    "$3.33 estimated",
    "model · 1.50K tokens · $3.33",
    "By day ······█ most $4.44",
    "Total $4.44 estimated",
  ]);
});

step("the other providers' rows are not", async (ctx: SettingsWorld) => {
  await expectTexts(ctx, "accent", ["Codex · 25.0% of cost"]);
  await expectTexts(ctx, "text", ["$1.11 estimated", "model · 1.50K tokens · $1.11"]);
  expect(pageWords(ctx).match(/refreshing/g)).toHaveLength(1);
});

step("a hidden provider that is refreshing dims nothing", async (ctx: SettingsWorld) => {
  await chooseRow(ctx, "Cursor");
  await expectTexts(ctx, "accent", ["Codex · 100.0% of cost"]);
  await expectTexts(ctx, "text", [
    "By day ······█ most $1.11",
    "$1.11 estimated",
    "model · 1.50K tokens · $1.11",
    "Total $1.11 estimated",
  ]);
  expect(pageWords(ctx)).not.toContain("refreshing");
});

step("the user switches to the past 30 days", async (ctx: SettingsWorld) => {
  const machine = thisMachine(ctx);
  machine.costUsd = 6.66;
  hold(ctx, machine);
  await chooseRow(ctx, "Window");
  expect(pageWords(ctx)).toContain("Window past 30 days");
});

step(
  "the past 7 days stay on screen, dimmed and labelled as the past 7 days",
  async (ctx: SettingsWorld) => {
    const words = pageWords(ctx);
    expect(words).toContain("Reading the past 30 days… The past 7 days stay until then.");
    expect(words).toContain("2026-09-17 to 2026-09-23 · past 7 days · estimated at API prices");
    await expectTexts(ctx, "dim", [
      "By day ······█ most $1.11",
      "Codex",
      "1.50K tokens · 1K in",
      "$1.11 estimated",
      "model · 1.50K tokens",
    ]);
  },
);

step("the past 30 days replace them when they answer", async (ctx: SettingsWorld) => {
  thisMachine(ctx).release();
  await settle(ctx);
  const words = pageWords(ctx);
  expect(words).toContain("2026-08-25 to 2026-09-23 · past 30 days · estimated at API prices");
  expect(words).not.toContain("past 7 days");
  expect(words).not.toContain("$1.11");
  await expectTexts(ctx, "accent", ["Codex"]);
  await expectTexts(ctx, "text", ["$6.66 estimated"]);
});

/** The page after opening, and after another window was chosen, while the scan runs. */
const savedPages = new WeakMap<SettingsWorld, string[]>();

step("the MC has a completed usage scan saved from earlier", (ctx: SettingsWorld) => {
  fixture(ctx);
  const machine = thisMachine(ctx);
  machine.saved = { costUsd: 0.88, refreshing: ["codex"] };
  hold(ctx, machine);
});

step("the user opens the Usage page or switches the time period", async (ctx: SettingsWorld) => {
  await openUsage(ctx);
  await settle(ctx);
  const opened = pageWords(ctx);
  await chooseRow(ctx, "Window");
  await settle(ctx);
  savedPages.set(ctx, [opened, pageWords(ctx)]);
});

step(
  "the saved cost and token totals appear immediately while sources are marked refreshing",
  async (ctx: SettingsWorld) => {
    const [opened, switched] = savedPages.get(ctx)!;
    expect(opened).toContain("past 7 days · estimated at API prices");
    expect(switched).toContain("past 30 days · estimated at API prices");
    for (const page of [opened, switched]) {
      expect(page).toContain("Codex · refreshing");
      expect(page).toContain("1.50K tokens · 1K in · 500 out");
      expect(page).toContain("$0.88 estimated");
    }
    await expectTexts(ctx, "dim", ["Codex · refreshing", "$0.88 estimated"]);
  },
);

step(
  "the figures update to exact totals once the background scan finishes",
  async (ctx: SettingsWorld) => {
    thisMachine(ctx).release();
    await settle(ctx);
    expect(pageWords(ctx)).toContain("$1.11 estimated");
    expect(pageWords(ctx)).not.toContain("$0.88");
    expect(pageWords(ctx)).not.toContain("refreshing");
    await expectTexts(ctx, "text", ["$1.11 estimated"]);
    const last = mc(ctx).callsTo("server.getUsageSummary").at(-1)!;
    expect(last.payload).not.toHaveProperty("provisional");
  },
);

// providers/usage.feature, the same for a scan that is already running when the page opens.

step("the MC has saved usage records and prices", (ctx: SettingsWorld) => {
  fixture(ctx);
  const machine = thisMachine(ctx);
  machine.saved = { costUsd: 0.88, refreshing: ["codex"] };
});

step("the user opens Usage during a history scan", async (ctx: SettingsWorld) => {
  hold(ctx, thisMachine(ctx));
  await openUsage(ctx);
  await settle(ctx);
});

step("the saved totals appear marked as refreshing", async (ctx: SettingsWorld) => {
  const words = pageWords(ctx);
  expect(words).toContain("Codex · refreshing 1.50K tokens · 1K in · 500 out");
  expect(words).toContain("$0.88 estimated");
  expect(words).not.toContain("$1.11");
  await expectTexts(ctx, "dim", ["Codex · refreshing", "$0.88 estimated"]);
});

step("current totals replace them when the scan finishes", async (ctx: SettingsWorld) => {
  thisMachine(ctx).release();
  await settle(ctx);
  const words = pageWords(ctx);
  expect(words).toContain("$1.11 estimated");
  expect(words).not.toContain("$0.88");
  expect(words).not.toContain("refreshing");
  await expectTexts(ctx, "accent", ["Codex"]);
  await expectTexts(ctx, "text", ["$1.11 estimated"]);
  // The saved ones first, then the exact ones: never the saved ones again.
  expect(
    mc(ctx)
      .callsTo("server.getUsageSummary")
      .map(({ payload }) => (payload as { provisional?: boolean }).provisional ?? false),
  ).toEqual([true, false]);
});
