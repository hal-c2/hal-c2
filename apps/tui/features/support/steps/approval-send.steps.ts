// features/timeline/approvals-and-questions.feature on the terminal client: what a send does
// to an approval that waits. Only a message that reaches the agent declines it, and one whose
// decline fails is not sent.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { hostState, recorded, settle as settleThread } from "../threadWorld.ts";
import { statusText } from "../threadUi.ts";
import { addItem, setRequest, startRun, type TurnWorld } from "../turnWorld.ts";
import { pressKey, settle, snapshot, typeText } from "../world.ts";
import { callsTo, composer } from "./composer.steps.ts";
import { providers, serverReports } from "./slice-controls.steps.ts";
import { queueRun } from "./queue-steer.steps.ts";

const COMMAND = "rm -rf build";
const MESSAGE = "just say hi instead";

type SendWorld = TurnWorld & {
  /** What the send does instead of reaching the agent. */
  readonly instead?: () => void | Promise<void>;
};

step("the agent is waiting for the user to approve a command", async (ctx: SendWorld) => {
  await startRun(ctx, 5, "waiting");
  await addItem(ctx, "approval_request", {
    requestId: "approval-a",
    requestKind: "command",
    prompt: COMMAND,
  });
  ctx.respond!.approve = async (_thread, requestId, decision) => {
    await setRequest(ctx, requestId, { status: "resolved", decision });
  };
  await settle(ctx);
  expect(await snapshot(ctx)).toContain("Approval required");
});

async function send(ctx: SendWorld, text: string) {
  await typeText(ctx, text);
  await settle(ctx);
  // The command menu takes the first Enter: Esc leaves the words as typed.
  if (hostState(ctx, "select").open) await pressKey(ctx, "Escape");
  expect(composer(ctx).text).toBe(text);
  await pressKey(ctx, "Enter");
  await settle(ctx);
}

step('the user runs a slash command such as "/plan"', async (ctx: SendWorld) => {
  await send(ctx, "/plan");
  // The command did what it is for.
  expect(callsTo(ctx, "setInteractionMode").map(({ args }) => args)).toEqual([["t1", "plan"]]);
  expect(composer(ctx).interactionMode).toBe("plan");
  expect(composer(ctx).text).toBe("");
});

step("the user sends a draft the composer refuses", async (ctx: SendWorld) => {
  // The thread's model runs on an account that is signed out.
  await serverReports(
    ctx,
    providers(() => ({ status: "error", auth: { status: "unauthenticated" } })),
  );
  await send(ctx, MESSAGE);
  expect(statusText(ctx)).toStartWith("Not sent:");
  expect(composer(ctx).text).toBe(MESSAGE);
});

step("the user edits a message already in the queue", async (ctx: SendWorld) => {
  const runId = await queueRun(ctx, "then run the tests", 1, 0);
  ctx.host!.dispatch("composer.queue.edit", { runId });
  await settle(ctx);
  expect(composer(ctx).text).toBe("then run the tests");
  await typeText(ctx, " twice");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(callsTo(ctx, "editQueued").map(({ args }) => args.slice(0, 3))).toEqual([
    ["t1", runId, "then run the tests twice"],
  ]);
});

step("the command is still waiting for approval", async (ctx: SendWorld) => {
  await settleThread();
  await settle(ctx);
  expect(recorded(ctx, "approve")).toEqual([]);
  expect(callsTo(ctx, "sendReply")).toEqual([]);
  expect(hostState(ctx, "approvals").count).toBe(1);
  const screen = await snapshot(ctx);
  expect(screen).toContain("Approval required");
  expect(screen).toContain(COMMAND);
});

step("the environment refuses the decline", (ctx: SendWorld) => {
  ctx.respond!.approve = async () => {
    throw new Error("provider is restarting");
  };
});

step("the user sends a message instead of deciding", (ctx: SendWorld) => send(ctx, MESSAGE));

step("the message is not sent and stays in the composer", async (ctx: SendWorld) => {
  await settleThread();
  await settle(ctx);
  expect(recorded(ctx, "approve")).toEqual([["t1", "approval-a", "decline"]]);
  expect(callsTo(ctx, "sendReply")).toEqual([]);
  expect(composer(ctx).text).toBe(MESSAGE);
  expect(await snapshot(ctx)).toContain(MESSAGE);
});

step("the user is told the approval could not be declined", async (ctx: SendWorld) => {
  expect(statusText(ctx)).toBe(
    "send failed: The approval could not be declined: provider is restarting",
  );
  // It waits as before, to be answered or declined again.
  expect(hostState(ctx, "approvals").count).toBe(1);
  expect(await snapshot(ctx)).toContain("Approval required");
});
