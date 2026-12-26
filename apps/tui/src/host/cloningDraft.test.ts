// A new thread's draft in a project the MC is still cloning.
import { afterEach, describe, expect, it } from "bun:test";

import { cloning, ref } from "../../features/support/cloneWorld.ts";
import {
  openOnThread,
  typeIntoPrompt,
  type ComposerWorld,
} from "../../features/support/steps/composer.steps.ts";
import { pressKey, settle } from "../../features/support/world.ts";
import type { TuiCreateThreadInput } from "../connection.ts";
import type { TuiNewThreadState } from "./composerState.ts";

const worlds: ComposerWorld[] = [];

afterEach(async () => {
  for (const ctx of worlds.splice(0))
    for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
});

/** A new worktree draft in the open thread's project, whose repository is still cloning. */
async function draftWhileCloning() {
  const ctx = { tags: [], cleanups: [] } as unknown as ComposerWorld;
  worlds.push(ctx);
  await openOnThread(ctx);
  const asked: TuiCreateThreadInput[] = [];
  ctx.fake!.override("createThread", async (input) => {
    asked.push(input);
    return "t-new" as never;
  });
  const clone = cloning(ctx.fake!, "p1", "/workspace/project-one");
  // New threads here start in a worktree of their own unless told otherwise.
  const shell = ctx.fake!.latestShell()!;
  ctx.fake!.emitShell({
    ...shell,
    projects: shell.projects.map((project) => ({ ...project, defaultThreadEnvMode: "worktree" })),
  });
  await pressKey(ctx, "Ctrl+N");
  await settle(ctx);
  const draft = () => ctx.host!.state.get("newThread") as TuiNewThreadState | null;
  return { ctx, asked, clone, draft };
}

describe("a draft in a project that is still being cloned", () => {
  it("is not sent, nor called a plain folder, before the clone ends", async () => {
    const { ctx, asked, draft } = await draftWhileCloning();
    expect(draft()).toMatchObject({ plainFolder: false, workspaceMode: "new-worktree" });
    await typeIntoPrompt(ctx, "Build it");
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(asked).toEqual([]);
    expect(ctx.host!.state.get("status")).toMatchObject({
      text: "Not sent: Project one is still being cloned.",
    });
    expect(draft()).not.toBeNull();
  });

  it("gets the branch the clone checked out, and stops following with the draft", async () => {
    const { ctx, clone, draft } = await draftWhileCloning();
    clone.end("done", [ref("develop"), ref("staging", { current: true })]);
    await settle(ctx);
    expect(draft()).toMatchObject({ workspaceMode: "new-worktree", branch: "staging" });
    expect(clone.watchers.size).toBe(1);
    ctx.host!.dispatch("newThread.cancel");
    await settle(ctx);
    expect(draft()).toBeNull();
    expect(clone.watchers.size).toBe(0);
  });

  it("keeps the workspace asked for when the clone ended before the draft heard of it", async () => {
    const { ctx, clone, draft } = await draftWhileCloning();
    clone.end("failed", null);
    await settle(ctx);
    expect(draft()).toMatchObject({ plainFolder: true, workspaceMode: "current" });
    clone.end("done", [ref("staging", { current: true })]);
    await settle(ctx);
    expect(draft()).toMatchObject({
      plainFolder: false,
      workspaceMode: "new-worktree",
      branch: "staging",
    });
  });

  it("can be sent when its branches could not be read after the clone", async () => {
    const { ctx, clone, draft } = await draftWhileCloning();
    ctx.fake!.override("listRefs", async () => {
      throw new Error("git is busy");
    });
    clone.end("done", [ref("staging", { current: true })]);
    await settle(ctx);
    expect(draft()).toMatchObject({ refsStatus: "error" });
    ctx.host!.dispatch("workspace.cycle");
    await typeIntoPrompt(ctx, "Build it");
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(ctx.host!.state.get("status")).not.toMatchObject({
      text: "Not sent: Project one is still being cloned.",
    });
  });

  it("still waits for a clone tried again while the failed one's folder was being read", async () => {
    const { ctx, clone, asked, draft } = await draftWhileCloning();
    let refuse = (_error: Error) => {};
    ctx.fake!.override("listRefs", () => new Promise((_resolve, reject) => (refuse = reject)));
    clone.end("failed", null);
    clone.retry();
    refuse(new Error("the folder is gone"));
    await settle(ctx);
    expect(draft()).toMatchObject({ refsStatus: "loading", workspaceMode: "new-worktree" });
    await typeIntoPrompt(ctx, "Build it");
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(asked).toEqual([]);
    expect(ctx.host!.state.get("status")).toMatchObject({
      text: "Not sent: Project one is still being cloned.",
    });
  });

  it("is a plain folder's once the clone failed", async () => {
    const { ctx, clone, draft } = await draftWhileCloning();
    clone.end("failed", null);
    await settle(ctx);
    expect(draft()).toMatchObject({ plainFolder: true, workspaceMode: "current" });
  });
});
