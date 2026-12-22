// mc/orchestration/auto-settle.feature, as the TUI sees it. The fake MC answers as
// HalC2.Orchestration does: an agent's settle asked during its turn waits on the thread
// (`settleRequest`, not on the wire) and is carried out when the turn ends, unless a
// run of the user's is still left then (`requested_settle/5`).
import { expect } from "bun:test";

import type { OrchestrationThread } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import type { TimelineState } from "../../../src/host/timelineState.ts";
import { message, shownText } from "../threadWorld.ts";
import { listedRow } from "../threadUi.ts";
import { settle, type World } from "../world.ts";
import { callsTo, openOnThread, running, updateThread } from "./composer.steps.ts";
import { thread } from "../fakeClient.ts";

const TITLE = "Thread one";
const QUEUED = "one more thing";
const QUEUED_RUN = `run-${QUEUED}`;
const TURN = "turn-live";

interface SettleMc {
  /** The agent's settle, waiting for its turn to end. */
  settleRequest: boolean;
  /** The user's queued run is still a run of its own (not sent into the turn). */
  queuedRunLeft: boolean;
}

const mcs = new WeakMap<World, SettleMc>();
const mcOf = (ctx: World) => mcs.get(ctx)!;

/** The thread's shell row, as the MC pushes it after a change. */
function pushRow(ctx: World, fields: Record<string, unknown>): void {
  const snapshot = ctx.fake!.latestShell();
  ctx.fake!.emitShell({
    ...snapshot,
    threads: snapshot.threads.map((row) => (row.id === "t1" ? { ...row, ...fields } : row)),
  } as typeof snapshot);
}

const timeline = (ctx: World) => ctx.host!.state.get("timeline") as TimelineState;

/** The labels of the controls shown with the queued message `text`, if it is queued. */
function queueControls(ctx: World, text: string): string[] {
  const item = timeline(ctx).items.find((entry) =>
    entry.lines.some((line) => shownText(line.text) === text && line.action === null),
  );
  return (item?.lines.flatMap((line) => line.parts ?? []) ?? [])
    .filter((part) => part.action !== "")
    .map((part) => shownText(part.text));
}

// The MC's settings, which only its sweeps read; nothing here waits on days or merges.
step("auto-settle after 3 days and auto-settle on merge are on", () => {});

step("the agent asked to settle the thread after this turn", async (ctx: World) => {
  const detail = running({
    ...thread(),
    session: { ...(thread().session as object), status: "running", activeTurnId: TURN },
    messages: [
      ...thread().messages,
      message(`queued-${QUEUED}`, "user", QUEUED, 5, {
        queued: { runId: QUEUED_RUN, position: 1, held: false },
      } as never),
    ],
  } as unknown as OrchestrationThread);
  await openOnThread(ctx, detail);
  // The Background's MC was made before the thread: the MC pushes it now.
  await updateThread(ctx, () => detail);
  const mc: SettleMc = { settleRequest: true, queuedRunLeft: true };
  mcs.set(ctx, mc);
  // `queued-message.promote-to-steer` folds the queued run into the running one;
  // `queued-run.start` (no running turn named) leaves it a run of the user's.
  ctx.fake!.override("sendQueuedNow", async (_thread: unknown, runId: unknown, target: unknown) => {
    if (runId !== QUEUED_RUN) throw new Error(`no queued run ${String(runId)}`);
    if (target !== TURN) return;
    mc.queuedRunLeft = false;
    const detail = ctx.fake!.currentThread("t1")!;
    ctx.fake!.emitThread({
      ...detail,
      messages: detail.messages.map((entry) => {
        if (entry.text !== QUEUED) return entry;
        const { queued: _sent, ...sent } = entry as typeof entry & { queued?: unknown };
        return sent as typeof entry;
      }),
    });
  });
  await settle(ctx);
  expect(queueControls(ctx, QUEUED)[0]).toBe("⏩ Send now");
  expect(listedRow(ctx, TITLE)?.thread.section).not.toBe("settled");
});

step("the user sends a queued message into that turn and the turn ends", async (ctx: World) => {
  const send = timeline(ctx)
    .items.flatMap((item) => item.lines.flatMap((line) => line.parts ?? []))
    .find((part) => part.action === "composer.queue.sendNow")!;
  ctx.host!.dispatch(send.action, send.payload);
  await settle(ctx);
  // The settle still waits on the running turn: the thread stays where it was.
  expect(listedRow(ctx, TITLE)?.thread.section).not.toBe("settled");

  const mc = mcOf(ctx);
  const settles = mc.settleRequest && !mc.queuedRunLeft;
  mc.settleRequest = false;
  await updateThread(
    ctx,
    (detail) =>
      ({
        ...detail,
        session: { ...(detail.session as object), status: "ready", activeTurnId: null },
      }) as OrchestrationThread,
  );
  pushRow(ctx, {
    session: { status: "ready" },
    ...(settles && { settledOverride: "settled", settledAt: "2026-07-15T12:00:00.000Z" }),
  });
  await settle(ctx);
});

step("the thread settles", async (ctx: World) => {
  // Send now went into the running turn, by name, and nothing else asked the MC.
  expect(callsTo(ctx, "sendQueuedNow").map((call) => call.args)).toEqual([
    ["t1", QUEUED_RUN, TURN],
  ]);
  for (const method of ["settleThread", "unsettleThread", "sendTurn", "removeQueued"]) {
    expect(callsTo(ctx, method)).toEqual([]);
  }
  // The message is the turn's, no longer in the queue.
  expect(queueControls(ctx, QUEUED)).toEqual([]);
  expect(listedRow(ctx, TITLE)?.thread.section).toBe("settled");
});
