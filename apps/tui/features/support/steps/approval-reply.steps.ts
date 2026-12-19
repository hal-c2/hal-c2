// features/providers/claude.feature on the terminal client: declining an approval with
// a typed reply (Alt+R) and what the client does when the MC refuses it. The fake MC
// answers as #2941's does: it keeps the reply on the request and its approval item.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { PROVIDERS } from "../fakeClient.ts";
import {
  clickText,
  hostState,
  openThread,
  recorded,
  settle,
  timelineText,
} from "../threadWorld.ts";
import { addItem, setItem, setRequest, startRun, turns, type TurnWorld } from "../turnWorld.ts";
import { pasteBytes, pressKey, resize, snapshot, typeText } from "../world.ts";
import { PNG, composer, prepareHost, type ComposerWorld } from "./composer.steps.ts";

type ReplyWorld = TurnWorld &
  ComposerWorld & {
    /** The item of each request, so the fake MC can put the reply on it. */
    itemOf?: Map<string, string>;
  };

async function openClaudeThread(ctx: ReplyWorld) {
  prepareHost(ctx);
  await openThread(ctx, undefined, { providers: PROVIDERS });
  await startRun(ctx);
  ctx.itemOf = new Map();
}

async function askApproval(ctx: ReplyWorld, requestId: string, prompt: string) {
  ctx.itemOf!.set(
    requestId,
    await addItem(ctx, "approval_request", {
      requestId,
      requestKind: "command",
      prompt,
    }),
  );
}

// What the MC does with a reply to a Claude approval: the request is declined and keeps it.
function mcAcceptsReplies(ctx: ReplyWorld) {
  ctx.respond!.approve = async (_thread, requestId, decision, feedback) => {
    await setRequest(ctx, requestId, { status: "resolved", decision });
    if (feedback !== undefined) await setItem(ctx, ctx.itemOf!.get(requestId)!, { feedback });
  };
}

step("a Claude subagent waits on approval to run a command", async (ctx: ReplyWorld) => {
  await openClaudeThread(ctx);
  mcAcceptsReplies(ctx);
  await askApproval(ctx, "agent-1", "npm test");
});

step("the parent thread waits on an approval of its own", async (ctx: ReplyWorld) => {
  await askApproval(ctx, "parent-1", "git push");
  expect(hostState(ctx, "approvals").count).toBe(2);
});

step(
  "the user types {string} and sends it as the answer to the subagent's approval",
  async (ctx: ReplyWorld, reply: string) => {
    // The subagent's approval is the one the panel has highlighted.
    expect(hostState(ctx, "approvals").items.find((item: any) => item.active).requestId).toBe(
      "agent-1",
    );
    await typeText(ctx, reply);
    await pressKey(ctx, "Alt+r");
    await settle();
    await settle();
  },
);

step("the subagent's command is declined with that feedback", async (ctx: ReplyWorld) => {
  expect(recorded(ctx, "approve")).toEqual([
    ["t1", "agent-1", "decline", "run it in a safer manner"],
  ]);
  expect(hostState(ctx, "status")).toEqual({ kind: "success", text: "Declined with your reply." });
});

step("the parent's approval still waits for an answer", async (ctx: ReplyWorld) => {
  expect(hostState(ctx, "approvals").items.map((item: any) => item.requestId)).toEqual([
    "parent-1",
  ]);
  expect(await snapshot(ctx)).toContain("command: git push");
});

step("the reply is shown in the thread without starting a parent turn", async (ctx: ReplyWorld) => {
  // The reply left the prompt, and the answered request shows what was said.
  expect(composer(ctx).text).toBe("");
  // A row's preview is cut to the pane's width: give it room for the reply.
  await resize(ctx, 140);
  // The timeline keeps the latest call of a group in view; the answered one is behind it.
  await clickText(ctx, "+1 previous tool call");
  await settle();
  expect(timelineText(ctx).join("\n")).toContain("You said: run it in a safer manner");
  expect(await snapshot(ctx)).toContain("You said: run it in a safer manner");
  expect((await turns(ctx)).runs).toHaveLength(1);
  expect(recorded(ctx, "sendTurn")).toEqual([]);
});

// --- a reply that cannot be sent -------------------------------------------------------

const REFUSAL = "This approval cannot take feedback.";

step("a Claude thread waiting on a command approval", async (ctx: ReplyWorld) => {
  await openClaudeThread(ctx);
  await askApproval(ctx, "request-1", "rm -rf build");
});

step("the user's feedback for the approval cannot be delivered", async (ctx: ReplyWorld) => {
  await pasteBytes(ctx, PNG, "image/png");
  await settle();
  expect(composer(ctx).attachments).toHaveLength(1);
  ctx.respond!.approve = async () => {
    throw new Error(REFUSAL);
  };
  await typeText(ctx, "run it in a safer manner");
  await pressKey(ctx, "Alt+r");
  await settle();
});

step("the composer still holds the reply", async (ctx: ReplyWorld) => {
  expect(composer(ctx).text).toBe("run it in a safer manner");
  // The reason shows, and the approval waits: ^R still declines without the reply.
  expect(hostState(ctx, "status")).toEqual({
    kind: "error",
    text: `Decline failed: ${REFUSAL}`,
  });
  expect(hostState(ctx, "approvals").count).toBe(1);
  // The status row clips a long reason; its start is on screen.
  expect(await snapshot(ctx)).toContain("Decline failed");
  ctx.respond!.approve = async () => {};
  await pressKey(ctx, "Ctrl+R");
  await settle();
  expect(recorded(ctx, "approve").at(-1)).toEqual(["t1", "request-1", "decline", undefined]);
});

step(
  "attachments in the draft stay there, since feedback is text only",
  async (ctx: ReplyWorld) => {
    expect(composer(ctx).attachments).toHaveLength(1);
  },
);
