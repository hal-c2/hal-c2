// Steps for the Rule "A fallback model for new threads when the default is out of usage"
// (providers/usage-limits.feature, @shared): the composer's notice on a new thread, the way
// back to the default, and the setting, against the fake MC of fallbackWorld.ts.
import { expect } from "bun:test";
import type { ModelSelection, OrchestrationThread, ScheduledTask } from "@hal-c2/contracts";

import { objectRows } from "../design.ts";
import {
  addThread,
  emitRows,
  fallbackMc,
  type FallbackWorld,
  GPT55,
  HAIKU,
  inHours,
  openFallback,
  SOL,
} from "../fallbackWorld.ts";
import { chooseRow, pageText, sectionState } from "../settingsWorld.ts";
import { plan } from "../threadWorld.ts";
import { chooseCommand, selectThread } from "../threadUi.ts";
import { clickObject, findObject, pressKey, settle } from "../world.ts";
import { step } from "../../steps.ts";
import { callsTo, composer, typeIntoPrompt } from "./composer.steps.ts";
import { chooseInPicker, runPaletteCommand } from "./controls.steps.ts";

interface RuleWorld extends FallbackWorld {
  /** Each new thread the user started after dismissing: its model, and the notice drawn. */
  started?: Array<{ model: string | null; notice: string }>;
  /** The model the case's thread must keep. */
  kept?: ModelSelection;
  /** The thread that must keep it; none while it is still the prompt's draft. */
  keptBy?: string;
}

const NAMED: Record<string, ModelSelection> = { "GPT-6.1 Sol": SOL, Haiku: HAIKU };

/** The notice as drawn, its rows joined; "" when it is not on screen. */
async function drawnNotice(ctx: RuleWorld): Promise<string> {
  await settle(ctx);
  if (!findObject(ctx, "composerFallback").get("visible")) return "";
  return (await objectRows(ctx, "composerFallback"))
    .join(" ")
    .replace(/[│\s]+/g, " ")
    .trim();
}

const newThread = async (ctx: RuleWorld) => {
  await pressKey(ctx, "Ctrl+N");
  await settle(ctx);
};

const usageLeft = async (ctx: RuleWorld, spentUntil: string | null | undefined) => {
  if (spentUntil === undefined) fallbackMc(ctx).spent.delete("codex");
  else fallbackMc(ctx).spent.set("codex", spentUntil);
  if (ctx.app) await emitRows(ctx);
};

const selected = (ctx: RuleWorld) => ({
  instanceId: composer(ctx).selectedInstanceId,
  model: composer(ctx).selectedModel,
});

/** What the thread is made on when the prompt is sent. */
async function sentModel(ctx: RuleWorld): Promise<ModelSelection> {
  await typeIntoPrompt(ctx, "Build the cart");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  const call = callsTo(ctx, "createThread").at(-1);
  expect(call, "no thread was made").toBeDefined();
  return (call!.args[0] as { modelSelection: ModelSelection }).modelSelection;
}

async function fellBack(ctx: RuleWorld): Promise<void> {
  await usageLeft(ctx, inHours(2));
  await newThread(ctx);
  expect(selected(ctx)).toMatchObject(HAIKU);
  expect(await drawnNotice(ctx)).toContain("Codex is out of usage");
}

// --- the environment ---------------------------------------------------------------------

step("the environment's default model is Codex {string}", (ctx: RuleWorld, model: string) => {
  fallbackMc(ctx).settings.defaultModelSelection = NAMED[model];
});

step(
  "the fallback model in Settings > Threads is Claude {string}",
  async (ctx: RuleWorld, model: string) => {
    fallbackMc(ctx).settings.fallbackModelSelection = NAMED[model];
    await openFallback(ctx);
  },
);

step("Codex reports its session limit 100% used", (ctx: RuleWorld) => usageLeft(ctx, inHours(2)));

// The page says what is stored, so a write that never left would show here.
step("the fallback model is set to none", async (ctx: RuleWorld) => {
  await runPaletteCommand(ctx, "Fallback model");
  await chooseRow(ctx, "Fallback model");
  await chooseRow(ctx, "None");
  expect(fallbackMc(ctx).settings.fallbackModelSelection).toBeNull();
  await leaveSettings(ctx);
});

const leaveSettings = async (ctx: RuleWorld) => {
  await pressKey(ctx, "Escape");
  await settle(ctx);
  expect(sectionState(ctx).id).toBeNull();
};

// --- opening on the fallback ---------------------------------------------------------------

