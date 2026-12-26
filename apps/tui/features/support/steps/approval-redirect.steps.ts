// features/timeline/approvals-and-questions.feature on the terminal client: a message sent
// while approvals wait. The client declines each, then steers with the message
// (`runtime-request.respond`, `message.dispatch`). The fake MC queues a message behind the
// turn unless it comes as a steer, as the real one does with follow-ups set to queue.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { clickText, hostState, recorded, settle, timelineText } from "../threadWorld.ts";
import { addItem, setRequest, startRun, turns, type TurnWorld } from "../turnWorld.ts";
import { snapshot } from "../world.ts";
import { queueRun, steerInto } from "./queue-steer.steps.ts";

const REQUESTS = { "approval-a": "rm -rf build", "approval-b": "npm publish" };

/** What the message found when it arrived: the requests the MC had no answer for yet. */
type RedirectWorld = TurnWorld & { unansweredAtSend?: string[]; waitingRun?: string };

step("the agent is waiting for the user to approve two commands", async (ctx: RedirectWorld) => {
  ctx.waitingRun = await startRun(ctx, 5, "waiting");
  for (const [requestId, prompt] of Object.entries(REQUESTS))
    await addItem(ctx, "approval_request", { requestId, requestKind: "command", prompt });
  expect(hostState(ctx, "approvals").count).toBe(2);
  ctx.respond!.approve = async (_thread, requestId, decision) => {
    // The answer takes a moment to reach the provider.
    await settle();
    await setRequest(ctx, requestId, { status: "resolved", decision });
  };
});

step("follow-ups are set to queue", (ctx: RedirectWorld) => {
  ctx.fake!.override("sendReply", async (...args: unknown[]) => {
    const fixture = await turns(ctx);
    ctx.unansweredAtSend = fixture.requests
      .filter((request) => request.status === "pending")
      .map((request) => String(request.id));
    if (args[6] === "steer") await steerInto(ctx, String(args[1]), ctx.waitingRun!);
    else await queueRun(ctx, String(args[1]), 1, 0);
    return undefined;
  });
});

step("both commands are declined without running", async (ctx: RedirectWorld) => {
  await settle();
  expect(recorded(ctx, "approve")).toEqual([
    ["t1", "approval-a", "decline"],
    ["t1", "approval-b", "decline"],
  ]);
  expect(hostState(ctx, "approvals").count).toBe(0);
  await clickText(ctx, "+1 previous tool call");
  const lines = timelineText(ctx);
  for (const command of Object.values(REQUESTS)) {
    const row = lines.filter((line) => line.includes(command));
    expect(row).toHaveLength(1);
    expect(row[0]).toContain("Declined");
  }
  expect(await snapshot(ctx)).not.toContain("Approval required");
});

step(
  "the message steers the waiting turn instead of queueing behind it",
  async (ctx: RedirectWorld) => {
    const sent = recorded(ctx, "sendReply");
    expect(sent.map((args) => args[1])).toEqual(["don't run that, just say hi instead"]);
    // The agent heard both answers before the message that redirects it.
    expect(ctx.unansweredAtSend).toEqual([]);
    expect(ctx.turns!.runs.map((run) => run.id)).toEqual([ctx.waitingRun]);
    const screen = await snapshot(ctx);
    expect(screen).toContain("Steered the active turn");
    expect(screen).not.toContain("⏸ queued");
  },
);
