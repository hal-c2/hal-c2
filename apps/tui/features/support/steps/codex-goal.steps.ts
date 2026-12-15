// providers/codex.feature on the terminal client: Codex's own goal. `/goal` goes to the MC
// as the user typed it; the goal the MC publishes on the thread's provider thread shows at
// the end of the timeline with its state and objective, while the run Codex works toward
// it in stays Working. A goal the MC refuses fails the turn with its reason. The thread is
// the projection the MC sends (turnWorld.ts).
import { expect } from "bun:test";
import * as DateTime from "effect/DateTime";

import type { TuiComposerState } from "../../../src/host/composerState.ts";
import { step } from "../../steps.ts";
import { project, shell, thread as baseThread } from "../fakeClient.ts";
import { clickText, openThread, recorded, type ThreadWorld } from "../threadWorld.ts";
import {
  addItem,
  itemsOf,
  linesOf,
  NOW_MS,
  settleRun,
  shownItems,
  startRun,
  sync,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { paste, pressKey, settle, snapshot, typeText, type World } from "../world.ts";

/** The goal the MC's scenarios set (codex_goals_steps.exs). */
const OBJECTIVE = "ship the fix";

const composer = (ctx: World) => ctx.host!.state.get("composer") as TuiComposerState;
const time = (ms: number) => DateTime.makeUnsafe(new Date(ms));

interface GoalWorld extends TurnWorld {
  goalInput?: string;
  goalSent?: string;
  goalUpdates?: number;
}

/** The goal row's text, or null when the timeline shows none. */
function goalShown(ctx: ThreadWorld): string | null {
  const row = shownItems(ctx).find((item) => item.key === "goal");
  return row ? linesOf(row).join(" ") : null;
}

function expectGoal(ctx: ThreadWorld, title: string | null, objective = OBJECTIVE) {
  if (title === null) return expect(goalShown(ctx)).toBeNull();
  expect(goalShown(ctx)).toMatch(new RegExp(`^. ${title} · ${objective}`));
}

const working = (ctx: World) => composer(ctx).isRunning;

/** The provider thread's goal, as the MC publishes it. */
async function setGoal(ctx: GoalWorld, objective: string, status: string | null) {
  const fixture = await turns(ctx);
  ctx.goalUpdates = (ctx.goalUpdates ?? 0) + 1;
  fixture.providerThreads = [
    {
      id: "provider-thread-1",
      appThreadId: ctx.thread!.id,
      providerInstanceId: "codex",
      status: "idle",
      goal:
        status === null
          ? null
          : { objective, status, tokensUsed: 0, tokenBudget: null, timeUsedSeconds: 0 },
      updatedAt: time(NOW_MS + ctx.goalUpdates * 1000),
    },
  ];
  await sync(ctx);
}

/** A Codex thread whose provider thread already has a goal in `status`. */
async function codexThread(ctx: GoalWorld, status: string | null, objective = OBJECTIVE) {
  await openThread(ctx, {
    ...baseThread(),
    modelSelection: { instanceId: "codex", model: "gpt-5" },
  } as never);
  await setGoal(ctx, objective, status);
  expectGoal(ctx, status === null ? null : TITLES[status]!, objective);
}

const TITLES: Record<string, string> = {
  active: "Goal active",
  paused: "Goal paused",
  complete: "Goal complete",
};

/** Sends `text` from the prompt and checks the MC got it as typed: `/goal` is the MC's. */
async function sendToMc(ctx: GoalWorld, text: string, pasted = false) {
  const before = recorded(ctx, "sendReply").length;
  if (pasted) await paste(ctx, text);
  else await typeText(ctx, text);
  await pressKey(ctx, "Enter");
  await settle(ctx);
  const sent = recorded(ctx, "sendReply").slice(before);
  expect(sent).toHaveLength(1);
  expect(sent[0]![1]).toBe(text);
  ctx.goalSent = text;
}

/** The run the MC starts for `text`. */
async function beginRun(ctx: GoalWorld, text: string) {
  await startRun(ctx);
  const fixture = await turns(ctx);
  fixture.messages[fixture.messages.length - 1]!.text = text;
  await sync(ctx);
  expect(working(ctx)).toBe(true);
}

const askedTexts = (ctx: ThreadWorld) =>
  itemsOf(ctx, "message")
    .filter((item) => item.align === "right")
    .map((item) => linesOf(item).join("\n"));

step("the user sends {string} in a Codex thread", async (ctx: GoalWorld, input: string) => {
  // The goal the MC's scenario starts from for each command.
  const seeded =
    input === "/goal pause"
      ? "active"
      : ["/goal resume", "/goal clear", "/goal"].includes(input)
        ? "paused"
        : null;
  await codexThread(ctx, seeded);
  ctx.goalInput = input;
  await sendToMc(ctx, input);
  await beginRun(ctx, input);
});

step("the thread uses Codex's goal for it", async (ctx: GoalWorld) => {
  const input = ctx.goalInput!;
  switch (input) {
    case "/goal resume":
      await setGoal(ctx, OBJECTIVE, "active");
      return expectGoal(ctx, "Goal active");
    case "/goal pause":
      await setGoal(ctx, OBJECTIVE, "paused");
      await settleRun(ctx, "completed", 1);
      return expectGoal(ctx, "Goal paused");
    case "/goal clear":
      await setGoal(ctx, OBJECTIVE, null);
      await settleRun(ctx, "completed", 1);
      return expectGoal(ctx, null);
    case "/goal":
      await addItem(ctx, "assistant_message", { text: `Goal paused: ${OBJECTIVE}` });
      await settleRun(ctx, "completed", 1);
      expectGoal(ctx, "Goal paused");
      expect(await snapshot(ctx)).toContain(`Goal paused: ${OBJECTIVE}`);
      return;
    default: {
      const objective = input.replace(/^\/goal /, "");
      await setGoal(ctx, objective, "active");
      return expectGoal(ctx, "Goal active", objective);
    }
  }
});

step(
  "while a goal is active, Codex's follow-up turns stay in the same run and the thread stays Working",
  async (ctx: GoalWorld) => {
    const input = ctx.goalInput!;
    const continues =
      input === "/goal resume" || !["/goal pause", "/goal clear", "/goal"].includes(input);
    const runs = (await turns(ctx)).runs.length;
    if (!continues) {
      expect(working(ctx)).toBe(false);
      expect(runs).toBe(1);
      return;
    }
    const objective = input === "/goal resume" ? OBJECTIVE : input.replace(/^\/goal /, "");
    // Codex starts a turn of its own for the goal after each one ends: the same run,
    // which nothing ends in between.
    for (const n of [1, 2]) {
      await addItem(ctx, "assistant_message", { text: `Working toward the goal (${n})` });
      expect(await snapshot(ctx)).toContain(`Working toward the goal (${n})`);
      expect(working(ctx)).toBe(true);
      expect((await turns(ctx)).runs).toHaveLength(runs);
      expectGoal(ctx, "Goal active", objective);
    }
    expect(askedTexts(ctx).filter((text) => text.includes("Working toward"))).toEqual([]);
    // The last turn completes the goal and with it the run.
    await setGoal(ctx, objective, "complete");
    await settleRun(ctx, "completed", 30);
    expect(working(ctx)).toBe(false);
    expectGoal(ctx, "Goal complete", objective);
  },
);

step("a Codex thread is working toward a goal", async (ctx: GoalWorld) => {
  await codexThread(ctx, "active");
  await beginRun(ctx, `/goal ${OBJECTIVE}`);
  await addItem(ctx, "assistant_message", { text: "Working toward the goal (1)" });
});

step(
  "the run ends and Codex does not continue the goal within five seconds",
  async (ctx: GoalWorld) => {
    // The MC pauses the goal as the run ends (HalC2.Codex.ThreadRuntime).
    await setGoal(ctx, OBJECTIVE, "paused");
    await settleRun(ctx, "completed", 30);
  },
);

step("the goal shows as paused", async (ctx: GoalWorld) => {
  expectGoal(ctx, "Goal paused");
  expect(working(ctx)).toBe(false);
  expect(await snapshot(ctx)).toContain(`Goal paused · ${OBJECTIVE}`);
});

step("a turn Codex starts for it later is stopped", async (ctx: GoalWorld) => {
  // The MC stops the turn without recording a run: the thread stays as it was, and the
  // client asks nothing of the MC on its own.
  const sent = recorded(ctx, "sendReply").length;
  const runs = (await turns(ctx)).runs.length;
  await sync(ctx);
  expectGoal(ctx, "Goal paused");
  expect(working(ctx)).toBe(false);
  expect((await turns(ctx)).runs).toHaveLength(runs);
  expect(recorded(ctx, "sendReply")).toHaveLength(sent);
});

step("a Codex thread is working toward {string}", (ctx: GoalWorld, objective: string) =>
  codexThread(ctx, "active", objective),
);

step(
  /^the user sends "([^"]+)" with an objective of ([\d,]+) characters$/,
  async (ctx: GoalWorld, command: string, count: string) => {
    // Counted as Codex counts them: characters, not bytes.
    const text = `${command} ${"é".repeat(Number(count.replaceAll(",", "")))}`;
    await sendToMc(ctx, text, true);
    await beginRun(ctx, text);
  },
);

