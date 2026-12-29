// A new thread started while the last one is still being made: a failure that
// arrives afterwards must not lose the message it was sent with.
import { afterEach, describe, expect, it } from "bun:test";

import {
  openOnThread,
  typeIntoPrompt,
  type ComposerWorld,
} from "../../features/support/steps/composer.steps.ts";
import { projectTwo, shell, thread } from "../../features/support/fakeClient.ts";
import { findObject, pressKey, settle } from "../../features/support/world.ts";
import type { TuiNewThreadState } from "./composerState.ts";
import { mergeDrafts } from "./draft.ts";
import { threadKey, type TuiSidebarState } from "./sidebarState.ts";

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

const waiting = (ctx: ComposerWorld) =>
  (ctx.host!.state.get("sidebar") as TuiSidebarState).drafts.map(({ label }) => label);

describe("a first message that fails after another draft was started", () => {
  it("goes back into its own draft, and leaves the one on screen alone", async () => {
    const { ctx, fail } = await sendNewThread("Build the cart");
    await pressKey(ctx, "Ctrl+N");
    await settle(ctx);
    await typeIntoPrompt(ctx, "Then the tests");
    await fail();
    expect(promptText(ctx)).toBe("Then the tests");
    expect(waiting(ctx)).toEqual(["New thread", "Build the cart"]);
    // The palette goes through them, and each keeps what it held.
    for (const text of ["Build the cart", "Then the tests", "Build the cart"]) {
      ctx.host!.dispatch("newThread.open");
      await settle(ctx);
      expect(promptText(ctx)).toBe(text);
    }
  });

  it("is the next draft when none is open", async () => {
    const { ctx, fail } = await sendNewThread("Build the cart");
    await pressKey(ctx, "Ctrl+N");
    await settle(ctx);
    await pressKey(ctx, "Escape");
    await settle(ctx);
    await fail();
    await pressKey(ctx, "Ctrl+N");
    await settle(ctx);
    expect(promptText(ctx)).toBe("Build the cart");
    expect(waiting(ctx)).toEqual(["New thread"]);
  });

  it("keeps its text when its project is gone by the time it is opened", async () => {
    const { ctx, fail } = await sendNewThread("Build the cart");
    await pressKey(ctx, "Ctrl+N");
    await settle(ctx);
    await fail();
    ctx.fake!.emitShell(shell([], [projectTwo] as never));
    await settle(ctx);
    expect(waiting(ctx)).toEqual(["Build the cart"]);
    ctx.host!.dispatch("newThread.open");
    await settle(ctx);
    expect(promptText(ctx)).toBe("Build the cart");
    expect((ctx.host!.state.get("newThread") as TuiNewThreadState).projectName).toBe(
      projectTwo.title,
    );
  });
});

describe("a draft the user leaves for a thread", () => {
  it("waits with what was typed, and an empty one does not", async () => {
    const ctx = { tags: [], cleanups: [] } as unknown as ComposerWorld;
    worlds.push(ctx);
    const detail = thread();
    await openOnThread(ctx, detail);
    const leave = async () => {
      ctx.host!.dispatch("thread.open", { key: threadKey(detail.id) });
      await settle(ctx);
    };
    await pressKey(ctx, "Ctrl+N");
    await leave();
    expect(waiting(ctx)).toEqual([]);
    await pressKey(ctx, "Ctrl+N");
    await settle(ctx);
    await typeIntoPrompt(ctx, "Build the cart\nand more");
    await leave();
    expect(waiting(ctx)).toEqual(["Build the cart"]);
    expect(promptText(ctx)).toBe("");
    await pressKey(ctx, "Ctrl+N");
    await settle(ctx);
    expect(promptText(ctx)).toContain("and more");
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
    expect(status(ctx)).toContain("Its draft is in the thread list.");
    await finishSecond(true);
    await pressKey(ctx, "Ctrl+N");
    await settle(ctx);
    expect(promptText(ctx)).toBe("Build the cart");
  });

  it("waits beside the second one when that fails too", async () => {
    const { ctx, fail, finishSecond } = await sendTwo();
    await fail();
    await finishSecond(false);
    expect(promptText(ctx)).toBe("Then the tests");
    expect(waiting(ctx)).toEqual(["New thread", "Build the cart"]);
  });

  it("keeps both when no draft is open", async () => {
    const { ctx, fail, finishSecond } = await sendTwo();
    // Put the second draft away while its message is on its way.
    ctx.host!.dispatch("newThread.cancel");
    await settle(ctx);
    await fail();
    await finishSecond(false);
    expect(waiting(ctx)).toEqual(["Build the cart", "Then the tests"]);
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
