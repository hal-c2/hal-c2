// composer/queue-and-steer.feature, "A goal command takes over the running turn on Codex and
// Claude", on the terminal client. The MC decides what a goal command does to the running
// turn: the TUI sends it as it sends any message, or steers with it from the queue, and shows
// the turn the MC stopped, the command running ahead of the queue, and the goal.
import { expect } from "bun:test";
import * as DateTime from "effect/DateTime";

import { step } from "../../steps.ts";
import { chooseCommand, clickText, palette } from "../threadUi.ts";
import { hostState, plain, recorded } from "../threadWorld.ts";
import {
  addItem,
  itemsOf,
  linesOf,
  NOW_MS,
  setThread,
  settleRun,
  startRun,
  sync,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { pressKey, settle, snapshot, typeText } from "../world.ts";
import { adopt, queueRun } from "./queue-steer.steps.ts";

interface GoalWorld extends TurnWorld {
  /** The turns a goal command stopped, in order. */
  stopped?: string[];
  /** The tokens the goal may spend. */
  budget?: number;
}

type Goal = {
  objective: string;
  status: string;
  tokensUsed?: number;
  tokenBudget?: number;
} | null;

const time = (ms: number) => DateTime.makeUnsafe(new Date(ms));

step("the thread runs on Codex", async (ctx: GoalWorld) => {
  await adopt(ctx);
});

/** The thread's working run, started when the scenario has none yet. */
async function working(ctx: GoalWorld): Promise<string> {
  const run = (await turns(ctx)).runs.find((entry) => entry.status === "running");
  return run ? String(run.id) : await startRun(ctx, 20, "running");
}

/** What the MC does with a goal command: `goalRun` runs next and names itself on the turn it stops. */
async function takeOver(ctx: GoalWorld, goalRun: string) {
  const { runs } = await turns(ctx);
  const active = runs.find((run) => run.status === "running")!;
  Object.assign(active, {
    status: "interrupted",
    completedAt: time(NOW_MS),
    steeredByRunId: goalRun,
  });
  Object.assign(
    runs.find((run) => run.id === goalRun)!,
    {
      status: "running",
      startedAt: time(NOW_MS),
      queuePosition: null,
    },
  );
  (ctx.stopped ??= []).push(String(active.id));
  await sync(ctx);
}

/** Types `text` and sends it: the first Enter picks the command its "/" opened, if any. */
async function send(ctx: GoalWorld, text: string) {
  const before = recorded(ctx, "sendReply").length;
  await typeText(ctx, text);
  await settle(ctx);
  await pressKey(ctx, "Enter");
  await settle(ctx);
  if (recorded(ctx, "sendReply").length === before) {
    await pressKey(ctx, "Enter");
    await settle(ctx);
  }
  const sent = recorded(ctx, "sendReply").slice(before);
  expect(sent.map((args) => args[1])).toEqual([text]);
  // As any message goes: neither queued on purpose nor a stop of the TUI's own.
  expect(sent[0]![6]).toBeUndefined();
}

const rowOf = (ctx: GoalWorld, text: string) =>
  itemsOf(ctx, "message").filter((item) => linesOf(item).some((row) => row.includes(text)));
const isQueued = (item: ReturnType<typeof rowOf>[number]) =>
  linesOf(item).some((row) => row.includes("⏸ queued"));

// The composer first, then the queue's "Send now" on the same command waiting in the queue. A
// HAL-C2 tool is the MC's alone.
step(
  /^the user sends "([^"]+)" from the composer, the queue's Steer or a HAL-C2 tool$/,
  async (ctx: GoalWorld, command: string) => {
    await adopt(ctx);
    await working(ctx);
    await queueRun(ctx, "later", 1, 5);
    ctx.fake!.override("sendReply", async (_thread: unknown, text: unknown) => {
      await takeOver(ctx, await queueRun(ctx, String(text), 1, 0));
    });
    await send(ctx, command);

    const active = await working(ctx);
    const queued = await queueRun(ctx, command, 2, 0);
    ctx.fake!.override("sendQueuedNow", async (_thread: unknown, run: unknown) => {
      await takeOver(ctx, String(run));
    });
    ctx.host!.dispatch("composer.queue.sendNow", { runId: queued });
    await settle(ctx);
    expect(recorded(ctx, "sendQueuedNow").map((args) => args.slice(1))).toEqual([[queued, active]]);
  },
);

