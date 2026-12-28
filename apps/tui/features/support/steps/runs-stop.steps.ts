// mc/orchestration/runs.feature, Stop and Force stop (upstream #27252, #28520), and the
// unanswered Stops of providers/opencode.feature (OpenCode 2, upstream #34840) and
// providers/codex.feature (upstream #36331), as the terminal client shows them: Esc sends the Stop (`run.interrupt`), the thread says
// "Stopping" while the MC's `run_interrupt_request` waits on a run that still works,
// "Agent not responding to Stop" once the MC marks it `unresponsiveAt`, and ^X x (or the
// palette) sends `run.force-stop`. The MC's side is the projection it streams (turnWorld.ts).
import { expect } from "bun:test";

import type { TimelineState } from "../../../src/host/timelineState.ts";
import { step } from "../../steps.ts";
import { objectRows } from "../design.ts";
import { recorded, shownText, timelineText } from "../threadWorld.ts";
import {
  addItem,
  currentRun,
  presented,
  setItem,
  settleRun,
  startRun,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { pressKey, settle, snapshot } from "../world.ts";
import { callsTo, typeIntoPrompt } from "./composer.steps.ts";
import { runPaletteCommand } from "./controls.steps.ts";

const working = (ctx: TurnWorld) => (ctx.host!.state.get("timeline") as TimelineState).working;
const workingRow = async (ctx: TurnWorld) => (await objectRows(ctx, "workingIndicator")).join("\n");
const requestId = (runId: string) => `turn-item:run:${runId}:signal:interrupt-request`;

/** What the MC records for the user's Stop of the current run. */
async function mcRecordsStop(ctx: TurnWorld): Promise<string> {
  const runId = currentRun(ctx);
  await addItem(ctx, "run_interrupt_request", {
    id: requestId(runId),
    message: "Interrupt requested",
    stoppedBy: "user",
    holdQueue: false,
  });
  return runId;
}

/** The user presses Stop (Esc on the prompt), and the MC records it. */
async function pressStop(ctx: TurnWorld): Promise<string> {
  await pressKey(ctx, "Esc");
  await settle(ctx);
  expect(recorded(ctx, "interrupt")).toEqual([["t1"]]);
  return mcRecordsStop(ctx);
}

/** The MC gave up waiting for the agent to answer the Stop of `runId`. */
const mcGivesUp = (ctx: TurnWorld, runId: string) =>
  setItem(ctx, requestId(runId), { unresponsiveAt: new Date().toISOString() });

/** The MC ends the stopped run interrupted, saying why. */
async function mcEndsRun(ctx: TurnWorld, says: string): Promise<void> {
  await addItem(ctx, "run_interrupt_result", { message: says, status: "completed" });
  await settleRun(ctx, "interrupted", 30);
}

async function expectForceStopOffered(ctx: TurnWorld): Promise<void> {
  const row = await workingRow(ctx);
  expect(row).toContain("Agent not responding to Stop");
  expect(row).toContain("Force stop");
}

step(
  '"t1" has a run still running whose provider turn already completed',
  async (ctx: TurnWorld) => {
    await turns(ctx);
    await startRun(ctx, 30);
    await addItem(ctx, "assistant_message", { text: "Tax is added.", status: "completed" });
  },
);

step('"t1" has a running turn whose provider does not answer', async (ctx: TurnWorld) => {
  await turns(ctx);
  await startRun(ctx, 30);
  await addItem(ctx, "command_execution", {
    status: "running",
    input: "bun test cart",
    output: "",
  });
});

step("the user presses Stop", async (ctx: TurnWorld) => {
  await pressStop(ctx);
});

step('the user was offered "Force stop" for {string}', async (ctx: TurnWorld) => {
  await turns(ctx);
  await startRun(ctx, 30);
  await mcGivesUp(ctx, await pressStop(ctx));
  await expectForceStopOffered(ctx);
});

step(/^the user chooses "(Stop|Force stop)"$/, async (ctx: TurnWorld, choice: string) => {
  if (choice === "Stop") {
    await pressStop(ctx);
    // The MC ends a run whose provider turn already finished at once.
    await mcEndsRun(ctx, "Stopped by user");
    return;
  }
  // Force stop is offered once the MC gave up waiting on a Stop.
  if (!presented(ctx).activities.some((item) => item.id === requestId(currentRun(ctx)))) {
    await mcGivesUp(ctx, await pressStop(ctx));
  }
  const runId = currentRun(ctx);
  await pressKey(ctx, "Ctrl+X");
  await pressKey(ctx, "x");
  await settle(ctx);
  expect(recorded(ctx, "forceStop")).toEqual([["t1", runId]]);
  await mcEndsRun(ctx, "Force stopped by user");
});

step("the run ends as interrupted", async (ctx: TurnWorld) => {
  expect(presented(ctx).latestTurn?.state).toBe("interrupted");
  expect(working(ctx)).toBeNull();
  expect(await snapshot(ctx)).not.toContain("Stopping");
});

step(
  /^the next message to "t1" starts a (?:run|fresh provider session)$/,
  async (ctx: TurnWorld) => {
    await typeIntoPrompt(ctx, "Add shipping too");
    await pressKey(ctx, "Enter");
    await settle(ctx);
    const sent = callsTo(ctx, "sendReply");
    expect(sent).toHaveLength(1);
    expect(sent[0]!.args[1]).toBe("Add shipping too");
  },
);

step('the thread says "Stopping" until the turn really ends', async (ctx: TurnWorld) => {
  expect(shownText(working(ctx)!.text)).toBe("● Stopping…");
  expect(await workingRow(ctx)).toContain("Stopping");
});

step(
  'after 15 seconds it says "Agent not responding to Stop" and offers "Force stop"',
  async (ctx: TurnWorld) => {
    await mcGivesUp(ctx, currentRun(ctx));
    await expectForceStopOffered(ctx);
    // The palette offers it too, and runs the same action as ^X x.
    await runPaletteCommand(ctx, "Force stop");
    expect(recorded(ctx, "forceStop")).toEqual([["t1", currentRun(ctx)]]);
    ctx.fake!.calls.splice(0, ctx.fake!.calls.length);
  },
);

step(
  "the turn is not marked stopped while the agent may still be running",
  async (ctx: TurnWorld) => {
    expect(presented(ctx).latestTurn?.state).toBe("running");
    expect(working(ctx)).not.toBeNull();
    expect(timelineText(ctx).join("\n")).not.toContain("Stopped by user");
  },
);

step('later actions on "t1" are not held behind the Stop', async (ctx: TurnWorld) => {
  await typeIntoPrompt(ctx, "Add shipping too");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(callsTo(ctx, "sendReply").map((call) => call.args[1])).toEqual(["Add shipping too"]);
});

step(
  'the agent of "t1" and its processes are killed, even while the kernel throttles them',
  (ctx: TurnWorld) => {
    // The MC kills them; the client's part is asking for it, for the run it stopped.
    expect(recorded(ctx, "forceStop")).toEqual([["t1", "run-1"]]);
  },
);

step("the turn ends saying {string}", async (ctx: TurnWorld, says: string) => {
  expect(working(ctx)).toBeNull();
  expect(timelineText(ctx).join("\n")).toContain(says);
});

// providers/opencode.feature (upstream #34840): the client shows OpenCode's unanswered Stop
// as any agent's, from the MC's `unresponsiveAt`, and its late finish as the run's end.

step("an OpenCode 2 turn is running", async (ctx: TurnWorld) => {
  await turns(ctx);
  await startRun(ctx, 30);
});

step(
  "the user chooses Stop and OpenCode 2 does not answer within the stop timeout",
  async (ctx: TurnWorld) => {
    await mcGivesUp(ctx, await pressStop(ctx));
  },
);

step("the stop fails and the client offers Force stop", async (ctx: TurnWorld) => {
  await expectForceStopOffered(ctx);
  expect(presented(ctx).latestTurn?.state).toBe("running");
});

step(
  "if OpenCode 2 later finishes that turn on its own, the turn is still marked interrupted",
  async (ctx: TurnWorld) => {
    // The MC ends the run OpenCode finished after the Stop as interrupted.
    await settleRun(ctx, "interrupted", 30);
    expect(presented(ctx).latestTurn?.state).toBe("interrupted");
    expect(working(ctx)).toBeNull();
  },
);

// providers/codex.feature (upstream #36331): a Codex that took the Stop and never ends the
// turn is any agent that does not answer one.

step("Codex acknowledges Stop but never reports that the turn ended", async (ctx: TurnWorld) => {
  await turns(ctx);
  await startRun(ctx, 30);
  await pressStop(ctx);
  expect(await workingRow(ctx)).not.toContain("Force stop");
});

step("the stop deadline expires", (ctx: TurnWorld) => mcGivesUp(ctx, currentRun(ctx)));

step(
  "the thread offers Force stop without reporting the turn as stopped",
  async (ctx: TurnWorld) => {
    await expectForceStopOffered(ctx);
    expect(presented(ctx).latestTurn?.state).toBe("running");
    expect(timelineText(ctx).join("\n")).not.toContain("Stopped by user");
    await runPaletteCommand(ctx, "Force stop");
    expect(recorded(ctx, "forceStop")).toEqual([["t1", currentRun(ctx)]]);
  },
);
