// mc/orchestration/launching-threads.feature on the terminal client: what is shown of the base a
// new worktree starts from. The MC picks or refuses it (apps/server-ex); the fakes play back what
// it sends.
import { expect } from "bun:test";
import type { WorktreeSetupSnapshot } from "@hal-c2/contracts";

import { projectKey } from "../../../src/host/sidebarState.ts";
import { step } from "../../steps.ts";
import { listRefsResult, ref } from "../cloneWorld.ts";
import { project } from "../fakeClient.ts";
import { chooseCommand, clickText, listedTitles, statusText } from "../threadUi.ts";
import { hostState, settle, timelineText } from "../threadWorld.ts";
import { addItem, startRun, sync, turns, type TurnWorld } from "../turnWorld.ts";
import { pressKey, snapshot } from "../world.ts";
import { typeIntoPrompt } from "./composer.steps.ts";

/** `text` without its spaces, borders and line breaks: a long reason wraps inside a word. */
const solid = (text: string) => text.replace(/[\s│]+/g, "");

// --- a base the remote deleted -----------------------------------------------------------------

/** The MC's refusal (`HalC2.WorktreeSetup`). */
const REFUSED = (base: string) =>
  `The base ref "${base}" names "origin/development", a branch the remote "origin" has deleted. ` +
  'Run `git remote set-head origin --auto` in /work/demo to point "origin/HEAD" at its default ' +
  "branch now, or launch from that branch.";

step(
  "the remote deleted its previous default branch but the local remote HEAD still points there",
  async (ctx: TurnWorld) => {
    ctx.columns = 160;
    await turns(ctx);
    ctx.fake!.override("createThread", async () => {
      throw new Error(REFUSED("origin/HEAD"));
    });
    ctx.fake!.override("listRefs", async () =>
      listRefsResult(true, [ref("main", { current: true }), ref("origin/HEAD")]),
    );
  },
);

step(
  "an agent requests a new worktree from that stale remote reference",
  async (ctx: TurnWorld) => {
    const output = REFUSED("origin/HEAD");
    ctx.fake!.override("getCommandOutput", async () => ({ output, running: false }));
    await startRun(ctx);
    await addItem(ctx, "dynamic_tool", {
      status: "failed",
      toolName: "hal_c2_thread_launch",
      title: "hal_c2_thread_launch",
      input: {
        title: "From the old default",
        message: "Hello",
        workspaceStrategy: { type: "worktree", baseRef: "origin/HEAD" },
      },
      output,
    });
  },
);

step("the MC refuses the base before creating a thread", async (ctx: TurnWorld) => {
  const before = listedTitles(ctx);
  await clickText(ctx, "✗ Failed");
  expect(solid(timelineText(ctx).join(""))).toContain(solid(REFUSED("origin/HEAD")));
  expect(await snapshot(ctx)).toContain("git remote set-head origin --auto");
  // The user who asks for the same worktree reads the same reason, and keeps what they wrote.
  ctx.host!.dispatch("thread.new", { projectKey: projectKey(project.id) });
  await settle();
  ctx.host!.dispatch("newThread.workspaceMode", { mode: "new-worktree" });
  await settle();
  ctx.host!.dispatch("newThread.branch", { name: "origin/HEAD" });
  await settle();
  await typeIntoPrompt(ctx, "Build the landing page");
  await pressKey(ctx, "Enter");
  await ctx.host!.settled();
  await settle();
  expect(statusText(ctx)).toBe(`create failed: ${REFUSED("origin/HEAD")}`);
  await chooseCommand(ctx, "Show status history");
  expect(solid(await snapshot(ctx))).toContain(solid(REFUSED("origin/HEAD")));
  await pressKey(ctx, "Escape");
  expect(hostState(ctx, "composer")).toMatchObject({ text: "Build the landing page" });
  expect(listedTitles(ctx)).toEqual(before);
});

// --- a saved base that is gone -----------------------------------------------------------------

interface SetupWorld extends TurnWorld {
  /** What the MC sends of the setup of the thread with this id, while the client follows it. */
  setups?: Map<string, (setup: WorktreeSetupSnapshot | null) => void>;
}

/** The base the scheduled task names. */
const DELETED = "feature/old";

const setupFrom = (baseRef: string) =>
  ({ phase: "running", branch: "hal-c2/nightly", baseRef }) as WorktreeSetupSnapshot;

step(
  "a scheduled task names a deleted branch on a remote whose default is {string}",
  async (ctx: SetupWorld) => {
    await turns(ctx);
    const setups = (ctx.setups = new Map());
    ctx.fake!.override("subscribeWorktreeSetup", (threadId, onSetup) => {
      setups.set(threadId, onSetup);
      // As the MC starts: with the base the task asks for.
      onSetup(setupFrom(DELETED));
      return () => setups.delete(threadId);
    });
  },
);

step("the task launches in a new worktree", async (ctx: SetupWorld) => {
  await startRun(ctx, 0, "preparing");
  (await turns(ctx)).runs[0]!.startedAt = null;
  await sync(ctx);
  expect([...ctx.setups!.keys()]).toEqual(["t1"]);
  expect(await snapshot(ctx)).toContain(`Setting up from ${DELETED}`);
});

step("the worktree starts from that remote's {string}", async (ctx: SetupWorld, trunk: string) => {
  // The named one does not resolve: the MC says which it used (`WorktreeSetup.usable_base`).
  ctx.setups!.get("t1")!(setupFrom(`origin/${trunk}`));
  await settle();
  expect(await snapshot(ctx)).toContain(`Setting up from origin/${trunk}`);
  expect(await snapshot(ctx)).not.toContain(DELETED);
  // Once the agent works there is no setup to follow.
  const run = (await turns(ctx)).runs[0]!;
  Object.assign(run, { status: "running", startedAt: run.requestedAt });
  await sync(ctx);
  expect(ctx.setups!.size).toBe(0);
  expect(await snapshot(ctx)).not.toContain("Setting up");
});
