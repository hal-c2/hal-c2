import { expect, it } from "bun:test";

import { thread } from "../../features/support/fakeClient.ts";
import {
  hostState,
  message,
  openThread,
  updateThread,
  type ThreadWorld,
} from "../../features/support/threadWorld.ts";
import { findObject, settle } from "../../features/support/world.ts";

const LATE = "late";

/** A long thread whose timeline waits to jump to a row that is not there yet. */
async function waitingForRow(run: (ctx: ThreadWorld) => Promise<void>) {
  const ctx = { tags: [], cleanups: [] } as unknown as ThreadWorld;
  try {
    const messages = Array.from({ length: 30 }, (_, i) =>
      message(`m${i}`, i % 2 ? "assistant" : "user", `Reply ${i}`, i * 10),
    );
    await openThread(ctx, { ...thread(), messages } as never);
    const [first] = hostState(ctx, "timeline").items;
    const key = first.key.replace("m0", LATE);
    expect(key).not.toBe(first.key);
    scroll(ctx, 1001, { reveal: { key, line: 1 } });
    await settle(ctx);
    await run(ctx);
  } finally {
    for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
  }
}

const scroll = (ctx: ThreadWorld, seq: number, request: object) =>
  ctx.host!.state.set("timelineScroll", {
    seq,
    to: null,
    by: 0,
    page: 0,
    reveal: null,
    ...request,
  });

/** The awaited row arrives high up in the thread, and moves every row under it. */
const rowArrives = async (ctx: ThreadWorld) => {
  await updateThread(ctx, ({ messages }) => ({
    messages: [...messages.slice(0, 4), message(LATE, "user", "Late", 35), ...messages.slice(4)],
  }));
  await settle(ctx);
  expect(findObject(ctx, `timelineItem-${LATE}`)).toBeDefined();
};

it("a scroll ends a citation's jump that still waits for its row", () =>
  waitingForRow(async (ctx) => {
    scroll(ctx, 1002, { to: "top" });
    await settle(ctx);
    await rowArrives(ctx);
    expect(ctx.logs).toEqual([]);
  }));

it("another thread ends a citation's jump that still waits for its row", () =>
  waitingForRow(async (ctx) => {
    ctx.host!.state.set("page", { ...hostState(ctx, "page"), key: "another" });
    await settle(ctx);
    const timeline = findObject(ctx, "timeline");
    await rowArrives(ctx);
    const end = Number(timeline.get("contentHeight")) - Number(timeline.get("layoutHeight"));
    expect(timeline.get("contentY")).toBe(end);
  }));
