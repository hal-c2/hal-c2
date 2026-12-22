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
import { pressKey, settle } from "../world.ts";

const NOW_MS = Date.parse("2026-09-23T10:00:00.000Z");

/** What one machine's usage holds: its provider and cost, the contract it answers in, and a gate. */
interface Machine {
  provider: string;
  costUsd: number;
  contractVersion: number;
  /** Records its transcripts held that could not be understood. */
  malformedRecords: number;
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
    if (machine.gate) await machine.gate;
    const input = payload as { sinceDay: string; untilDay: string; timeZone: string };
    const host = environmentId || "this";
    const buckets = [usageBucket(input.untilDay, machine.provider, machine.costUsd)];
    const sources = [
      usageSource(
        host,
        machine.provider,
        `/home/sam/.${machine.provider}`,
        machine.malformedRecords,
      ),
    ];
    if (sharedDirectory.has(ctx)) {
      buckets.push(usageBucket(input.untilDay, "claude", 7.77));
      sources.push(usageSource("nas", "claude", "/srv/shared/.claude"));
    }
    return {
      contractVersion: machine.contractVersion,
      readAt: new Date(NOW_MS).toISOString(),
      ...input,
      buckets,
      sources,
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
  expect(text).not.toContain("%");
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