step(
  /^the turn fails saying the objective has ([\d,]+) characters and must be at most ([\d,]+)$/,
  async (ctx: GoalWorld, count: string, max: string) => {
    // HalC2.Codex.Goals.check's refusal: the run fails, and the thread's row reports it.
    const message =
      `The goal objective has ${count} characters; Codex takes at most ${max}. ` +
      "Shorten it and send /goal again. The current goal was not changed.";
    await settleRun(ctx, "failed", 1);
    ctx.fake!.emitShell(
      shell(
        [
          {
            id: ctx.thread!.id,
            projectId: ctx.thread!.projectId,
            title: ctx.thread!.title,
            updatedAt: "2026-09-23T10:00:00.000Z",
            session: { status: "error", lastError: message },
            latestTurn: null,
          },
        ] as never,
        [{ ...project, title: ctx.projectTitle ?? project.title }] as never,
      ),
    );
    await settle(ctx);
    expect(working(ctx)).toBe(false);
    const screen = (await snapshot(ctx)).replace(/\s+/g, " ");
    expect(screen).toContain(`${count} characters`);
    expect(screen).toContain(`at most ${max}`);
  },
);

step("the message stays in the thread", async (ctx: GoalWorld) => {
  const sent = ctx.goalSent!;
  const fixture = await turns(ctx);
  expect(fixture.messages.some((entry) => entry.text === sent && entry.role === "user")).toBe(true);
  expect(itemsOf(ctx, "message").some((item) => linesOf(item).join("").includes("/goal éé"))).toBe(
    true,
  );
});

step("the thread is still working toward {string}", async (ctx: GoalWorld, objective: string) => {
  expectGoal(ctx, "Goal active", objective);
  // Next to the refusal, which the user can dismiss.
  expect(await snapshot(ctx)).toContain(`Goal active · ${objective}`);
  await clickText(ctx, "dismiss");
  expectGoal(ctx, "Goal active", objective);
});