step("the running turn stops", async (ctx: GoalWorld) => {
  await settle(ctx);
  expect(ctx.stopped).toHaveLength(2);
  // The MC stopped them: the user pressed no Stop, and is offered no Resume of one.
  expect(recorded(ctx, "interrupt")).toEqual([]);
  expect(hostState(ctx, "timeline").stopped).toBeNull();
});

step(
  /^"([^"]+)" runs next, ahead of the rest of the queue$/,
  async (ctx: GoalWorld, command: string) => {
    const sent = rowOf(ctx, command);
    expect(sent).toHaveLength(2);
    expect(sent.map(isQueued)).toEqual([false, false]);
    expect(rowOf(ctx, "later").map(isQueued)).toEqual([true]);
    expect(hostState(ctx, "composer").isRunning).toBe(true);
    expect(hostState(ctx, "timeline").working).not.toBeNull();
    expect(await snapshot(ctx)).toContain(command);
  },
);

// --- The goal's state in place of a reply ---------------------------------------------------

async function showGoal(ctx: GoalWorld, goal: Goal, driver = "codex") {
  const now = time(NOW_MS);
  await setThread(ctx, { activeProviderThreadId: "provider-thread-1" });
  (await turns(ctx)).providerThreads = [
    {
      id: "provider-thread-1",
      driver,
      providerInstanceId: driver,
      providerSessionId: null,
      nativeThreadRef: null,
      status: "idle",
      goal: goal && { tokensUsed: 0, tokenBudget: null, timeUsedSeconds: 0, ...goal },
      createdAt: now,
      updatedAt: now,
    },
  ];
  await sync(ctx);
}

/** The MC runs a command that is over at once, with `reply` when the agent has one. */
async function commandRun(ctx: GoalWorld, command: string, reply?: string) {
  await takeOver(ctx, await queueRun(ctx, command, 1, 0));
  if (reply) await addItem(ctx, "assistant_message", { text: reply, streaming: false });
  const run = (await turns(ctx)).runs.find((entry) => entry.status === "running")!;
  Object.assign(run, { status: "completed", completedAt: time(NOW_MS + 1000) });
  await sync(ctx);
}

const goalRows = (ctx: GoalWorld) => itemsOf(ctx, "goal").flatMap(linesOf);

step("the user sets a goal and later clears it", async (ctx: GoalWorld) => {
  await adopt(ctx);
  await working(ctx);
  ctx.fake!.override("sendReply", async (_thread: unknown, text: unknown) => {
    if (text === "/goal clear") {
      await showGoal(ctx, null);
      await commandRun(ctx, String(text));
    } else {
      await showGoal(ctx, { objective: "ship the fix", status: "active" });
      await takeOver(ctx, await queueRun(ctx, String(text), 1, 0));
    }
  });
  await send(ctx, "/goal ship the fix");
  expect(goalRows(ctx)).toEqual(["◎ Goal active · ship the fix"]);
  expect(await snapshot(ctx)).toContain("Goal active · ship the fix");
  await send(ctx, "/goal clear");
});

step("the thread shows the goal's state", async (ctx: GoalWorld) => {
  // Cleared, there is none to show.
  await settle(ctx);
  expect(goalRows(ctx)).toEqual([]);
  expect(await snapshot(ctx)).not.toContain("Goal active");
});

step(
  'no "Goal set", "Goal cleared" or "Goal paused" reply appears in the conversation',
  async (ctx: GoalWorld) => {
    const shown = itemsOf(ctx, "message").flatMap(linesOf).join("\n");
    expect(shown).toContain("/goal clear");
    expect(shown).not.toMatch(/Goal (set|cleared|paused)/);
  },
);

step(
  '"No goal set" still answers a goal command with nothing to act on',
  async (ctx: GoalWorld) => {
    await startRun(ctx, 0, "running");
    ctx.fake!.override("sendReply", async (_thread: unknown, text: unknown) => {
      await commandRun(ctx, String(text), "No goal set.");
    });
    await send(ctx, "/goal clear");
    expect(await snapshot(ctx)).toContain("No goal set.");
  },
);

// --- Clear and Resume -----------------------------------------------------------------------

const CLEAR = "✕ Clear goal";
const RESUME = "⧉ Resume goal";

