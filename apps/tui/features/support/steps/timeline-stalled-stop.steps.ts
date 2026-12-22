// timeline/approvals-and-questions.feature, Stop on a stalled run (upstream #30695): the
// provider never says the run ended, so the MC closes what it left waiting. Each runtime
// request goes "cancelled", its approval or question item with it, and the run ends
// interrupted. The terminal then offers no way to answer either one.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { recorded, hostState } from "../threadWorld.ts";
import {
  addItem,
  setItem,
  setRequest,
  settleRun,
  startRun,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { findObject, pressKey, settle, snapshot } from "../world.ts";

const QUESTION = "Which database?";

step("a stalled run is waiting for approval or an answer", async (ctx: TurnWorld) => {
  await startRun(ctx, 30);
  await addItem(ctx, "approval_request", {
    id: "item-approval",
    requestId: "request-a",
    requestKind: "command",
    prompt: "npm test",
    status: "waiting",
  });
  await addItem(ctx, "user_input_request", {
    id: "item-question",
    requestId: "request-q",
    status: "waiting",
    questions: [
      {
        id: "q1",
        header: "Database",
        question: QUESTION,
        options: ["Postgres", "SQLite"].map((label) => ({ label, description: label })),
      },
    ],
  });
  await settle(ctx);
  // Both wait on the user, and both can be answered.
  expect(hostState(ctx, "approvals")).toMatchObject({ count: 1, canRespond: true });
  expect(findObject(ctx, "approvals").get("visible")).toBe(true);
  expect(hostState(ctx, "userInput")).toMatchObject({ pending: true, requestId: "request-q" });
  const screen = await snapshot(ctx);
  expect(screen).toContain(QUESTION);
  expect(screen).toContain("Approval required");
  expect(screen).toContain("^A Approve");
});

step("the user stops it and the provider never reports completion", async (ctx: TurnWorld) => {
  // Esc first sets the open question aside, then stops the turn.
  await pressKey(ctx, "Esc");
  await settle(ctx);
  expect(hostState(ctx, "userInput").deferred).toBe(true);
  expect(recorded(ctx, "interrupt")).toEqual([]);
  await pressKey(ctx, "Esc");
  await settle(ctx);
  expect(recorded(ctx, "interrupt")).toEqual([["t1"]]);
  // The MC closes what the run left waiting, since the provider never will.
  for (const id of ["request-a", "request-q"]) {
    await setRequest(ctx, id, { status: "cancelled" });
  }
  await setItem(ctx, "item-approval", { status: "cancelled" });
  await setItem(ctx, "item-question", { status: "cancelled", questions: [] });
  await settleRun(ctx, "interrupted", 30);
  expect((await turns(ctx)).runs.at(-1)!.status).toBe("interrupted");
});

step(
  "the interrupted request no longer offers a response on any client",
  async (ctx: TurnWorld) => {
    await settle(ctx);
    expect(hostState(ctx, "approvals")).toMatchObject({ count: 0, canRespond: false });
    expect(findObject(ctx, "approvals").get("visible")).toBe(false);
    expect(hostState(ctx, "userInput").pending).toBe(false);
    expect(findObject(ctx, "pendingUserInput").get("visible")).toBe(false);
    expect(hostState(ctx, "mode")).toBe("compose");
    // The keys that answered do nothing now.
    for (const key of ["Ctrl+A", "Ctrl+S", "Ctrl+R"]) await pressKey(ctx, key);
    await settle(ctx);
    expect(recorded(ctx, "approve")).toEqual([]);
    expect(recorded(ctx, "respondUserInput")).toEqual([]);
    const screen = await snapshot(ctx);
    expect(screen).not.toContain("Approval required");
    expect(screen).not.toContain("^A Approve");
    expect(screen).not.toContain("Submit answer");
  },
);
