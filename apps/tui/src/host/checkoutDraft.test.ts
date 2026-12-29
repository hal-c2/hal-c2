// A new thread opened on a pull request that was checked out for it (`thread.new`'s `checkout`).
import { afterEach, describe, expect, it } from "bun:test";
import type { ThreadId } from "@hal-c2/contracts";

import {
  openOnThread,
  typeIntoPrompt,
  type ComposerWorld,
} from "../../features/support/steps/composer.steps.ts";
import { findObject, pressKey, settle } from "../../features/support/world.ts";
import type { TuiCreateThreadInput } from "../connection.ts";
import type { DraftCheckout } from "./composerState.ts";
import { projectKey } from "./sidebarState.ts";

const worlds: ComposerWorld[] = [];

afterEach(async () => {
  for (const ctx of worlds.splice(0))
    for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
});

const checkout: DraftCheckout = {
  threadId: "made-for-42" as ThreadId,
  branch: "feature/tax",
  worktreePath: "/workspace/pr-42",
};

/** The open thread's client, and what each new thread was asked for. */
async function opened() {
  const ctx = { tags: [], cleanups: [] } as unknown as ComposerWorld;
  worlds.push(ctx);
  await openOnThread(ctx);
  const asked: TuiCreateThreadInput[] = [];
  ctx.fake!.override("createThread", async (input) => {
    asked.push(input);
    return "t-new" as never;
  });
  const openOn = async () => {
    ctx.host!.dispatch("thread.new", { projectKey: projectKey("p1"), checkout });
    await settle(ctx);
  };
  return { ctx, asked, openOn };
}

describe("a new thread on a checked out pull request", () => {
  it("starts with the checkout's id, in its worktree, on a branch the list does not hold", async () => {
    const { ctx, asked, openOn } = await opened();
    await openOn();
    await typeIntoPrompt(ctx, "Review it");
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(asked).toMatchObject([{ ...checkout, createWorktree: false }]);
  });

  it("moves the draft already open there, with what was typed in it", async () => {
    const { ctx, asked, openOn } = await opened();
    await pressKey(ctx, "Ctrl+N");
    await settle(ctx);
    await typeIntoPrompt(ctx, "Half a thought");
    await openOn();
    expect(findObject(ctx, "composerInput").get("text")).toBe("Half a thought");
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(asked).toMatchObject([{ ...checkout, firstMessage: "Half a thought" }]);
  });

  it("gives an ordinary new thread an id of its own, not the checkout's", async () => {
    const { ctx, asked } = await opened();
    await pressKey(ctx, "Ctrl+N");
    await settle(ctx);
    await typeIntoPrompt(ctx, "Something else");
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(asked).toHaveLength(1);
    expect(asked[0]!.threadId).toBeString();
    expect(asked[0]!.threadId).not.toBe(checkout.threadId);
  });
});