step("the user starts a new thread without choosing a model", newThread);

step("the composer has Claude {string} selected", async (ctx: RuleWorld, model: string) => {
  expect(selected(ctx)).toMatchObject(NAMED[model]!);
  expect((await objectRows(ctx, "composerDock")).join("\n")).toContain(`model ${model}`);
});

step(
  "a notice says the default is out of usage and the fallback is used instead",
  async (ctx: RuleWorld) => {
    const notice = await drawnNotice(ctx);
    expect(notice).toContain("Using Haiku: Codex is out of usage · resets 2:00 PM");
    expect(notice).toContain("[Use GPT-6.1 Sol]");
    // What it says is what happens.
    expect(await sentModel(ctx)).toMatchObject(HAIKU);
  },
);

// --- the way back to the default -----------------------------------------------------------

step("a new thread fell back to Claude {string}", fellBack);

step("the user chooses to use {string} from the notice", async (ctx: RuleWorld, model: string) => {
  expect(await drawnNotice(ctx)).toContain(`[Use ${model}]`);
  await clickObject(ctx, "composerFallbackUse");
  await settle(ctx);
});

step("the composer has Codex {string} selected", async (ctx: RuleWorld, model: string) => {
  expect(selected(ctx)).toMatchObject(NAMED[model]!);
  // The MC's next push of the row, still on the fallback, does not take it back.
  await emitRows(ctx);
  expect(selected(ctx)).toMatchObject(NAMED[model]!);
});

step("the notice is gone", async (ctx: RuleWorld) => {
  expect(await drawnNotice(ctx)).toBe("");
  // Sent as the user's own model: left out, the MC would fall back again.
  expect(await sentModel(ctx)).toMatchObject(SOL);
});

// --- dismissing it -------------------------------------------------------------------------

step("the user dismissed the fallback notice", async (ctx: RuleWorld) => {
  await fellBack(ctx);
  await clickObject(ctx, "composerFallbackDismiss");
  await settle(ctx);
  expect(await drawnNotice(ctx)).toBe("");
});

step("the user starts another new thread, or the client restarts", async (ctx: RuleWorld) => {
  const started = (ctx.started = [] as NonNullable<RuleWorld["started"]>);
  const start = async () => {
    await newThread(ctx);
    started.push({ model: selected(ctx).model, notice: await drawnNotice(ctx) });
  };
  await sentModel(ctx);
  // A later reading of the same window names a slightly other time.
  await usageLeft(ctx, new Date(Date.parse(inHours(2)) + 1_250).toISOString());
  await start();
  await openFallback(ctx);
  await start();
});

step("the fallback model is still selected and the notice stays hidden", (ctx: RuleWorld) => {
  const hidden = { model: HAIKU.model, notice: "" };
  expect(ctx.started).toEqual([hidden, hidden]);
});

step(
  "the notice returns once the window resets and the default is out of usage again",
  async (ctx: RuleWorld) => {
    ctx.nowMs = Date.parse(inHours(2.1));
    await usageLeft(ctx, undefined);
    expect(selected(ctx)).toMatchObject(SOL);
    expect(await drawnNotice(ctx)).toBe("");
    await usageLeft(ctx, inHours(7));
    expect(selected(ctx)).toMatchObject(HAIKU);
    expect(await drawnNotice(ctx)).toContain("Codex is out of usage · resets 7:00 PM");
  },
);

// --- a model chosen another way ------------------------------------------------------------

step("the user picked {string} in the composer", async (ctx: RuleWorld, model: string) => {
  await newThread(ctx);
  expect(await drawnNotice(ctx)).not.toBe("");
  await pressKey(ctx, "Ctrl+Shift+M");
  await chooseInPicker(ctx, model);
  ctx.kept = NAMED[model]!;
});

// The terminal's thread made from another: a plan implemented in a new one. The default is
// GPT-6.1 Sol, so the planning thread's GPT-5.5 can only have come from it.
step(
  "the new thread carries its model over from the thread it came from",
  async (ctx: RuleWorld) => {
    const planned = {
      ...fallbackMc(ctx).threads[0]!,
      modelSelection: GPT55,
      interactionMode: "plan",
      proposedPlans: [plan("plan-1", "# Add a tax line", 10)],
    } as OrchestrationThread;
    fallbackMc(ctx).threads[0] = planned;
    ctx.fake!.emitThread(planned);
    await emitRows(ctx);
    await chooseCommand(ctx, "Implement plan in a new thread");
    await settle(ctx);
    ctx.kept = GPT55;
    ctx.keptBy = "t2";
  },
);

