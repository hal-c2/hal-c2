// composer/queue-and-steer.feature: a queued message runs in the mode it was sent in. The fake
// MC keeps that mode on the message's run, as the real one does.
import type { ProviderInteractionMode } from "@hal-c2/contracts";
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { itemsOf, linesOf, setThread, sync, type TurnWorld } from "../turnWorld.ts";
import { pressKey, settle } from "../world.ts";
import { callsTo, composer, typeIntoPrompt } from "./composer.steps.ts";
import { adopt, queueRun } from "./queue-steer.steps.ts";

const LABELS: Record<ProviderInteractionMode, string> = { plan: "Plan", default: "Build" };

/** The status line of a queued message. */
function statusOf(ctx: TurnWorld, text: string): string {
  const rows = itemsOf(ctx, "message").map(linesOf);
  const row = rows.find((lines) => lines.some((line) => line.includes(text)));
  const status = row?.find((line) => line.startsWith("⏸ queued"));
  expect(status).toBeDefined();
  return status!;
}

step(
  "{string} was queued in {string} mode",
  async (ctx: TurnWorld, text: string, mode: ProviderInteractionMode) => {
    await adopt(ctx);
    ctx.fake!.override("setInteractionMode", async (_thread: unknown, next: unknown) => {
      await setThread(ctx, { interactionMode: next });
      return undefined;
    });
    await setThread(ctx, { interactionMode: mode });
    const run = await queueRun(ctx, text, 1, 0);
    ctx.turns!.runs.find(({ id }) => id === run)!.interactionMode = mode;
    await sync(ctx);
    // The thread is in that mode too, so there is nothing to tell apart yet.
    expect(statusOf(ctx, text)).not.toContain("mode");
  },
);

step(
  "the user puts the thread in {string} mode",
  async (ctx: TurnWorld, mode: ProviderInteractionMode) => {
    expect(composer(ctx).interactionMode).not.toBe(mode);
    await pressKey(ctx, "Ctrl+B");
    await settle(ctx);
    expect(composer(ctx).interactionMode).toBe(mode);
    expect(callsTo(ctx, "setInteractionMode").at(-1)!.args).toEqual(["t1", mode]);
  },
);

step(
  "the queue says {string} runs in {string} mode",
  (ctx: TurnWorld, text: string, mode: ProviderInteractionMode) => {
    expect(statusOf(ctx, text)).toContain(`⏸ queued · ${LABELS[mode]} mode`);
  },
);

step("the queue names no mode on {string}", (ctx: TurnWorld, text: string) => {
  expect(statusOf(ctx, text)).not.toContain("mode");
});

step("the user sends {string} from the composer", async (ctx: TurnWorld, text: string) => {
  await typeIntoPrompt(ctx, text);
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

step(
  "{string} was sent to run in {string} mode",
  (ctx: TurnWorld, text: string, mode: ProviderInteractionMode) => {
    const sent = callsTo(ctx, "sendReply").map(({ args: [thread, words] }) => [
      words,
      (thread as { interactionMode: ProviderInteractionMode }).interactionMode,
    ]);
    expect(sent).toEqual([[text, mode]]);
  },
);
