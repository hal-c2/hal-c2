// A new thread started while the last one is still being made: a failure that
// arrives afterwards must not lose the message it was sent with.
import { afterEach, describe, expect, it } from "bun:test";

import {
  openOnThread,
  typeIntoPrompt,
  type ComposerWorld,
} from "../../features/support/steps/composer.steps.ts";
import { findObject, pressKey, settle } from "../../features/support/world.ts";

const worlds: ComposerWorld[] = [];

afterEach(async () => {
  for (const ctx of worlds.splice(0))
    for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
});

const promptText = (ctx: ComposerWorld) => findObject(ctx, "composerInput").get("text");

/** Sends a new thread's first message, which the MC has not answered yet. */
async function sendNewThread(message: string) {
  const ctx = { tags: [], cleanups: [] } as unknown as ComposerWorld;
  worlds.push(ctx);
  await openOnThread(ctx);
  let refuse!: () => void;
  const answered = new Promise<never>((_, reject) => {
    refuse = () => reject(new Error("no worktree"));
  });
  ctx.fake!.override("createThread", () => answered);
  await pressKey(ctx, "Ctrl+N");
  await settle(ctx);
  await typeIntoPrompt(ctx, message);
  ctx.held = (ctx.held ?? 0) + 1;
  await pressKey(ctx, "Enter");
  await settle(ctx);
  const fail = async () => {
    refuse();
    ctx.held = ctx.held! - 1;
    await settle(ctx);
  };
  return { ctx, fail };
}

describe("a first message that fails after another draft was started", () => {
  it("goes back into the draft on screen, above what was typed there", async () => {
    const { ctx, fail } = await sendNewThread("Build the cart");
    await pressKey(ctx, "Ctrl+N");
    await settle(ctx);
    await typeIntoPrompt(ctx, "Then the tests");
    await fail();
    expect(promptText(ctx)).toContain("Build the cart");
    expect(promptText(ctx)).toContain("Then the tests");
  });

  it("goes into the next draft when none is open", async () => {
    const { ctx, fail } = await sendNewThread("Build the cart");
    await pressKey(ctx, "Ctrl+N");
    await settle(ctx);
    await pressKey(ctx, "Escape");
    await settle(ctx);
    await fail();
    await pressKey(ctx, "Ctrl+N");
    await settle(ctx);
    expect(promptText(ctx)).toBe("Build the cart");
  });
});
