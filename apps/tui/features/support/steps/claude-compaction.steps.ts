// features/providers/claude.feature on the terminal client: the context meter names where
// Claude compacts by itself. The MC works that point out from the instance's Auto-compact
// after and the CLAUDE_CODE_AUTO_COMPACT_WINDOW in its environment and reports it as the
// usage's `autoCompactThreshold` (HalC2.Claude.Provider.compacts_at/2); the fake MC here
// reports it the same way from the settings it holds, and the header has to say it.
import { expect } from "bun:test";
import * as DateTime from "effect/DateTime";

import { DEFAULT_SERVER_SETTINGS } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import {
  chooseRow,
  documentOf,
  fillField,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";
import { hostState, openThread, plain } from "../threadWorld.ts";
import { NOW_MS, sync, turns, type TurnWorld as Turns } from "../turnWorld.ts";
import { pressKey, snapshot } from "../world.ts";
import { runPaletteCommand } from "./controls.steps.ts";

type TurnWorld = Turns & SettingsWorld;

const VARIABLE = "CLAUDE_CODE_AUTO_COMPACT_WINDOW";
// Opus 5.5 always runs with a 1M window, larger than any size these scenarios set.
const WINDOW = 1_000_000;

// The Claude instance as the MC lists it, with the form its manifest declares.
const CLAUDE = {
  instanceId: "claudeAgent",
  driver: "claudeAgent",
  displayName: "Claude",
  enabled: true,
  models: [{ slug: "claude-opus-5-5", name: "Opus 5.5", isCustom: false, capabilities: null }],
  instanceSettings: [
    {
      key: "autoCompactWindow",
      label: "Auto-compact after",
      description:
        "Compact after 100,000 to 1,000,000 tokens. Leave empty to use Claude's default.",
      type: "number",
    },
  ],
};

interface Instance {
  config?: { autoCompactWindow?: unknown };
  environment?: ReadonlyArray<{ name?: string; value?: string }>;
}

const instance = (ctx: TurnWorld): Instance =>
  ((documentOf(ctx).settings as { providerInstances?: Record<string, Instance> }).providerInstances
    ?.claudeAgent ?? {}) as Instance;

async function saveInstance(ctx: TurnWorld, change: Instance) {
  await openClaude(ctx);
  const document = documentOf(ctx);
  const settings = document.settings as { providerInstances?: Record<string, Instance> };
  document.settings = {
    ...settings,
    providerInstances: {
      ...settings.providerInstances,
      claudeAgent: { driver: "claudeAgent", ...instance(ctx), ...change },
    },
  };
}

// A window Claude takes: 100,000 to 1,000,000 tokens (HalC2.Claude.Provider).
function window(value: unknown): number | null {
  const tokens = typeof value === "number" ? value : Number(String(value ?? "").trim());
  return Number.isInteger(tokens) && tokens >= 100_000 && tokens <= 1_000_000 ? tokens : null;
}

/** Where the MC says Claude compacts: Auto-compact after, else the variable, 33,000 before. */
function compactsAt(ctx: TurnWorld): number | null {
  const set = instance(ctx);
  const variable = set.environment?.find((entry) => entry.name === VARIABLE)?.value;
  const tokens = window(set.config?.autoCompactWindow) ?? window(variable);
  return tokens !== null && tokens < WINDOW ? tokens - 33_000 : null;
}

/** A Claude thread on Opus 5.5, its Providers page reading the fake MC's settings. */
async function openClaude(ctx: TurnWorld) {
  if (ctx.app) return;
  await openThread(ctx, undefined, {
    providers: [CLAUDE] as never,
    getServerConfig: async () =>
      ({ settings: DEFAULT_SERVER_SETTINGS, providers: [CLAUDE] }) as never,
  });
  const fixture = await turns(ctx);
  fixture.thread = {
    ...fixture.thread,
    modelSelection: { instanceId: "claudeAgent", model: "claude-opus-5-5" },
  };
  await sync(ctx);
}

/** Claude's turn reports its usage, with where the MC says it compacts. */
async function reportUsage(ctx: TurnWorld) {
  await openClaude(ctx);
  const fixture = await turns(ctx);
  const threshold = compactsAt(ctx);
  fixture.thread = { ...fixture.thread, activeProviderThreadId: "provider-thread-1" };
  fixture.providerThreads = [
    {
      id: "provider-thread-1",
      driver: "claudeAgent",
      providerInstanceId: "claudeAgent",
      providerSessionId: null,
      nativeThreadRef: null,
      status: "idle",
      contextUsage: {
        usedTokens: 120_000,
        maxTokens: WINDOW,
        ...(threshold !== null && { autoCompactThreshold: threshold }),
      },
      createdAt: DateTime.makeUnsafe(new Date(NOW_MS - 3_600_000)),
      updatedAt: DateTime.makeUnsafe(new Date(NOW_MS)),
    },
  ];
  await sync(ctx);
}

async function expectMeter(ctx: TurnWorld, reading: string) {
  const context = plain(hostState(ctx, "timeline").context);
  expect(context).toContain("1m");
  expect(context).toContain(reading);
  expect(await snapshot(ctx)).toContain(reading);
}

step(
  /^Claude is set to compact the conversation at ([\d,]+) tokens on a model with a larger window$/,
  (ctx: TurnWorld, size: string) =>
    saveInstance(ctx, { config: { autoCompactWindow: Number(size.replaceAll(",", "")) } }),
);

step(
  "Auto-compact after is blank and CLAUDE_CODE_AUTO_COMPACT_WINDOW is {int}",
  (ctx: TurnWorld, size: number) =>
    saveInstance(ctx, { environment: [{ name: VARIABLE, value: String(size) }] }),
);

step("CLAUDE_CODE_AUTO_COMPACT_WINDOW is {int}", (ctx: TurnWorld, size: number) =>
  saveInstance(ctx, { environment: [{ name: VARIABLE, value: String(size) }] }),
);

step(/^the user (?:looks at the context meter|checks Claude's context meter)$/, reportUsage);

step(
  /^it says the conversation compacts at about ([\d,]+) tokens$/,
  async (ctx: TurnWorld, size: string) => {
    const tokens = Number(size.replaceAll(",", ""));
    await expectMeter(ctx, `compacts at ${Math.round(tokens / 1_000)}k`);
  },
);

step("the compaction marker uses the {int} token window", async (ctx: TurnWorld, size: number) => {
  await expectMeter(ctx, `compacts at ${Math.round((size - 33_000) / 1_000)}k`);
});

step(
  "the user sets Auto-compact after to {int} and starts Claude",
  async (ctx: TurnWorld, size: number) => {
    await openClaude(ctx);
    await runPaletteCommand(ctx, "Providers");
    expect(sectionState(ctx).id).toBe("providers");
    await chooseRow(ctx, "Claude");
    await chooseRow(ctx, "Auto-compact after");
    await fillField(ctx, String(size));
    // Back to the thread, where Claude's turn reports its usage.
    await pressKey(ctx, "Escape");
    await pressKey(ctx, "Escape");
    await reportUsage(ctx);
  },
);

// Claude starts from the instance the MC saved, so its window is the saved setting.
step("Claude and the context meter both use {int} tokens", async (ctx: TurnWorld, size: number) => {
  expect(window(instance(ctx).config?.autoCompactWindow)).toBe(size);
  await expectMeter(ctx, `compacts at ${Math.round((size - 33_000) / 1_000)}k`);
});
