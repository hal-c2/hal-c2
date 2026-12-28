// timeline/streaming.feature: the open thread says it is catching up, but not for a short one.
// The real client follows the thread on a fake MC (streamSyncWorld.ts), and the waits run on a
// clock the scenario moves.
import { expect } from "bun:test";

import { CATCH_UP_MS } from "../../../src/host/catchUp.ts";
import { step } from "../../steps.ts";
import { reply, replyText, synced, type SyncWorld } from "../streamSyncWorld.ts";
import { addItem, startRun, turns } from "../turnWorld.ts";
import { settle, snapshot } from "../world.ts";

const TASK = "Read the cart module";
const STATUS = "Catching up";

interface CatchUpWorld extends SyncWorld {
  /** The host's waits, run as the scenario moves the time on. */
  clock?: { now: number; readonly waits: Set<{ readonly at: number; readonly run: () => void }> };
  /** The screen at each point of the catch-up. */
  screens?: string[];
}

/** Moves the host's clock on, and keeps what the screen then shows. */
async function pass(ctx: CatchUpWorld, ms: number) {
  const clock = ctx.clock!;
  clock.now += ms;
  for (const wait of [...clock.waits].filter(({ at }) => at <= clock.now)) {
    clock.waits.delete(wait);
    wait.run();
  }
  await settle(ctx);
  ctx.screens!.push(await snapshot(ctx));
}

const said = (ctx: CatchUpWorld) => ctx.screens!.map((screen) => screen.includes(STATUS));

/** The MC sends the rest of what the thread missed, and the client has all of it. */
async function caughtUp(ctx: CatchUpWorld) {
  const state = ctx.synced!;
  state.mc.endCatchUp();
  await state.until(() => state.page?.catchingUp === false, "the end of the catch-up");
  expect(reply(ctx)?.text).toContain("Reply line 12.");
}

/** A thread the client holds from before, part-way through what its MC has since. */
async function openBehind(ctx: CatchUpWorld) {
  const clock: NonNullable<CatchUpWorld["clock"]> = (ctx.clock = { now: 0, waits: new Set() });
  ctx.later = (ms, run) => {
    const wait = { at: clock.now + ms, run };
    clock.waits.add(wait);
    return () => clock.waits.delete(wait);
  };
  const fixture = await turns(ctx);
  await startRun(ctx, 30);
  const plan = { steps: [{ id: "s1", text: TASK, status: "running" }] };
  fixture.plans.push({
    ...plan,
    id: "plan-1",
    kind: "todo_list",
    threadId: ctx.thread!.id,
    runId: String(fixture.runs.at(-1)!.id),
    nodeId: "node-1",
    status: "active",
  });
  await addItem(ctx, "todo_list", { ...plan, planId: "plan-1" });
  await addItem(ctx, "assistant_message", {
    id: "r1",
    text: replyText(10),
    streaming: true,
    status: "running",
  });
  const { mc, until, page } = await synced(ctx);
  expect(page?.catchingUp).toBe(false);
  const more = [11, 12].map((line) => ({ a: { text: `\n\nReply line ${line}.` } }));
  mc.append(
    more.flatMap((patch) => [
      ["turn-item", "r1", patch] as const,
      ["message", "r1", patch] as const,
    ]),
    true,
  );
  mc.cutNextCatchUp();
  mc.drop();
  await mc.until(() => mc.subs.at(-1)!.sent.length === 1, "the first part of the catch-up");
  await until(() => ctx.synced!.page?.catchingUp === true, "the catch-up");
  ctx.screens = [];
  await pass(ctx, 0);
}

step("the user opens a thread that is running", openBehind);

step("the thread catches up within {int} milliseconds", async (ctx: CatchUpWorld, ms: number) => {
  expect(ms).toBe(CATCH_UP_MS);
  await pass(ctx, ms - 1);
  await caughtUp(ctx);
  await pass(ctx, 0);
  await pass(ctx, ms);
});

step("no sync status is shown", (ctx: CatchUpWorld) => {
  expect(said(ctx)).toEqual([false, false, false, false]);
});

step("the tasks row stays visible", (ctx: CatchUpWorld) => {
  expect(ctx.screens!.map((screen) => screen.includes(TASK))).toEqual([true, true, true, true]);
});

step("the thread's sync status has just appeared", async (ctx: CatchUpWorld) => {
  await openBehind(ctx);
  await pass(ctx, CATCH_UP_MS);
  expect(said(ctx)).toEqual([false, true]);
});

step("the catch-up ends {int} milliseconds later", async (ctx: CatchUpWorld, ms: number) => {
  await pass(ctx, ms);
  await caughtUp(ctx);
  await pass(ctx, 0);
});

step("the sync status is still shown", (ctx: CatchUpWorld) => {
  expect(said(ctx).at(-1)).toBe(true);
});

step(
  "it goes away once {int} milliseconds have passed since it appeared",
  async (ctx: CatchUpWorld, ms: number) => {
    const since = ctx.clock!.now - CATCH_UP_MS;
    await pass(ctx, ms - since - 1);
    expect(said(ctx).at(-1)).toBe(true);
    await pass(ctx, 1);
    expect(said(ctx).at(-1)).toBe(false);
  },
);