step("a thread is already running on Codex", async (ctx: RuleWorld) => {
  const running = {
    ...fallbackMc(ctx).threads[0]!,
    session: { status: "running" },
  } as unknown as OrchestrationThread;
  fallbackMc(ctx).threads[0] = running;
  ctx.fake!.emitThread(running);
  await emitRows(ctx);
  ctx.kept = SOL;
  ctx.keptBy = "t1";
});

step("a scheduled task runs with its stored model", async (ctx: RuleWorld) => {
  const task = {
    id: "task-1",
    title: "Nightly triage",
    prompt: "Triage the new issues",
    projectId: "p1",
    enabled: true,
    modelSelection: GPT55,
    schedule: { type: "interval", everyMs: 3_600_000 },
    workspaceStrategy: { type: "root" },
    threadId: null,
    runCount: 0,
    lastRunStatus: "never",
    lastRunError: null,
    nextRunAt: inHours(3),
  } as unknown as ScheduledTask;
  const server = ctx.fake!.settings;
  server.on("scheduledTasks.list", () => ({ tasks: [task] }));
  server.onScheduledTasksSubscribe = () => server.emitScheduledTasks([task]);
  // The MC starts the thread on what the task stores, whatever else the client sent.
  server.on("scheduledTasks.runNow", (payload) => {
    expect(payload).toEqual({ id: "task-1" });
    addThread(ctx, { id: "t2", title: task.title, modelSelection: task.modelSelection });
    return { task };
  });
  await runPaletteCommand(ctx, "Scheduled Tasks");
  await chooseRow(ctx, task.title);
  await chooseRow(ctx, "Run now");
  while (sectionState(ctx).id !== null) {
    await pressKey(ctx, "Escape");
    await settle(ctx);
  }
  await selectThread(ctx, task.title);
  ctx.kept = GPT55;
  ctx.keptBy = "t2";
});

const KEPT =
  /^the thread keeps (Codex "GPT-6\.1 Sol"|the carried model|Codex|the stored model) and no fallback notice is shown$/;
step(KEPT, async (ctx: RuleWorld) => {
  await settle(ctx);
  expect(selected(ctx)).toMatchObject(ctx.kept!);
  expect(await drawnNotice(ctx)).toBe("");
  if (ctx.keptBy === undefined) {
    expect(await sentModel(ctx)).toMatchObject(ctx.kept!);
    return;
  }
  // The thread open is the one the case is about, and it is still on that model.
  expect(ctx.host!.state.get("page")).toMatchObject({ threadId: ctx.keptBy });
  expect(ctx.fake!.currentThread(ctx.keptBy)!.modelSelection).toMatchObject(ctx.kept!);
  expect(callsTo(ctx, "setModelSelection")).toEqual([]);
});

step(
  "the thread opens on Codex {string} and no fallback notice is shown",
  async (ctx: RuleWorld, model: string) => {
    expect(selected(ctx)).toMatchObject(NAMED[model]!);
    expect(await drawnNotice(ctx)).toBe("");
    expect(await sentModel(ctx)).toMatchObject(NAMED[model]!);
  },
);

// --- its effort ----------------------------------------------------------------------------

step(
  "the user sets the fallback model's effort to high in Settings > Threads",
  async (ctx: RuleWorld) => {
    await runPaletteCommand(ctx, "Fallback model");
    await chooseRow(ctx, "Effort");
    await chooseRow(ctx, "High");
    expect(pageText(ctx)).toMatch(/Effort.*High/);
    await leaveSettings(ctx);
  },
);

step("the composer has Claude {string} at high effort", async (ctx: RuleWorld, model: string) => {
  expect(selected(ctx)).toMatchObject(NAMED[model]!);
  expect(composer(ctx).options.find((option) => option.id === "effort")?.value).toBe("high");
  expect(await sentModel(ctx)).toEqual({
    ...NAMED[model]!,
    options: [{ id: "effort", value: "high" }],
  } as ModelSelection);
});

step("no effort control is offered while the fallback model is none", async (ctx: RuleWorld) => {
  await runPaletteCommand(ctx, "Fallback model");
  expect(pageText(ctx)).toContain("Effort");
  await chooseRow(ctx, "Fallback model");
  await chooseRow(ctx, "None");
  expect(pageText(ctx)).toMatch(/Fallback model.*None/);
  expect(fallbackMc(ctx).settings.fallbackModelSelection).toBeNull();
  expect(pageText(ctx)).not.toContain("Effort");
});
