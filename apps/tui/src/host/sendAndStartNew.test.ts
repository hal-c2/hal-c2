import { expect, test } from "bun:test";

import type { World } from "../../features/support/world.ts";
import { typeText } from "../../features/support/world.ts";
import {
  callsTo,
  composer,
  type ComposerWorld,
  openOnThread,
} from "../../features/support/steps/composer.steps.ts";
import { newThread } from "../../features/support/steps/controls.steps.ts";
import { SEND_AND_START_NEW } from "../keymap.ts";

async function writing(text: string): Promise<{ ctx: ComposerWorld; act: () => Promise<void> }> {
  const ctx = { cleanups: [] } as unknown as World as ComposerWorld;
  await openOnThread(ctx);
  if (text !== "") await typeText(ctx, text);
  return {
    ctx,
    act: async () => {
      ctx.host!.dispatch(SEND_AND_START_NEW);
      await ctx.host!.idle();
    },
  };
}

test("nothing written sends nothing, and opens no draft", async () => {
  const { ctx, act } = await writing("");
  await act();
  expect(callsTo(ctx, "sendReply")).toEqual([]);
  expect(newThread(ctx)).toBeNull();
});

test("a message that cannot be sent stays in the thread it was written in", async () => {
  const { ctx, act } = await writing("Check the docs");
  ctx.fake!.emitConnection("reconnecting");
  await act();
  expect(callsTo(ctx, "sendReply")).toEqual([]);
  expect(newThread(ctx)).toBeNull();
  expect(composer(ctx).text).toBe("Check the docs");
});

test("a message the MC refuses is back in its thread's prompt, the fresh draft untouched", async () => {
  const { ctx, act } = await writing("Check the docs");
  ctx.fake!.override("sendReply", async () => {
    throw new Error("The agent is gone.");
  });
  await act();
  expect(newThread(ctx)).not.toBeNull();
  expect(composer(ctx).text).toBe("");
  expect((ctx.host!.state.get("status") as { text: string }).text).toContain("The agent is gone.");
  ctx.host!.dispatch("newThread.cancel");
  await ctx.host!.idle();
  expect(composer(ctx).text).toBe("Check the docs");
});

test("in a new thread it starts that one, and opens another", async () => {
  const { ctx, act } = await writing("");
  ctx.host!.dispatch("thread.new");
  await ctx.host!.idle();
  const first = newThread(ctx)!;
  await typeText(ctx, "Build the cart");
  await act();
  expect(callsTo(ctx, "createThread").map(({ args }) => args[0])).toMatchObject([
    { firstMessage: "Build the cart" },
  ]);
  expect(newThread(ctx)).toMatchObject({ projectKey: first.projectKey });
  expect(composer(ctx).text).toBe("");
});