/** The goal's controls, as the conversation and the palette offer them. */
async function offered(ctx: GoalWorld) {
  const drawn = (await snapshot(ctx)).split("\n");
  const has = (text: string) => drawn.some((row) => row.includes(text));
  await pressKey(ctx, "Ctrl+K");
  await settle(ctx);
  await typeText(ctx, "the goal");
  await settle(ctx);
  const titles = palette(ctx).rows.map((row) => plain(row.text));
  await pressKey(ctx, "Esc");
  await settle(ctx);
  const listed = (title: string) => titles.some((row) => row.includes(title));
  expect([listed("Clear the goal"), listed("Resume the goal")]).toEqual([has(CLEAR), has(RESUME)]);
  return { clear: has(CLEAR), resume: has(RESUME) };
}

/** What `press` has the client send to the thread, its draft left alone. */
async function sentBy(ctx: GoalWorld, press: () => Promise<void>) {
  const before = recorded(ctx, "sendReply").length;
  await press();
  await settle(ctx);
  expect(hostState(ctx, "composer").text).toBe("a note");
  return recorded(ctx, "sendReply")
    .slice(before)
    .map((args) => args[1]);
}

step("the agent is working toward a goal", async (ctx: GoalWorld) => {
  await adopt(ctx);
  await working(ctx);
  await showGoal(ctx, { objective: "ship the fix", status: "active" });
});

step("the user can clear the goal", async (ctx: GoalWorld) => {
  expect(hostState(ctx, "composer").isRunning).toBe(true);
  expect(await offered(ctx)).toEqual({ clear: true, resume: false });
  await typeText(ctx, "a note");
  const routes = [
    () => clickText(ctx, CLEAR),
    async () => {
      await pressKey(ctx, "Ctrl+X");
      await pressKey(ctx, "y");
    },
    () => chooseCommand(ctx, "Clear the goal"),
  ];
  for (const route of routes) expect(await sentBy(ctx, route)).toEqual(["/goal clear"]);
  // The MC decides what becomes of the turn.
  expect(recorded(ctx, "interrupt")).toEqual([]);
});

step("resuming a paused goal waits until the turn ends", async (ctx: GoalWorld) => {
  const resumeByKey = async () => {
    await pressKey(ctx, "Ctrl+X");
    await pressKey(ctx, "j");
  };
  await showGoal(ctx, { objective: "ship the fix", status: "paused" });
  expect(await offered(ctx)).toEqual({ clear: true, resume: false });
  expect(await sentBy(ctx, resumeByKey)).toEqual([]);

  await settleRun(ctx, "completed", 30);
  expect(await offered(ctx)).toEqual({ clear: true, resume: true });
  const routes = [
    () => clickText(ctx, RESUME),
    resumeByKey,
    () => chooseCommand(ctx, "Resume the goal"),
  ];
  for (const route of routes) expect(await sentBy(ctx, route)).toEqual(["/goal resume"]);

  // Claude has no way to go on with a goal, and a finished one has nowhere to go.
  await showGoal(ctx, { objective: "ship the fix", status: "paused" }, "claudeAgent");
  expect(await offered(ctx)).toEqual({ clear: true, resume: false });
  await showGoal(ctx, { objective: "ship the fix", status: "complete" });
  expect(await offered(ctx)).toEqual({ clear: true, resume: false });
});

// --- What the goal spent --------------------------------------------------------------------

const count = (digits: string) => Number(digits.replaceAll(",", ""));

step(
  /^the agent is working toward a goal with a budget of ([\d,]+) tokens$/,
  async (ctx: GoalWorld, budget: string) => {
    await adopt(ctx);
    await working(ctx);
    ctx.budget = count(budget);
  },
);

step(/^the goal has used ([\d,]+) tokens$/, async (ctx: GoalWorld, used: string) => {
  await showGoal(ctx, {
    objective: "ship the fix",
    status: "active",
    tokensUsed: count(used),
    tokenBudget: ctx.budget!,
  });
});

step(/^the goal reads "([^"]+)"$/, async (ctx: GoalWorld, words: string) => {
  expect(goalRows(ctx)).toEqual([`◎ Goal active · ship the fix · ${words}`]);
  expect(await snapshot(ctx)).toContain(`· ${words}`);
});
