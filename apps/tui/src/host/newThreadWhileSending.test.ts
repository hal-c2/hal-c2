// A new thread started while the last one is still being made: a failure that
// arrives afterwards must not lose the message it was sent with.
import { afterEach, describe, expect, it } from "bun:test";

import {
  openOnThread,
  typeIntoPrompt,
  type ComposerWorld,
} from "../../features/support/steps/composer.steps.ts";
import { shell } from "../../features/support/fakeClient.ts";
import { findObject, pressKey, settle } from "../../features/support/world.ts";
import { mergeDrafts } from "./draft.ts";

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

/** A new thread's first message, then another's, neither answered yet. */
async function sendTwo() {
  const { ctx, fail } = await sendNewThread("Build the cart");
  let settleSecond!: (ok: boolean) => void;
  const second = new Promise<never>((resolve, reject) => {
    settleSecond = (ok) => (ok ? resolve("t-new" as never) : reject(new Error("no worktree")));
  });
  ctx.fake!.override("createThread", () => second);
  await pressKey(ctx, "Ctrl+N");
  await settle(ctx);
  await typeIntoPrompt(ctx, "Then the tests");
  ctx.held = ctx.held! + 1;
  await pressKey(ctx, "Enter");
  await settle(ctx);
  const finishSecond = async (ok: boolean) => {
    settleSecond(ok);
    ctx.held = ctx.held! - 1;
    await settle(ctx);
  };
  return { ctx, fail, finishSecond };
}

const status = (ctx: ComposerWorld) => (ctx.host!.state.get("status") as { text: string }).text;

describe("first messages that fail while another is being sent", () => {
  it("survives the second one being made, and says where it went", async () => {
    const { ctx, fail, finishSecond } = await sendTwo();
    await fail();
    expect(status(ctx)).toContain("It is in the new-thread draft.");
    await finishSecond(true);
    await pressKey(ctx, "Ctrl+N");
    await settle(ctx);
    expect(promptText(ctx)).toBe("Build the cart");
  });

  it("joins the second one when that fails too", async () => {
    const { ctx, fail, finishSecond } = await sendTwo();
    await fail();
    await finishSecond(false);
    expect(promptText(ctx)).toContain("Build the cart");
    expect(promptText(ctx)).toContain("Then the tests");
  });

  it("keeps both when no draft is open", async () => {
    const { ctx, fail, finishSecond } = await sendTwo();
    // Put the second draft away while its message is on its way.
    ctx.host!.dispatch("newThread.cancel");
    await settle(ctx);
    await fail();
    await finishSecond(false);
    await pressKey(ctx, "Ctrl+N");
    await settle(ctx);
    expect(promptText(ctx)).toContain("Build the cart");
    expect(promptText(ctx)).toContain("Then the tests");
  });
});

describe("a draft opened from a project without threads", () => {
  it("keeps what was typed when the project's first thread arrives from elsewhere", async () => {
    const ctx = { tags: [], cleanups: [] } as unknown as ComposerWorld;
    worlds.push(ctx);
    await openOnThread(ctx, undefined, { shellSnapshot: shell([]) });
    await pressKey(ctx, "Ctrl+N");
    await settle(ctx);
    await typeIntoPrompt(ctx, "Build the cart");
    ctx.fake!.emitShell(shell());
    await settle(ctx);
    expect((ctx.host!.state.get("page") as { kind: string }).kind).toBe("draft");
    expect(promptText(ctx)).toBe("Build the cart");
  });
});

describe("merging two drafts", () => {
  it("keeps every part of both", () => {
    const part = (name: string) => ({
      text: name,
      images: [{ name }] as never,
      files: [{ id: name }] as never,
      references: [name, "shared.ts"],
      contexts: [{ contextId: name }] as never,
      citations: [{ id: name }] as never,
      stored: [{ heldBy: name }] as never,
      linked: [{ contextId: `in ${name}` }] as never,
    });
    expect(mergeDrafts(part("a"), part("b"))).toEqual({
      text: expect.stringMatching(/a[\s\S]*b/),
      images: [{ name: "a" }, { name: "b" }] as never,
      files: [{ id: "a" }, { id: "b" }] as never,
      references: ["a", "shared.ts", "b"],
      contexts: [{ contextId: "a" }, { contextId: "b" }] as never,
      citations: [{ id: "a" }, { id: "b" }] as never,
      stored: [{ heldBy: "a" }, { heldBy: "b" }] as never,
      linked: [{ contextId: "in a" }, { contextId: "in b" }] as never,
    });
  });
});
