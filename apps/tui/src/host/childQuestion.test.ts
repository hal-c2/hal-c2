// A subagent's question answered on the thread that delegated to it.
import { afterEach, describe, expect, it } from "bun:test";

import { thread } from "../../features/support/fakeClient.ts";
import {
  activity,
  deferred,
  hostState,
  openThread,
  questionRequest,
  recorded,
  settle,
  type ThreadWorld,
} from "../../features/support/threadWorld.ts";
import { pressKey, typeText } from "../../features/support/world.ts";

const worlds: ThreadWorld[] = [];

afterEach(async () => {
  for (const ctx of worlds.splice(0))
    for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
});

const CHILD = "thread-child";
const asked = (requestId = "r1", seconds = 1) =>
  questionRequest(
    requestId,
    [{ id: "colour", header: "Colour", question: "Which colour?", options: ["Blue", "Green"] }],
    seconds,
  );
const resolved = (requestStatus: string, seconds = 2) =>
  activity(`act-over-${seconds}`, seconds, {
    kind: "user-input.resolved",
    payload: { requestId: "r1", requestStatus },
  });

type Activities = ReadonlyArray<ReturnType<typeof activity>>;

/** The child's thread as it stands now. */
async function childHas(ctx: ThreadWorld, activities: Activities) {
  ctx.fake!.emitThread({ ...thread(), id: CHILD, title: "Tax tests", activities } as never);
  await settle();
}

/** The parent's row says its subagent waits for an answer, or no longer does. */
async function parentWaits(ctx: ThreadWorld, waits: boolean) {
  const shell = ctx.fake!.latestShell();
  const [parent] = shell.threads;
  ctx.fake!.emitShell({
    ...shell,
    threads: [
      {
        ...parent,
        hasPendingUserInput: waits,
        childRequest: waits ? { threadId: CHILD, kind: "input" } : undefined,
      },
      {
        ...parent,
        id: CHILD,
        title: "Tax tests",
        lineage: {
          rootThreadId: parent!.id,
          parentThreadId: parent!.id,
          relationshipToParent: "subagent",
        },
      },
    ],
  } as never);
  await settle();
}

async function waiting() {
  const ctx = { tags: [], cleanups: [] } as unknown as ThreadWorld;
  worlds.push(ctx);
  await openThread(ctx);
  await parentWaits(ctx, true);
  await childHas(ctx, [asked()]);
  return ctx;
}

const row = (ctx: ThreadWorld) => hostState(ctx, "composer").childRequest?.text ?? null;
const take = async (ctx: ThreadWorld) => {
  ctx.host!.dispatch("userInput.reopen", null);
  await settle();
};

const orders = <T>(items: ReadonlyArray<T>): T[][] =>
  items.length === 0
    ? [[]]
    : items.flatMap((item) =>
        orders(items.filter((other) => other !== item)).map((rest) => [item, ...rest]),
      );

describe("a subagent's question on its parent", () => {
  it.each(orders(["the reply", "the subagent's thread", "the list"]).map((order) => [order]))(
    "is over once answered, and the next can be answered, whatever comes first: %p",
    async (order) => {
      const ctx = await waiting();
      const reply = deferred();
      ctx.respond!.respondUserInput = () => reply.promise as never;
      expect(row(ctx)).toBe("Tax tests asks: Which colour?");
      await take(ctx);
      await pressKey(ctx, "Enter");
      const over = [asked(), resolved("resolved")];
      for (const news of order) {
        if (news === "the reply") reply.resolve();
        else if (news === "the list") await parentWaits(ctx, false);
        else await childHas(ctx, over);
        await settle();
      }
      expect(row(ctx)).toBeNull();
      expect(hostState(ctx, "userInput").pending).toBe(false);
      expect(hostState(ctx, "mode")).toBe("compose");

      // Claude asks again under an answered request's id.
      await childHas(ctx, [...over, asked("r1", 3)]);
      await parentWaits(ctx, true);
      await take(ctx);
      await pressKey(ctx, "Enter");
      expect(recorded(ctx, "respondUserInput")).toHaveLength(2);
    },
  );

  it("keeps what was typed for it when the user goes to the subagent, where it is open", async () => {
    const ctx = await waiting();
    await take(ctx);
    await typeText(ctx, "Teal");
    await pressKey(ctx, "Escape");
    expect(row(ctx)).toBe("Tax tests asks: Which colour?");
    ctx.host!.dispatch("thread.open", {
      key: hostState(ctx, "composer").childRequest!.payload.key,
    });
    await settle();
    await childHas(ctx, [asked()]);
    expect(hostState(ctx, "userInput")).toMatchObject({ active: true, customAnswer: "Teal" });
    await pressKey(ctx, "Enter");
    expect(recorded(ctx, "respondUserInput")).toEqual([[CHILD, "r1", { colour: "Teal" }]]);
  });

  it("is no longer read once the user goes straight to another thread", async () => {
    const ctx = await waiting();
    // The other thread is in the client's cache, so it opens without a moment of no thread at all.
    ctx.fake!.emitThread({ ...thread(), id: "t2", title: "Checkout" } as never);
    const shell = ctx.fake!.latestShell();
    const [parent] = shell.threads;
    ctx.fake!.emitShell({
      ...shell,
      threads: [
        ...shell.threads,
        { ...parent, id: "t2", title: "Checkout", childRequest: undefined },
      ],
    } as never);
    await settle();
    expect(ctx.fake!.followedThreadIds()).toEqual(["t1", CHILD]);

    ctx.host!.dispatch("thread.open", { key: "t2" });
    await settle();
    expect(ctx.fake!.followedThreadIds()).toEqual(["t2"]);

    // Back on the parent, its subagent still waits for the answer.
    ctx.host!.dispatch("thread.open", { key: "t1" });
    await settle();
    expect(ctx.fake!.followedThreadIds()).toEqual(["t1", CHILD]);
    expect(row(ctx)).toBe("Tax tests asks: Which colour?");
  });

  it("waits behind the thread's own question", async () => {
    const ctx = await waiting();
    ctx.fake!.emitThread({
      ...ctx.thread!,
      activities: [
        questionRequest(
          "own",
          [{ id: "size", header: "Size", question: "Which size?", options: ["S", "L"] }],
          2,
        ),
      ],
    });
    await settle();
    expect(hostState(ctx, "userInput")).toMatchObject({ active: true, question: "Which size?" });
    await pressKey(ctx, "Enter");
    expect(recorded(ctx, "respondUserInput")).toEqual([["t1", "own", { size: "S" }]]);
  });
});
