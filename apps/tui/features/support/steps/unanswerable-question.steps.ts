// features/timeline/approvals-and-questions.feature: a question nobody can answer. The MC
// closes it, so the terminal client runs against a real one (support/realMc.ts) whose Codex
// is the MC tests' fake: told "ask nothing", it asks with no question to answer.
import { expect } from "bun:test";
import type { ModelSelection, ThreadId } from "@hal-c2/contracts";
import * as NodeFS from "node:fs";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";

import type { TuiClient } from "../../../src/connection.ts";
import { step } from "../../steps.ts";
import { connected, connectRealMc, fakeAgent, startRealMc } from "../realMc.ts";
import { listedRow, selectThread } from "../threadUi.ts";
import { hostState } from "../threadWorld.ts";
import { boot, pressKey, settle, snapshot, typeText, type World } from "../world.ts";

const TITLE = "Pick a colour";

interface UnanswerableWorld extends World {
  real: TuiClient;
  threadId: ThreadId;
  /** What the fake Codex was sent, one JSON object a line. */
  codexLog: string;
}

/** Resolves once finished turns answered `count` of the user's messages, in the thread and its row. */
async function turnsDone(ctx: UnanswerableWorld, count: number): Promise<void> {
  const answered = Promise.withResolvers<string>();
  const stop = ctx.real.subscribeThread(ctx.threadId, ({ messages, latestTurn }) => {
    const sent = messages.filter((message) => message.role === "user").length;
    if (sent === count && latestTurn?.state === "completed") answered.resolve(latestTurn.turnId);
  });
  const turnId = await answered.promise.finally(stop);
  const listed = Promise.withResolvers<void>();
  const leave = ctx.real.subscribeShell(({ threads }) => {
    const turn = threads.find((thread) => thread.id === ctx.threadId)?.latestTurn;
    if (turn?.turnId === turnId && turn.state === "completed") listed.resolve();
  });
  await listed.promise.finally(leave);
}

/** Resolves once the MC has it that the user saw the thread's last run end, as its row says. */
async function endSeen(ctx: UnanswerableWorld): Promise<void> {
  const seen = Promise.withResolvers<void>();
  const leave = ctx.real.subscribeShell(({ threads }) => {
    const row = threads.find((thread) => thread.id === ctx.threadId);
    const endedAt = row?.latestTurn?.completedAt;
    if (!endedAt || !row?.lastVisitedAt) return;
    if (Date.parse(row.lastVisitedAt) >= Date.parse(endedAt)) seen.resolve();
  });
  await seen.promise.finally(leave);
}

step(
  "the agent asked a question that has no options and allows no custom answer",
  async (ctx: UnanswerableWorld) => {
    const logs = NodeFS.mkdtempSync(NodePath.join(process.env.TMPDIR ?? NodeOS.tmpdir(), "codex-"));
    ctx.cleanups.push(() => NodeFS.rmSync(logs, { recursive: true, force: true }));
    ctx.codexLog = NodePath.join(logs, "requests.log");
    const codex = fakeAgent("fake_codex.py", { FAKE_CODEX_LOG: ctx.codexLog });
    const mc = await startRealMc({
      before: `Application.put_env(:hal_c2, :codex_command, ${codex})`,
    });
    ctx.cleanups.push(() => mc.stop());
    const real = await connectRealMc(mc);
    ctx.cleanups.push(() => real.dispose());
    ctx.real = real;
    ctx.hostClient = real;
    await connected(real);

    const cwd = NodePath.join(mc.home, "shop");
    const projectId = await real.createProject(cwd);
    ctx.threadId = await real.createThread({
      projectId,
      projectCwd: cwd,
      title: TITLE,
      modelSelection: { instanceId: "codex", model: "gpt-5" } as ModelSelection,
      firstMessage: "hello",
      attachments: [],
      runtimeMode: "full-access",
      interactionMode: "default",
      branch: null,
      worktreePath: null,
      createWorktree: false,
      startFromOrigin: false,
    });
    await turnsDone(ctx, 1);
    // The background opened the client on the fake MC; it starts again on this one.
    await ctx.app?.destroy();
    ctx.host?.destroy();
    delete ctx.app;
    delete ctx.host;
    await boot(ctx);
    await settle(ctx);
    await selectThread(ctx, TITLE);
    await settle(ctx);
    await typeText(ctx, "ask nothing");
    await pressKey(ctx, "Enter");
  },
);

step(
  "the question is closed as unanswerable and the turn stops waiting",
  async (ctx: UnanswerableWorld) => {
    await turnsDone(ctx, 2);
    // The user has the thread open, so its end is seen: the client tells the MC, whose row
    // says Done until then.
    await endSeen(ctx);
    await settle(ctx);
    // Nothing waits for the user: not the composer, the open thread or its row.
    expect(hostState(ctx, "userInput")).toMatchObject({ pending: false, active: false });
    expect(listedRow(ctx, TITLE)!.thread).toMatchObject({
      status: "ready",
      statusLabel: null,
      unread: false,
    });
    const screen = await snapshot(ctx);
    expect(screen).toMatch(new RegExp(`${TITLE} +Idle`));
    expect(screen).toContain("Send ⏎");
    // The client reads the question as closed, with nothing in it to answer.
    const asked = ctx.real
      .peekThread(ctx.threadId)!
      .activities.filter((activity) => activity.kind.startsWith("user-input."));
    expect(asked).toHaveLength(1);
    expect(asked[0]).toMatchObject({
      kind: "user-input.resolved",
      payload: { requestStatus: "cancelled", questions: [] },
    });
  },
);

step("the agent is not given an answer", (ctx: UnanswerableWorld) => {
  // The fake Codex logs what it is answered before it ends its turn.
  const answers = NodeFS.readFileSync(ctx.codexLog, "utf8")
    .trim()
    .split("\n")
    .map((line) => JSON.parse(line))
    .filter((logged) => logged.method === "response" && logged.params.id === "input-1");
  expect(answers.map((logged) => logged.params.result)).toEqual([{ answers: {} }]);
});
