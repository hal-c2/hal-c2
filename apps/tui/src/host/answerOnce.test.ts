// A press answers the request it was made at, never the one that took its place: two fast
// presses, an answer lost to a reconnect and one given on the phone, in every order.
import { afterEach, describe, expect, it } from "bun:test";

import {
  activity,
  approvalRequest,
  approvalResolved,
  deferred,
  hostState,
  openThread,
  questionRequest,
  recorded,
  settle,
  updateThread,
  type ThreadWorld,
} from "../../features/support/threadWorld.ts";
import { pressKey } from "../../features/support/world.ts";
import { ANSWER_GAP_MS, createAnswerGuard } from "./answerGuard.ts";

const worlds: ThreadWorld[] = [];

afterEach(async () => {
  for (const ctx of worlds.splice(0))
    for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
});

const KINDS = {
  approval: {
    asks: (id: string, at: number) => approvalRequest(id, `run ${id}`, at),
    over: (id: string, at: number) => approvalResolved(id, at),
    key: "Ctrl+A",
    method: "approve",
    shown: (ctx: ThreadWorld) => {
      const { items } = hostState(ctx, "approvals");
      return items.find((item: { active: boolean }) => item.active)?.requestId ?? null;
    },
  },
  question: {
    asks: (id: string, at: number) =>
      questionRequest(id, [{ id: "q", question: `Go on with ${id}?`, options: ["Yes", "No"] }], at),
    over: (id: string, at: number) =>
      activity(`over-${id}-${at}`, at, {
        kind: "user-input.resolved",
        payload: { requestId: id, requestStatus: "resolved" },
      }),
    key: "Enter",
    method: "respondUserInput",
    shown: (ctx: ThreadWorld) => (hostState(ctx, "userInput").active ? "one" : null),
  },
} as const;

type News = "a press" | "a second press" | "the first is over" | "the next" | "a reconnect";

const orders = <T>(items: ReadonlyArray<T>): T[][] =>
  items.length === 0
    ? [[]]
    : items.flatMap((item) =>
        orders(items.filter((other) => other !== item)).map((rest) => [item, ...rest]),
      );

const STEP_MS = 60;
const NEWS: News[] = ["a press", "a second press", "the first is over", "the next", "a reconnect"];
// All of it fits in the gap: the presses are the user's two fast ones.
expect(NEWS.length * STEP_MS).toBeLessThan(ANSWER_GAP_MS);
/** The two presses are alike: one order of them is enough, so no order begins with the second. */
const ORDERS = orders(NEWS).filter(
  (order) => order.indexOf("a press") < order.indexOf("a second press"),
);

/** Runs every order on one world, each with requests of its own. */
async function inEveryOrder(kind: keyof typeof KINDS, list: News[][], reuses: boolean) {
  const { asks, over, key, method } = KINDS[kind];
  const ctx = { tags: [], cleanups: [] } as unknown as ThreadWorld;
  worlds.push(ctx);
  await openThread(ctx);
  ctx.nowMs = Date.now();
  let onTheWay: ReturnType<typeof deferred> | null = null;
  ctx.respond![method] = () => (onTheWay = deferred()).promise as never;
  let seconds = 0;
  for (const [n, order] of list.entries()) {
    const first = `first-${n}`;
    const next = reuses ? first : `next-${n}`;
    const said = `${kind}: ${order.join(", ")}`;
    onTheWay = null;
    ctx.nowMs += 10 * ANSWER_GAP_MS;
    await updateThread(ctx, () => ({
      session: { status: "running" } as never,
      activities: [asks(first, (seconds += 1))],
    }));
    ctx.nowMs += 10 * ANSWER_GAP_MS;
    const before = recorded(ctx, method).length;
    const sent = () =>
      recorded(ctx, method)
        .slice(before)
        .map((args) => String(args[1]));
    const happens: Record<News, () => unknown> = {
      "a press": () => pressKey(ctx, key),
      "a second press": () => pressKey(ctx, key),
      "the first is over": () =>
        updateThread(ctx, (detail) => ({
          activities: [...detail.activities, over(first, (seconds += 1))],
        })),
      "the next": () =>
        updateThread(ctx, (detail) => ({
          activities: [...detail.activities, asks(next, (seconds += 1))],
        })),
      // What was on its way is lost, and the thread is read again.
      "a reconnect": async () => {
        onTheWay?.reject(new Error("The connection was lost"));
        onTheWay = null;
        await updateThread(ctx, () => ({}));
      },
    };
    let toFirst = 0;
    for (const news of order) {
      await happens[news]();
      await settle();
      ctx.nowMs += STEP_MS;
      if (news === "the first is over") toFirst = sent().length;
    }
    // Only the first was answered, and not once it was over.
    expect([said, ...sent()]).toEqual([said, ...Array.from({ length: toFirst }, () => first)]);
    const lostBetween =
      order.indexOf("a press") < order.indexOf("a reconnect") &&
      order.indexOf("a reconnect") < order.indexOf("a second press");
    expect([said, toFirst <= (lostBetween ? 2 : 1)]).toEqual([said, true]);
    // The next is the user's to answer from then on, once.
    ctx.nowMs += ANSWER_GAP_MS;
    await pressKey(ctx, key);
    await pressKey(ctx, key);
    await settle();
    expect([said, ...sent().slice(toFirst)]).toEqual([said, next]);
  }
}

