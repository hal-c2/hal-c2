// threads/worktree-setup.feature on the terminal client: what the conversation says of a
// worktree's setup once the first message is edited, and of one that could not be made. The MC
// names the missing base branch (apps/server-ex); the fakes play back what it sends.
import { expect } from "bun:test";
import type { OrchestrationV2ThreadLaunchInput } from "@hal-c2/contracts";

import { projectKey } from "../../../src/host/sidebarState.ts";
import { step } from "../../steps.ts";
import { listRefsResult, ref } from "../cloneWorld.ts";
import { project } from "../fakeClient.ts";
import { launchClient } from "../launchClient.ts";
import { chooseCommand } from "../threadUi.ts";
import { hostState, settle, timelineText } from "../threadWorld.ts";
import { addItem, settleRun, startRun, sync, turns, type TurnWorld } from "../turnWorld.ts";
import { pressKey, snapshot } from "../world.ts";
import { typeIntoPrompt } from "./composer.steps.ts";

interface LaunchWorld extends TurnWorld {
  launches?: OrchestrationV2ThreadLaunchInput[];
}

const SETUP = /Preparing (workspace|worktree)|Starting setup script|Setting up/;

const conversation = (ctx: TurnWorld) => timelineText(ctx).join("\n");

/** Neither the timeline nor anything else on the screen speaks of a setup. */
async function expectNoSetup(ctx: TurnWorld) {
  expect(conversation(ctx)).not.toMatch(SETUP);
  expect(await snapshot(ctx)).not.toMatch(SETUP);
}

// --- The first message edited after its setup ended ------------------------------------------

step("the first turn in a new worktree finished", async (ctx: TurnWorld) => {
  const fixture = await turns(ctx);
  const run = fixture.runs[0]!;
  const setup = {
    id: `turn-item:workspace-preparation:${run.id}`,
    title: "Starting setup script",
    input: "Preparing workspace",
  };
  await addItem(ctx, "command_execution", { ...setup, status: "running" });
  // While it runs the conversation does say so.
  expect(conversation(ctx)).toMatch(SETUP);
  Object.assign(fixture.items.at(-1)!, { status: "completed", completedAt: run.requestedAt });
  Object.assign(run, { status: "running", startedAt: run.requestedAt });
  await addItem(ctx, "assistant_message", { id: "answer-1", text: "Added the tax." });
  await addItem(ctx, "checkpoint", { files: [] });
  // The folder as it was before the thread's first turn (`HalC2.Checkpoint.baselines`).
  const { checkpoints } = fixture;
  checkpoints.unshift({
    ...checkpoints.at(-1)!,
    id: "checkpoint-0",
    runId: null,
    ordinalWithinScope: 0,
    appRunOrdinal: null,
  });
  await settleRun(ctx, "completed", 5);
  await expectNoSetup(ctx);
});

step("the user edits and resends its first message", async (ctx: TurnWorld) => {
  // The MC only marks what was rewound; the setup's item stays in what the client holds.
  ctx.fake!.override("revertCheckpoint", async () => {
    const { runs, checkpoints } = await turns(ctx);
    runs[0]!.status = "rolled_back";
    checkpoints.at(-1)!.status = "stale";
    await sync(ctx);
  });
  await chooseCommand(ctx, "Edit from a message…");
  await pressKey(ctx, "Enter");
  await pressKey(ctx, "Enter");
  await settle();
  // Turn 0: the thread's start.
  expect(ctx.fake!.calls.find((call) => call.method === "revertCheckpoint")?.args[1]).toBe(0);
  expect(hostState(ctx, "composer")).toMatchObject({ text: "Add tax to the cart" });
  await expectNoSetup(ctx);
  await typeIntoPrompt(ctx, " and shipping");
  await pressKey(ctx, "Enter");
  await settle();
  expect(ctx.fake!.calls.findLast((call) => call.method === "sendReply")?.args[1]).toBe(
    "Add tax to the cart and shipping",
  );
});

step("completed setup stays hidden throughout the replacement turn", async (ctx: TurnWorld) => {
  await startRun(ctx, 0, "starting");
  // Nor the closed row of the first turn's work, which holds it.
  expect(conversation(ctx)).not.toContain("Worked for");
  await expectNoSetup(ctx);
  const { runs } = await turns(ctx);
  Object.assign(runs.at(-1)!, { status: "running", startedAt: runs.at(-1)!.requestedAt });
  await addItem(ctx, "command_execution", { title: "Ran a command", input: "mix test" });
  await expectNoSetup(ctx);
  await addItem(ctx, "assistant_message", { id: "answer-2", text: "Added both." });
  await settleRun(ctx, "completed", 5);
  expect(conversation(ctx)).toContain("Added both.");
  await expectNoSetup(ctx);
});

// --- A base branch that is gone --------------------------------------------------------------

step(
  "the user starts a new worktree thread from the missing branch {string}",
  async (ctx: LaunchWorld, branch: string) => {
    ctx.launches = [];
    ctx.fake!.override(
      "createThread",
      launchClient((launch) => ctx.launches!.push(launch)).createThread,
    );
    // The list still has the branch: it was deleted after it was read.
    ctx.fake!.override("listRefs", async () =>
      listRefsResult(true, [ref("main", { current: true }), ref(branch)]),
    );
    ctx.host!.dispatch("thread.new", { projectKey: projectKey(project.id) });
    await settle();
    ctx.host!.dispatch("newThread.workspaceMode", { mode: "new-worktree" });
    await settle();
    ctx.host!.dispatch("newThread.branch", { name: branch });
    await settle();
    await typeIntoPrompt(ctx, "Build the landing page");
    await pressKey(ctx, "Enter");
    await ctx.host!.settled();
    await settle();
    expect(ctx.launches![0]).toMatchObject({
      workspaceStrategy: { type: "worktree", baseRef: branch },
    });
  },
);

step(
  "the launch error says the base branch {string} was not found",
  async (ctx: LaunchWorld, branch: string) => {
    // The MC has made the thread by then: its first run fails with the reason (`WorktreeSetup`).
    const { threadId, title } = ctx.launches![0]!;
    ctx.thread = { ...ctx.thread!, id: threadId, title, branch: null, worktreePath: null } as never;
    const listed = ctx.fake!.latestShell();
    ctx.fake!.emitShell({
      ...listed,
      threads: [...listed.threads, { ...listed.threads[0]!, id: threadId, title }],
    } as never);
    delete ctx.turns;
    await startRun(ctx, 0, "preparing");
    const { runs } = await turns(ctx);
    const reason = `Could not create the worktree: the base branch "${branch}" was not found.`;
    await addItem(ctx, "error", {
      id: `turn-item:workspace-preparation-failure:${String(runs[0]!.id)}`,
      status: "failed",
      title: "Workspace preparation failed",
      failure: { class: "validation_error", message: reason, code: null, retryable: false },
    });
    await settleRun(ctx, "failed", 1);
    expect(conversation(ctx)).toContain("Workspace preparation failed");
    expect(conversation(ctx).replace(/\s+/g, " ")).toContain(reason);
    // On the screen too, wherever the line breaks.
    expect((await snapshot(ctx)).replace(/\s+/g, " ")).toContain(`"${branch}" was not found.`);
  },
);
