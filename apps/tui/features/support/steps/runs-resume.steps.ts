// mc/orchestration/runs.feature, the resume group: Resume on a stopped turn, a turn start
// the MC could not record, and the run clock across a steer, as the terminal client shows
// them. The thread is the projection the MC sends (turnWorld.ts); Resume answers the way
// the MC does (a refusal, or the stopped run's request sent again on a new run).
import { expect } from "bun:test";
import { DEFAULT_SERVER_SETTINGS } from "@hal-c2/contracts";
import * as DateTime from "effect/DateTime";

import type { TuiComposerState } from "../../../src/host/composerState.ts";
import type { TimelineState } from "../../../src/host/timelineState.ts";
import { step } from "../../steps.ts";
import { objectRows } from "../design.ts";
import { PROVIDERS, thread } from "../fakeClient.ts";
import { hostState, openThread, plain, recorded, type ThreadWorld } from "../threadWorld.ts";
import {
  addItem,
  linesOf,
  NOW_MS,
  settleRun,
  shownItems,
  startRun,
  sync,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { pressKey, settle, snapshot, typeText, type World } from "../world.ts";
import { runPaletteCommand } from "./controls.steps.ts";

const time = (ms: number) => DateTime.makeUnsafe(new Date(ms));
const composer = (ctx: World) => ctx.host!.state.get("composer") as TuiComposerState;
const timeline = (ctx: World) => ctx.host!.state.get("timeline") as TimelineState;
const status = (ctx: World) => ctx.host!.state.get("status") as { text: string; kind: string };
const userMessages = (ctx: ThreadWorld) =>
  shownItems(ctx).filter((item) => item.kind === "message" && item.align === "right");
const shownLines = (ctx: ThreadWorld) => shownItems(ctx).flatMap(linesOf);

const REQUEST = "Add tax to the cart";
const DRAFT = "Then round the totals";
const REFUSAL = "This provider cannot resume without a new message. Send a message to continue.";

/** The user stopped the thread's turn: its run is interrupted and nothing runs. */
async function stoppedTurn(ctx: TurnWorld, accepted: boolean) {
  await startRun(ctx, 30, accepted ? "running" : "starting");
  if (accepted) await addItem(ctx, "assistant_message", { id: "answer-1", text: "Reading cart" });
  await settleRun(ctx, "interrupted", 5);
  // The thread offers the way back in where the turn stopped.
  const stopped = timeline(ctx).stopped;
  expect(stopped).not.toBeNull();
  expect((await objectRows(ctx, "stopped")).join("\n")).toContain("^X r resume");
  expect(hostState(ctx, "timeline").working).toBeNull();
  // What the user had started writing next stays theirs.
  await typeText(ctx, DRAFT);
  expect(composer(ctx).text).toBe(DRAFT);
}

// --- Resume -------------------------------------------------------------------------------

step(
  "a stopped thread has no unsent request and its provider lacks native resume",
  async (ctx: TurnWorld) => {
    await stoppedTurn(ctx, true);
    // The provider had the request: the MC refuses, naming why.
    ctx.fake!.override("resumeRun", async () => {
      throw new Error(REFUSAL);
    });
  },
);

step(
  "a provider never accepted the request before the user stopped the turn",
  async (ctx: TurnWorld) => {
    await stoppedTurn(ctx, false);
    // As the MC answers: the stopped run's request goes again, as a "Resumed thread"
    // notification on a new run that starts.
    ctx.fake!.override("resumeRun", async () => {
      const fixture = await turns(ctx);
      const original = fixture.messages.find((message) => message.runId === "run-1")!;
      await startRun(ctx, 0);
      const resumed = fixture.messages.at(-1)!;
      Object.assign(resumed, {
        text: original.text,
        resumedRunId: "run-1",
        notification: {
          source: { kind: "system" },
          outcome: "updated",
          summary: "Resumed thread",
        },
      });
      await addItem(ctx, "notification", {
        id: "resumed",
        source: { kind: "system" },
        outcome: "updated",
        summary: "Resumed thread",
      });
    });
  },
);

// From the command palette; the refusal scenario then asks again with ^X r.
step("the user chooses Resume", async (ctx: TurnWorld) => {
  await runPaletteCommand(ctx, "Resume");
  await ctx.host!.settled();
  await settle(ctx);
});

step("the user sees why resume is unavailable and no message is added", async (ctx: TurnWorld) => {
  expect(recorded(ctx, "resumeRun")).toEqual([["t1", "run-1"]]);
  expect(status(ctx)).toMatchObject({ text: REFUSAL, kind: "error" });
  // In full in the prompt, where the status line clips it.
  expect((composer(ctx) as unknown as { notice: string }).notice).toBe(REFUSAL);
  expect((await objectRows(ctx, "composerNotice")).join("\n")).toContain("⚠ This provider");
  // Nothing was added: one user turn, no new run, and the draft is untouched.
  expect(userMessages(ctx)).toHaveLength(1);
  expect(ctx.turns!.runs).toHaveLength(1);
  expect(shownLines(ctx).join("\n")).not.toContain("Resumed thread");
  expect(recorded(ctx, "sendReply")).toEqual([]);
  expect(composer(ctx).text).toBe(DRAFT);
  // Still stopped, so Resume is still offered, and ^X r asks again.
  expect(timeline(ctx).stopped).not.toBeNull();
  await pressKey(ctx, "Ctrl+X");
  await pressKey(ctx, "r");
  await ctx.host!.settled();
  await settle(ctx);
  expect(recorded(ctx, "resumeRun")).toEqual([
    ["t1", "run-1"],
    ["t1", "run-1"],
  ]);
});

step(
  "the composer retains the original request and the provider receives it",
  async (ctx: TurnWorld) => {
    // Resume sent no text of its own: the MC sends the stopped run's request.
    expect(recorded(ctx, "resumeRun")).toEqual([["t1", "run-1"]]);
    expect(recorded(ctx, "sendReply")).toEqual([]);
    expect(composer(ctx).text).toBe(DRAFT);
    const fixture = ctx.turns!;
    expect(fixture.messages.find((message) => message.runId === "run-2")).toMatchObject({
      text: REQUEST,
      resumedRunId: "run-1",
    });
    // The timeline says it resumed, once, and the original request is not repeated.
    const resumed = shownLines(ctx).filter((line) => line.includes("Resumed thread"));
    expect(resumed).toHaveLength(1);
    expect(userMessages(ctx)).toHaveLength(1);
    // The new run is at work and Resume is no longer offered.
    expect(ctx.thread!.latestTurn).toMatchObject({ turnId: "run-2", state: "running" });
    expect(hostState(ctx, "timeline").working).not.toBeNull();
    expect(timeline(ctx).stopped).toBeNull();
    const screen = await snapshot(ctx);
    expect(screen).toContain("Resumed thread");
    expect(screen).not.toContain("■ Stopped");
  },
);

// --- Native resume (claude.feature, codex.feature and opencode.feature in providers/) -------

const NAMES: Record<string, string> = { claude: "Claude", codex: "Codex", opencode: "OpenCode" };

/** A stopped turn the provider had taken, resumed as the MC does it: a run with no text. */
async function resumesNatively(ctx: TurnWorld, instanceId: string, model: string) {
  const provider = {
    ...PROVIDERS.find((entry) => entry.instanceId === instanceId),
    instanceId,
    driver: instanceId,
    displayName: NAMES[instanceId],
    enabled: true,
    models: [{ slug: model, name: model, isCustom: false, capabilities: null }],
    resumesStoppedTurns: true,
  };
  await openThread(ctx, { ...thread(), modelSelection: { instanceId, model } } as never, {
    getServerConfig: async () =>
      ({ settings: DEFAULT_SERVER_SETTINGS, providers: [provider] }) as never,
  });
  await stoppedTurn(ctx, true);
  expect(plain(timeline(ctx).stopped!.text)).toContain("Resume continues the turn.");
  ctx.fake!.override("resumeRun", async () => {
    const fixture = await turns(ctx);
    await startRun(ctx, 0);
    Object.assign(fixture.messages.at(-1)!, {
      text: "",
      resumedRunId: "run-1",
      notification: {
        source: { kind: "system" },
        outcome: "updated",
        summary: "Resumed thread",
      },
    });
    await addItem(ctx, "notification", {
      id: "resumed",
      source: { kind: "system" },
      outcome: "updated",
      summary: "Resumed thread",
    });
  });
  await runPaletteCommand(ctx, "Resume");
  await ctx.host!.settled();
  await settle(ctx);
}

/** The turn went on by itself: nothing was sent, and the user's one message stands alone. */
async function wentOnWithoutAMessage(ctx: TurnWorld) {
  expect(recorded(ctx, "resumeRun")).toEqual([["t1", "run-1"]]);
  expect(recorded(ctx, "sendReply")).toEqual([]);
  expect(composer(ctx).text).toBe(DRAFT);
  expect(userMessages(ctx)).toHaveLength(1);
  const lines = shownLines(ctx);
  expect(lines.filter((line) => line.includes("Resumed thread"))).toHaveLength(1);
  expect(lines.join("\n")).not.toContain("interrupted by user");
  expect(ctx.thread!.latestTurn).toMatchObject({ turnId: "run-2", state: "running" });
  expect(hostState(ctx, "timeline").working).not.toBeNull();
  expect(timeline(ctx).stopped).toBeNull();
  expect(await snapshot(ctx)).toContain("Resumed thread");
}

step(
  "the user resumes an interrupted Claude turn whose input was accepted",
  async (ctx: TurnWorld) => resumesNatively(ctx, "claude", "opus"),
);

step(
  "Claude continues from the last valid history entry without interruption markers or another user message",
  wentOnWithoutAMessage,
);

step("the user resumes a stopped OpenCode turn whose input was accepted", async (ctx: TurnWorld) =>
  resumesNatively(ctx, "opencode", "anthropic/claude-opus-5-6"),
);

step("OpenCode continues its saved session with an empty prompt", wentOnWithoutAMessage);

step("the user resumes a stopped Codex turn whose input was accepted", async (ctx: TurnWorld) =>
  resumesNatively(ctx, "codex", "gpt-5.4"),
);

step("Codex continues its saved session with an empty prompt", wentOnWithoutAMessage);

// --- A turn start the MC could not record ---------------------------------------------------

const QUEUED = "Round the totals";

const TURN_FAILED = {
  id: "start-failed",
  status: "failed",
  title: "Turn failed to start",
  failure: {
    class: "provider_error",
    code: "turn_start_failed",
    message: "database is locked",
    retryable: true,
  },
};

/** A turn stuck in "starting": the thread shows it at work. */
async function stuckStarting(ctx: TurnWorld) {
  await startRun(ctx, 20, "starting");
  expect(ctx.thread!.session).toMatchObject({ status: "starting" });
  expect(hostState(ctx, "timeline").working).not.toBeNull();
}

/** Once storage answers, the MC fails the run that never started, with one error. */
async function failStart(ctx: TurnWorld) {
  const fixture = await turns(ctx);
  const run = fixture.runs[0]!;
  fixture.created += 1;
  fixture.items.push({
    threadId: ctx.thread!.id,
    runId: run.id,
    nodeId: null,
    providerThreadId: null,
    providerTurnId: null,
    nativeItemRef: null,
    parentItemId: null,
    ordinal: fixture.items.length,
    startedAt: time(NOW_MS),
    completedAt: time(NOW_MS),
    updatedAt: time(NOW_MS),
    type: "error",
    ...TURN_FAILED,
  });
  run.status = "failed";
  run.completedAt = time(NOW_MS);
  await sync(ctx);
}

const failedRows = (ctx: TurnWorld) =>
  shownLines(ctx).filter((line) => line.includes("Turn failed to start"));

step(
  "a database lock prevented recording the outcome of a failed turn start",
  async (ctx: TurnWorld) => {
    await stuckStarting(ctx);
  },
);

step("the lock clears", async (ctx: TurnWorld) => {
  await failStart(ctx);
});

step(
  "the MC can retry or report failure and the thread leaves {string}",
  async (ctx: TurnWorld, state: string) => {
    expect(ctx.thread!.session?.status).not.toBe(state);
    expect(ctx.thread!.session).toMatchObject({ status: "error" });
    expect(ctx.thread!.latestTurn).toMatchObject({ turnId: "run-1", state: "error" });
    expect(hostState(ctx, "timeline").working).toBeNull();
    expect(failedRows(ctx)).toHaveLength(1);
    const screen = await snapshot(ctx);
    expect(screen).toContain("Turn failed to start");
    expect(screen).not.toContain("● Working");
    // A failure is not a stop: there is nothing to resume, and the prompt is free.
    expect(timeline(ctx).stopped).toBeNull();
    expect(composer(ctx).primaryAction).toBe("Send");
  },
);

step(
  "the MC exhausted its attempts to start a turn while storage was unavailable",
  async (ctx: TurnWorld) => {
    await stuckStarting(ctx);
    // The user's next message waits behind it.
    await startRun(ctx, 0, "queued");
    const fixture = await turns(ctx);
    fixture.runs.at(-1)!.queuePosition = 1;
    fixture.messages.at(-1)!.text = QUEUED;
    await sync(ctx);
    expect(userMessages(ctx).map(linesOf).at(-1)).toEqual(["⏸ queued", QUEUED]);
  },
);

step("storage recovers", async (ctx: TurnWorld) => {
  await failStart(ctx);
  // The thread is free: the queued message starts.
  const queued = ctx.turns!.runs[1]!;
  Object.assign(queued, { status: "running", startedAt: time(NOW_MS), queuePosition: null });
  await sync(ctx);
});

step("the thread shows {string} once", async (ctx: TurnWorld, text: string) => {
  expect(shownLines(ctx).filter((line) => line.includes(text))).toHaveLength(1);
  const screen = await snapshot(ctx);
  expect(screen.split(text)).toHaveLength(2);
});

step("the next queued message can run", async (ctx: TurnWorld) => {
  expect(ctx.thread!.latestTurn).toMatchObject({ turnId: "run-2", state: "running" });
  expect(hostState(ctx, "timeline").working).not.toBeNull();
  await addItem(ctx, "assistant_message", { id: "answer-2", text: "Totals rounded." });
  await settleRun(ctx, "completed", 4);
  expect(ctx.thread!.latestTurn).toMatchObject({ turnId: "run-2", state: "completed" });
  expect(hostState(ctx, "timeline").working).toBeNull();
  // It is no longer waiting, and the failure stays once.
  expect(shownLines(ctx).some((line) => line.startsWith("⏸ queued"))).toBe(false);
  expect(failedRows(ctx)).toHaveLength(1);
  const screen = await snapshot(ctx);
  expect(screen).toContain("Totals rounded.");
  expect(screen).toContain(QUEUED);
});

// --- The run clock across a steer -----------------------------------------------------------

const FIVE_MINUTES_MS = 5 * 60_000;

step("a run started five minutes ago", async (ctx: TurnWorld) => {
  await startRun(ctx, FIVE_MINUTES_MS / 1000);
  await addItem(ctx, "assistant_message", {
    id: "answer-1",
    text: "Reading cart",
    status: "running",
  });
  expect(timeline(ctx).working).toMatchObject({ elapsedSeconds: 300 });
});

// The MC restarts the turn as a new run that keeps the first one's start.
step("a steer starts a replacement attempt", async (ctx: TurnWorld) => {
  const fixture = await turns(ctx);
  const first = fixture.runs[0]!;
  const startedAt = first.startedAt;
  await startRun(ctx, 0);
  const replacement = fixture.runs[1]!;
  Object.assign(first, {
    status: "interrupted",
    steeredByRunId: replacement.id,
    completedAt: time(NOW_MS),
  });
  Object.assign(replacement, { startedAt });
  fixture.messages.at(-1)!.text = "Use the new rate";
  await sync(ctx);
});

step("every client counts those five minutes in the run's elapsed time", async (ctx: TurnWorld) => {
  expect(ctx.thread!.latestTurn).toMatchObject({ turnId: "run-2", state: "running" });
  const working = timeline(ctx).working!;
  expect(working.elapsedSeconds).toBeGreaterThanOrEqual(300);
  expect(plain(working.text)).toContain("Working for 5m");
  expect(await snapshot(ctx)).toContain("Working for 5m");
  // A steer is not a stop.
  expect(timeline(ctx).stopped).toBeNull();
});
