// features/providers/claude.feature on the terminal client: what outlives a Claude turn. The
// thread's title, which the user or Claude's own /rename changes, and a task list Claude left
// unfinished. The MC names the session (claude/thread_runtime.ex, `name_session/1` and
// `renamed/2`) and keeps each list with its run (orchestration/turn_writer.ex, `write_todo/4`),
// a step still "running" after the turn ended; the steps send that and read the screen.
import { expect } from "bun:test";

import { buildThreadReplyTurn } from "../../../src/connection.ts";
import { step } from "../../steps.ts";
import { thread as baseThread } from "../fakeClient.ts";
import { listedTitles, rename } from "../threadUi.ts";
import { openThread, recorded, settle } from "../threadWorld.ts";
import {
  addItem,
  setThread,
  settleRun,
  startRun,
  sync,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { pressKey, snapshot, typeText } from "../world.ts";
import { showsTitle } from "./launch-title.steps.ts";
import { noList, planRows, writeTodos } from "./opencode-turns.steps.ts";

interface BetweenTurnsWorld extends TurnWorld {
  /** Read by "the thread is titled": Claude's rename came first (terminal.steps.ts). */
  acted?: boolean;
}

const CLAUDE = { instanceId: "claude", model: "claude-opus-4-7" };
const CODEX = { instanceId: "codex", model: "gpt-5.5" };

/** A Claude thread whose first turn is over, so it has a session. */
async function openAfterATurn(ctx: BetweenTurnsWorld) {
  await openThread(ctx, { ...baseThread(), modelSelection: CLAUDE } as never);
  await startRun(ctx, 120);
  await addItem(ctx, "assistant_message", { text: "Looked at it." });
  await settleRun(ctx, "completed", 10);
}

/** The MC's new title, in the list and on the open thread. */
async function mcTitles(ctx: BetweenTurnsWorld, title: string) {
  const { threads, ...rest } = ctx.fake!.latestShell();
  ctx.fake!.emitShell({
    ...rest,
    threads: threads.map((row) => (row.id === ctx.thread!.id ? { ...row, title } : row)),
  } as never);
  await setThread(ctx, { title });
}

// --- The thread's title ----------------------------------------------------------------------------

const RENAMED = "Checkout rounding";

step(
  "the user renamed a thread with an existing Claude session",
  async (ctx: BetweenTurnsWorld) => {
    await openAfterATurn(ctx);
    await rename(ctx, "Thread one", RENAMED);
    await mcTitles(ctx, RENAMED);
  },
);

step("the next turn starts", async (ctx: BetweenTurnsWorld) => {
  await typeText(ctx, "Go on");
  await pressKey(ctx, "Enter");
  await settle();
});

step("Claude lists that session under the new thread title", async (ctx: BetweenTurnsWorld) => {
  // The MC names the session after the thread as its turn starts, so the title has to be with
  // it by then, and the message, on the same thread, brings no other.
  expect(
    ctx
      .fake!.calls.map(({ method }) => method)
      .filter((method) => method === "renameThread" || method === "sendReply"),
  ).toEqual(["renameThread", "sendReply"]);
  expect(recorded(ctx, "renameThread")).toEqual([["t1", RENAMED]]);
  const [thread, text, attachments] = recorded(ctx, "sendReply")[0] as [never, string, never];
  const turn = buildThreadReplyTurn({ thread, messageId: "m1" as never, text, attachments });
  expect(turn).toMatchObject({ threadId: "t1", message: { text: "Go on" } });
  expect(Object.keys(turn).filter((key) => /title/i.test(key))).toEqual([]);
  await showsTitle(ctx, RENAMED);
});

step(
  "Claude confirms {string} in the current thread",
  async (ctx: BetweenTurnsWorld, command: string) => {
    await openAfterATurn(ctx);
    await typeText(ctx, command);
    await pressKey(ctx, "Enter");
    await settle();
    // It is Claude's command: it goes out as typed and nothing is renamed on this side.
    expect(recorded(ctx, "sendReply").map(([, text]) => text)).toEqual([command]);
    expect(recorded(ctx, "renameThread")).toEqual([]);
    await showsTitle(ctx, "Thread one");
    await startRun(ctx, 5);
    await settleRun(ctx, "completed", 2);
    await mcTitles(ctx, command.replace("/rename ", ""));
    expect(listedTitles(ctx)).not.toContain("Thread one");
    ctx.acted = true;
  },
);

// --- The task list Claude left unfinished -----------------------------------------------------------

step("a Claude turn ended with tasks still unfinished", async (ctx: BetweenTurnsWorld) => {
  await openThread(ctx, { ...baseThread(), modelSelection: CLAUDE } as never);
  await startRun(ctx, 120);
  await writeTodos(
    ctx,
    [
      ["Read the code", "completed"],
      ["Write the test", "running"],
      ["Update the docs", "pending"],
    ],
    "claudeAgent",
  );
  expect(await planRows(ctx)).toContain("⟳ Write the test");
  await settleRun(ctx, "completed", 10);
});

step("the composer still shows the task list", async (ctx: BetweenTurnsWorld) => {
  const rows = await planRows(ctx);
  expect(rows[0]).toBe("◆ Plan · 1/3 done");
  expect(rows).toHaveLength(4);
  // It is kept with the composer, under the conversation.
  const screen = await snapshot(ctx);
  expect(screen.indexOf("Update the docs")).toBeGreaterThan(screen.indexOf("Worked for"));
});

step("no task is marked as being worked on now", async (ctx: BetweenTurnsWorld) => {
  expect((await planRows(ctx)).slice(1)).toEqual([
    "✓ Read the code",
    "○ Write the test",
    "○ Update the docs",
  ]);
  expect(await snapshot(ctx)).not.toContain("⟳");
});

const FINISHED = [
  ["Read the code", "completed"],
  ["Write the test", "completed"],
  ["Update the docs", "completed"],
] as const;

step(
  "Claude finishes every task, or the thread switches to another provider",
  async (ctx: BetweenTurnsWorld) => {
    // The other provider first: the list is Claude's, and is back with Claude.
    await setThread(ctx, { modelSelection: CODEX });
    await noList(ctx);
    await startRun(ctx, 60);
    await noList(ctx);
    await settleRun(ctx, "completed", 5);
    await setThread(ctx, { modelSelection: CLAUDE });
    expect((await planRows(ctx))[0]).toBe("◆ Plan · 1/3 done");
    // Claude goes on with it: the step it works on is marked again until all are done.
    await startRun(ctx, 30);
    expect(await planRows(ctx)).toContain("⟳ Write the test");
    await writeTodos(ctx, FINISHED, "claudeAgent");
  },
);

step("the task list is no longer shown", async (ctx: BetweenTurnsWorld) => {
  await noList(ctx);
  await settleRun(ctx, "completed", 20);
  await sync(ctx);
  await noList(ctx);
  expect((await turns(ctx)).plans.at(-1)!.status).toBe("completed");
});