describe.each(["approval", "question"] as const)("an answer to one %s", (kind) => {
  it.each(NEWS.filter((news) => news !== "a second press"))(
    "never answers the next when %s comes first",
    (first) =>
      inEveryOrder(
        kind,
        ORDERS.filter((order) => order[0] === first),
        false,
      ),
  );

  // Claude asks again under an answered request's id.
  it("never answers the next under the same id", () =>
    inEveryOrder(
      kind,
      ORDERS.filter((order) => order.indexOf("the first is over") < order.indexOf("the next")),
      true,
    ));
});

describe("the approval selected", () => {
  it("stays so while another before it is answered elsewhere, and is answered at once", async () => {
    const { asks, over, shown } = KINDS.approval;
    const ctx = { tags: [], cleanups: [] } as unknown as ThreadWorld;
    worlds.push(ctx);
    await openThread(ctx);
    ctx.nowMs = Date.now();
    await updateThread(ctx, () => ({ activities: [asks("a", 1), asks("b", 2), asks("c", 3)] }));
    await pressKey(ctx, "Down");
    expect(shown(ctx)).toBe("b");
    await updateThread(ctx, (detail) => ({ activities: [...detail.activities, over("a", 4)] }));
    expect(shown(ctx)).toBe("b");
    await pressKey(ctx, "Ctrl+A");
    expect(recorded(ctx, "approve")).toEqual([["t1", "b", "accept"]]);
  });

  it("is the one the user walks to right after another went", async () => {
    const { asks, over, shown } = KINDS.approval;
    const ctx = { tags: [], cleanups: [] } as unknown as ThreadWorld;
    worlds.push(ctx);
    await openThread(ctx);
    ctx.nowMs = Date.now();
    await updateThread(ctx, () => ({ activities: [asks("a", 1), asks("b", 2), asks("c", 3)] }));
    await updateThread(ctx, (detail) => ({ activities: [...detail.activities, over("a", 4)] }));
    await pressKey(ctx, "Ctrl+A");
    expect(recorded(ctx, "approve")).toEqual([]);
    expect(hostState(ctx, "status").text).toContain("Press again");
    await pressKey(ctx, "Down");
    expect(shown(ctx)).toBe("c");
    await pressKey(ctx, "Ctrl+A");
    expect(recorded(ctx, "approve")).toEqual([["t1", "c", "accept"]]);
  });
});

describe("the guard", () => {
  it("holds nothing after the clock was set back", () => {
    let now = 10_000;
    const guard = createAnswerGuard(() => now);
    guard.shows("a");
    guard.shows("b");
    expect(guard.holds()).toBe(true);
    now = 5_000;
    expect(guard.holds()).toBe(false);
  });
});
