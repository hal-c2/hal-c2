// mc/orchestration/recovery-and-idle-sessions.feature: a question asked live whose
// program a restart ended. The fake MC does what HalC2.Orchestration.Recovery does at
// boot: the turn is cut off (`interrupted`, `cutOffBy` "restart", a "Server restarted"
// notice) but the question stays pending and its item waiting, answered by message
// from now on; the thread's row keeps its pending request and has no active run.
import { expect } from "bun:test";

import type { OrchestrationV2ThreadShell } from "@hal-c2/contracts";
import * as DateTime from "effect/DateTime";

import { step } from "../../steps.ts";
import { presentTuiThreadShell } from "../../../src/orchestrationV2Adapter.ts";
import { hostState, recorded, settle } from "../threadWorld.ts";
import { listedRow } from "../threadUi.ts";
import { NOW_MS, addItem, startRun, sync, turns, type TurnWorld } from "../turnWorld.ts";
import { findObject, pressKey, snapshot } from "../world.ts";

const REQUEST = "request-colour";
const QUESTION = "Which colour should the button be?";

/** The thread's shell row as the MC projects it (HalC2.Projection.Shell), through the TUI's adapter. */
async function pushRow(ctx: TurnWorld, fields: Partial<Record<string, unknown>>) {
  const fixture = await turns(ctx);
  const run = fixture.runs.at(-1)!;
  const base = ctx.thread!;
  const at = DateTime.makeUnsafe(new Date(NOW_MS));
  const row = presentTuiThreadShell({
    id: base.id,
    projectId: base.projectId,
    title: base.title,
    providerInstanceId: base.modelSelection.instanceId,
    modelSelection: base.modelSelection,
    runtimeMode: base.runtimeMode,
    interactionMode: base.interactionMode,
    branch: base.branch,
    worktreePath: base.worktreePath,
    pullRequests: [],
    lineage: { rootThreadId: base.id, parentThreadId: null, relationshipToParent: null },
    activeProviderThreadId: "provider-thread-1",
    latestRunId: run.id,
    latestRunRequestedAt: run.requestedAt,
    latestRunStartedAt: run.startedAt,
    latestRunCompletedAt: run.completedAt,
    activeRunId: run.id,
    activityRunStatus: run.status,
    status: run.status,
    pendingRuntimeRequest: { id: REQUEST, kind: "user_input", createdAt: at },
    latestUserMessageAt: run.requestedAt,
    hasActionableProposedPlan: false,
    createdAt: at,
    updatedAt: at,
    archivedAt: null,
    settledOverride: null,
    settledAt: null,
    ...fields,
  } as unknown as OrchestrationV2ThreadShell);
  const snapshot = ctx.fake!.latestShell();
  ctx.fake!.emitShell({
    ...snapshot,
    threads: snapshot.threads.map((thread) => (thread.id === row.id ? row : thread)),
  } as typeof snapshot);
  await settle();
}

step("the agent of {string} asked the user a question", async (ctx: TurnWorld, id: string) => {
  await startRun(ctx, 30);
  expect(ctx.thread!.id as string).toBe(id);
  await addItem(ctx, "user_input_request", {
    requestId: REQUEST,
    status: "waiting",
    questions: [
      {
        id: "colour",
        header: "Colour",
        question: QUESTION,
        options: ["Blue", "Green"].map((label) => ({ label, description: label })),
      },
    ],
  });
  await pushRow(ctx, {});
  expect(hostState(ctx, "mode")).toBe("userInput");
});

step("its program was not reattached when the MC restarted", async (ctx: TurnWorld) => {
  ctx.fake!.emitConnection("reconnecting");
  await settle();
  const fixture = await turns(ctx);
  const at = DateTime.makeUnsafe(new Date(NOW_MS));
  const run = fixture.runs.at(-1)!;
  Object.assign(run, { status: "interrupted", completedAt: at, cutOffBy: "restart" });
  const request = fixture.requests.find((entry) => entry.id === REQUEST)!;
  request.responseCapability = { type: "message" };
  fixture.created += 1;
  fixture.items.push({
    id: `turn-item:server-stop:${String(run.id)}`,
    threadId: ctx.thread!.id,
    runId: run.id,
    nodeId: null,
    providerThreadId: null,
    providerTurnId: null,
    nativeItemRef: null,
    parentItemId: null,
    ordinal: fixture.items.length,
    type: "system_notice",
    status: "completed",
    title: "Server restarted",
    message: "Cancelled because the server restarted before the provider work completed.",
    startedAt: at,
    completedAt: at,
    updatedAt: at,
  });
  // The question's item is not cut off with its run: it stays waiting.
  expect(fixture.items.find((item) => item.requestId === REQUEST)!.status).toBe("waiting");
  ctx.fake!.emitConnection("connected");
  await pushRow(ctx, {
    activeRunId: null,
    activityRunStatus: null,
    latestRunCompletedAt: at,
  });
  await sync(ctx);
});

step(
  "the question of {string} is still waiting for the user",
  async (ctx: TurnWorld, id: string) => {
    expect(ctx.thread!.id as string).toBe(id);
    expect(hostState(ctx, "mode")).toBe("userInput");
    expect(findObject(ctx, "pendingUserInput").get("visible")).toBe(true);
    const screen = await snapshot(ctx);
    expect(screen).toContain(QUESTION);
    // The MC cut the run off, not the user: the thread says so and never "You stopped".
    expect(screen).not.toContain("You stopped");
    expect(screen.split("Server restarted").length - 1).toBe(1);
    // It can still be answered: the answer goes to the MC for that question.
    for (let presses = 0; presses < 5; presses += 1) {
      const current = hostState(ctx, "userInput").options.find(
        (option: { highlighted: boolean }) => option.highlighted,
      );
      if (current?.label === "Green") break;
      await pressKey(ctx, "Down");
    }
    await pressKey(ctx, "Enter");
    await settle();
    expect(recorded(ctx, "respondUserInput")).toEqual([[id, REQUEST, { colour: "Green" }]]);
  },
);

step("{string} is still shown as waiting for input", async (ctx: TurnWorld, id: string) => {
  const row = listedRow(ctx, ctx.thread!.title)!;
  expect(row.thread.threadId as string).toBe(id);
  expect(row.thread.statusLabel).toBe("Awaiting input");
  // Nothing claims the agent is still working on it.
  expect(hostState(ctx, "timeline").working).toBeNull();
});
