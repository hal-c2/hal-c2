// Steps for the Cursor scenarios of providers/cursor.feature (@shared): a free-plan
// account's rejection, a counting search's per-file counts, a subagent card's reasoning
// effort and the context fill.
import { expect } from "bun:test";
import * as DateTime from "effect/DateTime";

import { step } from "../../steps.ts";
import { snapshot } from "../world.ts";
import { hostState, plain, settle } from "../threadWorld.ts";
import {
  addItem,
  lastOf,
  linesOf,
  NOW_MS,
  startRun,
  sync,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { runPaletteCommand } from "./controls.steps.ts";
import {
  chooseRow,
  connected,
  fixture,
  mc,
  pageText,
  sectionState,
  type SettingsWorld,
} from "../settingsWorld.ts";

// --- a free-plan account --------------------------------------------------------------

const PAID_PLAN =
  "Cursor needs a paid Cursor plan: this account is on the free plan, so it was not kept.";

step("the user signs in to Cursor with a free-plan account", (ctx: SettingsWorld) => {
  const entry = {
    instanceId: "cursor",
    driver: "cursor",
    displayName: "Cursor",
    enabled: true,
    auth: { status: "unauthenticated" },
    models: [],
  };
  fixture(ctx).local.providers = [entry];
  const watchers = new Set<(state: never) => void>();
  // The MC turns the account away, says so on the status entry and in the sign-in, and keeps nothing.
  mc(ctx).on("provider.auth.start", () => {
    Object.assign(entry, { status: "error", message: PAID_PLAN });
    for (const push of watchers) {
      push({ instanceId: "cursor", phase: "failed", message: PAID_PLAN } as never);
    }
    return {};
  });
  mc(ctx).providerAuth = (_instanceId, onState) => {
    watchers.add(onState);
    return () => watchers.delete(onState);
  };
});

step("Cursor rejects the account", async (ctx: SettingsWorld) => {
  await connected(ctx);
  await runPaletteCommand(ctx, "Providers");
  expect(sectionState(ctx).id).toBe("providers");
  await chooseRow(ctx, "Cursor");
  await chooseRow(ctx, "Sign in to Cursor");
});

step("Cursor's status and the sign-in say a paid Cursor plan is needed", (ctx: SettingsWorld) => {
  const text = pageText(ctx).replace(/\s+/g, " ");
  // Once from the status entry the page reloaded, once from the sign-in's own words.
  expect(text.split("paid Cursor plan").length - 1).toBeGreaterThanOrEqual(2);
});

step("the rejected sign-in is not kept", (ctx: SettingsWorld) => {
  const text = pageText(ctx);
  expect(text).not.toContain("signed in");
  expect(text).toContain("Sign in to Cursor");
});

// --- a counting search ----------------------------------------------------------------

step("Cursor counts the matches of a text search across files", async (ctx: TurnWorld) => {
  await startRun(ctx);
  await addItem(ctx, "file_search", {
    pattern: "TODO",
    results: [
      { fileName: "a.ex", preview: "1 match" },
      { fileName: "b.ex", preview: "3 matches" },
    ],
  });
});

const countRow = (ctx: TurnWorld, file: string) =>
  linesOf(lastOf(ctx, "work")).find((row) => row.includes(file));

step("a file with one match says {string}", async (ctx: TurnWorld, reading: string) => {
  expect(countRow(ctx, "a.ex")).toContain(`a.ex  ${reading}`);
  expect(await snapshot(ctx)).toContain(reading);
});

step("a file with three matches says {string}", (ctx: TurnWorld, reading: string) => {
  expect(countRow(ctx, "b.ex")).toContain(`b.ex  ${reading}`);
});

// --- a subagent's reasoning effort -----------------------------------------------------

const CHILD = { id: "thread-cursor-child", title: "Cursor helper" };

async function startSubagent(ctx: TurnWorld, child: Record<string, unknown>) {
  await turns(ctx);
  const current = ctx.fake!.latestShell();
  const parent = current.threads[0]!;
  ctx.fake!.emitShell({
    ...current,
    threads: [
      {
        ...parent,
        modelSelection: {
          instanceId: "cursor",
          model: "gpt-5",
          options: [{ id: "reasoning_effort", value: "high" }],
        },
      },
      {
        ...parent,
        ...CHILD,
        ...child,
        lineage: {
          rootThreadId: parent.id,
          parentThreadId: parent.id,
          relationshipToParent: "subagent",
        },
      },
    ],
  } as never);
  await settle();
  await startRun(ctx);
  await addItem(ctx, "subagent", {
    subagentId: "task-1",
    origin: "app_owned",
    driver: "cursor",
    providerInstanceId: "cursor",
    childThreadId: CHILD.id,
    title: CHILD.title,
    prompt: "write the tax tests",
    result: null,
    status: "running",
  });
}

step("Cursor starts a subagent with high reasoning effort", async (ctx: TurnWorld) => {
  await startSubagent(ctx, {
    modelSelection: {
      instanceId: "cursor",
      model: "gpt-5",
      options: [{ id: "reasoning_effort", value: "high" }],
    },
  });
});

step(
  "Cursor starts a subagent on another model than its high-effort parent",
  async (ctx: TurnWorld) => {
    await startSubagent(ctx, { modelSelection: { instanceId: "cursor", model: "composer-2" } });
  },
);

step("the user looks at the subagent's card", async (ctx: TurnWorld) => {
  expect(await snapshot(ctx)).toContain(CHILD.title);
});

const cardRow = (ctx: TurnWorld) =>
  linesOf(lastOf(ctx, "work")).find((row) => row.includes(CHILD.title)) ?? "";

step("the card reads the effort {string}", (ctx: TurnWorld, effort: string) => {
  expect(cardRow(ctx)).toContain(`${effort} effort`);
});

step("the card names no effort", (ctx: TurnWorld) => {
  expect(cardRow(ctx)).not.toMatch(/effort/i);
});

// --- token usage and context fill -------------------------------------------------------

step("a Cursor turn reports token counts and the model's context limit", async (ctx: TurnWorld) => {
  const fixture = await turns(ctx);
  fixture.thread = { ...fixture.thread, activeProviderThreadId: "provider-thread-1" };
  fixture.providerThreads = [
    {
      id: "provider-thread-1",
      driver: "cursor",
      providerInstanceId: "cursor",
      providerSessionId: null,
      nativeThreadRef: null,
      status: "idle",
      contextUsage: { usedTokens: 9150, maxTokens: 200000 },
      createdAt: DateTime.makeUnsafe(new Date(NOW_MS - 3_600_000)),
      updatedAt: DateTime.makeUnsafe(new Date(NOW_MS)),
    },
  ];
  // The totals the MC records on the turn (acp/thread_runtime.ex prompt_usage).
  fixture.providerTurns = [
    {
      id: "provider-turn-1",
      providerThreadId: "provider-thread-1",
      nodeId: "node-1",
      runAttemptId: null,
      nativeTurnRef: null,
      ordinal: 1,
      status: "completed",
      startedAt: null,
      completedAt: null,
      tokenUsage: {
        usedTokens: 9150,
        maxTokens: 200000,
        inputTokens: 1200,
        cachedInputTokens: 7900,
        outputTokens: 340,
        updatedAt: new Date(NOW_MS).toISOString(),
      },
    },
  ];
  await sync(ctx);
});

step("the user checks the thread's usage", async (ctx: TurnWorld) => {
  await settle();
});

step(
  "the user sees the token totals and how much of the context window is in use",
  async (ctx: TurnWorld) => {
    const meter = plain(hostState(ctx, "timeline").context);
    expect(meter).toContain("9.2k/200k");
    expect(meter).toContain("5%");
    expect(meter).toContain("in 1.2k");
    expect(meter).toContain("cached 7.9k");
    expect(meter).toContain("out 340");
    expect(await snapshot(ctx)).toContain("9.2k/200k");
  },
);
