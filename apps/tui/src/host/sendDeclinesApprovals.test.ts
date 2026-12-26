// A message sent while approvals wait declines them first and steers the turn.
import { afterEach, describe, expect, it } from "bun:test";

import {
  approvalRequest,
  approvalResolved,
  deferred,
  hostState,
  openThread,
  recorded,
  settle,
  updateThread,
  type ThreadWorld,
} from "../../features/support/threadWorld.ts";
import { runPaletteCommand } from "../../features/support/steps/controls.steps.ts";
import { pressKey, typeText } from "../../features/support/world.ts";

const worlds: ThreadWorld[] = [];

afterEach(async () => {
  for (const ctx of worlds.splice(0))
    for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
});

async function waiting(...requests: string[]) {
  const ctx = { tags: [], cleanups: [] } as unknown as ThreadWorld;
  worlds.push(ctx);
  await openThread(ctx);
  await updateThread(ctx, () => ({
    session: { status: "running" } as never,
    activities: requests.map((id, at) => approvalRequest(id, `run ${id}`, at)),
  }));
  ctx.respond!.approve = async (_thread, requestId) => {
    await updateThread(ctx, (detail) => ({
      activities: [...detail.activities, approvalResolved(requestId, 9)],
    }));
  };
  return ctx;
}

const send = async (ctx: ThreadWorld, text: string) => {
  await typeText(ctx, text);
  await pressKey(ctx, "Enter");
  for (let turn = 0; turn < 5; turn += 1) await settle();
};
const deliveries = (ctx: ThreadWorld) =>
  recorded(ctx, "sendReply").map((args) => [args[1], args[6]]);

describe("a message sent while approvals wait", () => {
  it("is held until every decline is taken, then steers", async () => {
    const ctx = await waiting("r1", "r2");
    const taken = deferred();
    ctx.respond!.approve = () => taken.promise;
    await send(ctx, "say hi instead");
    expect(recorded(ctx, "approve")).toEqual([
      ["t1", "r1", "decline"],
      ["t1", "r2", "decline"],
    ]);
    expect(deliveries(ctx)).toEqual([]);
    taken.resolve();
    for (let turn = 0; turn < 5; turn += 1) await settle();
    expect(deliveries(ctx)).toEqual([["say hi instead", "steer"]]);
  });

  it("stays in the prompt when a decline is refused, which can be answered again", async () => {
    const ctx = await waiting("r1");
    ctx.respond!.approve = async () => {
      throw new Error("provider is restarting");
    };
    await send(ctx, "say hi instead");
    expect(deliveries(ctx)).toEqual([]);
    expect(hostState(ctx, "composer").text).toBe("say hi instead");
    expect(hostState(ctx, "status")).toEqual({
      kind: "error",
      text: "send failed: The approval could not be declined: provider is restarting",
    });
    ctx.respond!.approve = async () => {};
    await pressKey(ctx, "Enter");
    for (let turn = 0; turn < 5; turn += 1) await settle();
    expect(deliveries(ctx)).toEqual([["say hi instead", "steer"]]);
  });

  it("can be sent again only once every decline is answered", async () => {
    const ctx = await waiting("r1", "r2");
    const second = deferred();
    ctx.respond!.approve = async (_thread, requestId) => {
      if (requestId === "r1") throw new Error("provider is restarting");
      await second.promise;
      throw new Error("provider is gone");
    };
    await send(ctx, "say hi instead");
    ctx.respond!.approve = async () => {};
    await pressKey(ctx, "Enter");
    for (let turn = 0; turn < 5; turn += 1) await settle();
    expect(recorded(ctx, "approve")).toHaveLength(2);
    expect(deliveries(ctx)).toEqual([]);
    second.resolve();
    for (let turn = 0; turn < 5; turn += 1) await settle();
    await pressKey(ctx, "Enter");
    for (let turn = 0; turn < 5; turn += 1) await settle();
    expect(recorded(ctx, "approve").slice(2)).toEqual([
      ["t1", "r1", "decline"],
      ["t1", "r2", "decline"],
    ]);
    expect(deliveries(ctx)).toEqual([["say hi instead", "steer"]]);
  });

  it("leaves the MC to choose when nothing waits", async () => {
    const ctx = await waiting();
    await send(ctx, "carry on");
    expect(recorded(ctx, "approve")).toEqual([]);
    expect(deliveries(ctx)).toEqual([["carry on", undefined]]);
  });

  it("leaves the approvals waiting when the user queues it", async () => {
    const ctx = await waiting("r1");
    await typeText(ctx, "then tidy up");
    await runPaletteCommand(ctx as never, "Queue message");
    for (let turn = 0; turn < 5; turn += 1) await settle();
    expect(recorded(ctx, "approve")).toEqual([]);
    expect(deliveries(ctx)).toEqual([["then tidy up", "queue"]]);
  });
});
