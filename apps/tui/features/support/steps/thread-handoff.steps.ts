// mc/orchestration/mcp-queue-project-and-pull-request-tools.feature on the terminal client: what
// a thread shows once its agent took it to a worktree. The MC ends the run that asked and starts
// the next in the worktree (apps/server-ex); the fake plays back what it sends.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { listedRow } from "../threadUi.ts";
import { clickText, timelineText } from "../threadWorld.ts";
import {
  addItem,
  setThread,
  settleRun,
  startRun,
  sync,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { snapshot } from "../world.ts";

const PROMPT = "Go on with the tax in the worktree";

interface HandoffWorld extends TurnWorld {
  /** All the terminal said at each moment of the handoff. */
  said?: string[];
}

/** Keeps what the timeline and the screen say now. */
async function note(ctx: HandoffWorld): Promise<string> {
  const said = [...timelineText(ctx), await snapshot(ctx)].join("\n");
  (ctx.said ??= []).push(said);
  return said;
}

step(
  "thread {string} in {string} runs in full-access mode with a turn running on {string}",
  async (ctx: TurnWorld, title: string, _project: string, provider: string) => {
    await turns(ctx);
    await setThread(ctx, { title });
    await startRun(ctx, 40);
    expect(ctx.thread).toMatchObject({
      title,
      runtimeMode: "full-access",
      session: { status: "running" },
      modelSelection: { instanceId: provider },
    });
  },
);

step(
  "thread {string} in {string} has a turn running and two queued messages",
  async (ctx: TurnWorld, title: string) => {
    const listed = ctx.fake!.latestShell();
    const [own] = listed.threads;
    ctx.fake!.emitShell({
      ...listed,
      threads: [
        { ...own!, title: ctx.thread!.title },
        { ...own!, id: title, title },
      ],
    } as never);
    expect(listedRow(ctx, title)).toBeDefined();
  },
);

step(
  "the agent of {string} hands off to a worktree on new branch {string} with a continuation prompt",
  async (ctx: HandoffWorld, _caller: string, branch: string) => {
    const worktreePath = `/worktrees/${branch}`;
    await addItem(ctx, "dynamic_tool", {
      toolName: "mcp__hal-c2__hal_c2_worktree_handoff",
      input: { branch, continuationPrompt: PROMPT },
      status: "running",
    });
    await setThread(ctx, { branch, worktreePath });
    // The MC ends the run that asked as one that finished, its open calls with it.
    await settleRun(ctx, "completed", 40);
    expect(await note(ctx)).toContain("Worked for 40s");
  },
);

step("the continuation starts in the worktree", async (ctx: HandoffWorld) => {
  await startRun(ctx);
  const { messages } = await turns(ctx);
  Object.assign(messages.at(-1)!, { text: PROMPT, createdBy: "agent" });
  await sync(ctx);
  expect(ctx.thread).toMatchObject({ branch: "feature/x", worktreePath: "/worktrees/feature/x" });
  expect(await note(ctx)).toContain(PROMPT);
});

step(
  "the thread does not show the run before the handoff as interrupted",
  async (ctx: HandoffWorld) => {
    // The work of that run reads as done too, once it is unfolded.
    await clickText(ctx, "Worked for");
    expect(await note(ctx)).toContain("⚙ Hand off thread to a git worktree ✓");
    expect(ctx.said).toHaveLength(3);
    for (const said of ctx.said!) {
      expect(said).not.toMatch(/interrupted|stopped|cancelled|failed|restarted|shut down|resume/i);
    }
  },
);
