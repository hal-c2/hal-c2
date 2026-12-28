// A secret an agent asks for (features/mc/orchestration/mcp-server.feature): the card is a
// question whose answer is marked `secret` (secret_requests.ex).
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { thread } from "../fakeClient.ts";
import {
  activity,
  hostState,
  latestTurn,
  openThread,
  questionRequest,
  recorded,
  updateThread,
  type ThreadWorld,
} from "../threadWorld.ts";
import { findObject, pressKey, settle, typeText } from "../world.ts";

const SECRET = "sesame-street-42";

const caller = (ctx: ThreadWorld) => (ctx.thread ?? thread()).title;

step(
  "thread {string} in {string} runs on {string} in full-access mode and default interaction mode",
  (ctx: ThreadWorld, title: string, project: string, driver: string) => {
    ctx.projectTitle = project;
    ctx.thread = {
      ...thread(),
      title,
      modelSelection: { instanceId: driver, model: "gpt-5.2" },
      runtimeMode: "full-access",
      interactionMode: "default",
      activities: [],
    } as unknown as NonNullable<ThreadWorld["thread"]>;
  },
);

step("{string} has a turn running on {string}", async (ctx: ThreadWorld, title: string) => {
  expect(caller(ctx)).toBe(title);
  ctx.readsTerminal = true;
  await openThread(ctx, {
    ...ctx.thread!,
    session: { status: "running" },
    latestTurn: latestTurn("turn-1", 0),
  } as never);
});

step("an agent asks for a secret", async (ctx: ThreadWorld) => {
  const card = questionRequest(
    "secret-1",
    [{ id: "secret", header: "GitHub token", question: "To push.", options: [], secret: true }],
    1,
  );
  await updateThread(ctx, () => ({ activities: [card] }) as never);
  const screen = await settle(ctx);
  expect(screen).toContain("GitHub token");
  expect(findObject(ctx, "userInputAnswer").get("focused")).toBe(true);
  // The field comes up empty, whatever was entered on an earlier card.
  expect(findObject(ctx, "userInputAnswer").get("text")).toBe("");
});

step("the user types the secret into the card", async (ctx: ThreadWorld) => {
  // A letter at a time: none of them may show, not even the last one.
  for (let typed = 1; typed <= SECRET.length; typed += 1) {
    await typeText(ctx, SECRET[typed - 1]!);
    expect(await settle(ctx)).toMatch(new RegExp(`(?<!•)•{${typed}}(?!•)`));
  }
});

/** Answers the card and checks the agent got the value as it was typed. */
async function submit(ctx: ThreadWorld) {
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(recorded(ctx, "respondUserInput").map((args) => args.slice(1, 3))).toEqual([
    ["secret-1", { secret: SECRET }],
  ]);
}

// A terminal's screen reader reads the cells of the screen: they are all there is to it.
step("it is read out by screen readers as hidden, never as its value", async (ctx: ThreadWorld) => {
  const screen = await settle(ctx);
  expect(screen).toContain("•".repeat(SECRET.length));
  await submit(ctx);
  expect(await settle(ctx)).not.toContain(SECRET);
  // Nor did any frame on the way: a letter in the clear would be among the card's cells.
  expect(ctx.terminal!.written).not.toContain(SECRET);
  expect(ctx.clipboard).toEqual([]);
});

// A terminal has no form a password manager could fill in or save. What would keep the value
// here is the client: the prompt's draft and its history, and the card when it comes again.
step("it is not offered a saved login or kept by a password manager", async (ctx: ThreadWorld) => {
  await submit(ctx);
  await updateThread(ctx, () => ({ activities: [] }) as never);
  await settle(ctx);
  expect(hostState(ctx, "mode")).toBe("compose");
  expect(hostState(ctx, "composer").text).toBe("");
  await pressKey(ctx, "Up");
  expect(await settle(ctx)).not.toContain(SECRET);
  expect(hostState(ctx, "composer").text).toBe("");

  const again = questionRequest(
    "secret-2",
    [{ id: "secret", header: "GitHub token", question: "Again.", options: [], secret: true }],
    2,
  );
  await updateThread(ctx, () => ({ activities: [again] }) as never);
  await settle(ctx);
  expect(findObject(ctx, "userInputAnswer").get("text")).toBe("");
  // What was written for a question nobody answered goes to the prompt's draft; a secret does not.
  await typeText(ctx, SECRET);
  const closed = activity("secret-2-closed", 3, {
    kind: "user-input.resolved",
    payload: { ...(again.payload as object), requestStatus: "cancelled" },
  });
  await updateThread(ctx, () => ({ activities: [again, closed] }) as never);
  await settle(ctx);
  expect(hostState(ctx, "mode")).toBe("compose");
  expect(hostState(ctx, "composer").text).toBe("");
});
