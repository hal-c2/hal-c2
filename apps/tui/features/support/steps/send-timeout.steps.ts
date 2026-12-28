// composer/sending-turns.feature: a send the MC never answers.
import { expect } from "bun:test";

import { SEND_TIMEOUT_MS } from "../../../src/host/sendDeadline.ts";
import { step } from "../../steps.ts";
import { selectThread, statusText } from "../threadUi.ts";
import { pressKey, settle } from "../world.ts";
import { expectDraft } from "./composer-drafts.steps.ts";
import {
  callsTo,
  composer,
  type ComposerWorld,
  typeIntoPrompt,
  updateThread,
} from "./composer.steps.ts";

interface TimeoutWorld extends ComposerWorld {
  /** What the host asked to run later and has not called off. */
  timers?: Set<{ readonly ms: number; readonly run: () => void }>;
  /** The MC answers the first send after all. */
  answerLate?: () => void;
}

const FIRST = "Run the tests";
const WHILE_SENDING = " and the linter";

step("the host stops answering a message dispatch", async (ctx: TimeoutWorld) => {
  const timers: NonNullable<TimeoutWorld["timers"]> = (ctx.timers = new Set());
  ctx.later = (ms, run) => {
    const timer = { ms, run };
    timers.add(timer);
    return () => timers.delete(timer);
  };
  await selectThread(ctx, "One");
  await updateThread(ctx, (detail) => detail);
  const never = new Promise<undefined>((resolve) => {
    ctx.answerLate = () => resolve(undefined);
  });
  ctx.fake!.override("sendReply", () => never);
  await typeIntoPrompt(ctx, FIRST);
  ctx.held = 1;
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(callsTo(ctx, "sendReply")).toHaveLength(1);
  expect(composer(ctx).isSendBusy).toBe(true);
});

step(
  "the user presses Send again while the first send is still in flight",
  async (ctx: TimeoutWorld) => {
    await typeIntoPrompt(ctx, WHILE_SENDING);
    await pressKey(ctx, "Enter");
    await settle(ctx);
  },
);

step(
  "the composer leaves the draft intact and shows {string} instead of silently ignoring it",
  async (ctx: TimeoutWorld, notice: string) => {
    expect(callsTo(ctx, "sendReply")).toHaveLength(1);
    await expectDraft(ctx, FIRST + WHILE_SENDING);
    expect(statusText(ctx)).toBe(notice);
  },
);

step("{int} seconds pass with no reply from the host", async (ctx: TimeoutWorld, s: number) => {
  expect(SEND_TIMEOUT_MS).toBe(s * 1000);
  const due = [...ctx.timers!].filter(({ ms }) => ms === s * 1000);
  expect(due).toHaveLength(1);
  expect(composer(ctx).isSendBusy).toBe(true);
  due[0]!.run();
  ctx.held = 0;
  await settle(ctx);
});

step(
  "the stalled send fails with a thread error and restores the draft so sending works again",
  async (ctx: TimeoutWorld) => {
    const reason = "The MC did not answer for 60 seconds. Send it again to ask once more.";
    expect(composer(ctx).isSendBusy).toBe(false);
    expect(composer(ctx).notice).toBe(`Not sent: ${reason}`);
    expect(statusText(ctx)).toContain("The MC did not answer");
    await expectDraft(ctx, FIRST + WHILE_SENDING);

    ctx.fake!.override("sendReply", () => Promise.resolve(undefined));
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(callsTo(ctx, "sendReply").map(({ args }) => args[1])).toEqual([
      FIRST,
      FIRST + WHILE_SENDING,
    ]);
    expect(composer(ctx).notice ?? "").toBe("");
    await expectDraft(ctx, "");
  },
);
