import { expect, it } from "bun:test";

import {
  findBar,
  findText,
  markedMatch,
  openSearchable,
  pass,
  type FindWorld,
} from "../../features/support/threadSearch.ts";
import { hostState, message, recorded, updateThread } from "../../features/support/threadWorld.ts";
import { findObject, pressKey, settle } from "../../features/support/world.ts";

/** A thread longer than the screen, whose first message is the only one about a refund. */
const LONG = Array.from({ length: 30 }, (_, i) =>
  message(`m${i}`, i % 2 ? "assistant" : "user", i === 0 ? "Fix the refund" : `Reply ${i}`, i * 10),
);

async function searchable(
  messages: Parameters<typeof openSearchable>[1],
  run: (ctx: FindWorld) => Promise<void>,
  page?: FindWorld["page"],
) {
  const ctx = { tags: [], cleanups: [], ...(page ? { page } : {}) } as unknown as FindWorld;
  try {
    await openSearchable(ctx, messages);
    await run(ctx);
    expect(ctx.logs).toEqual([]);
  } finally {
    for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
  }
}

const open = async (ctx: FindWorld) => {
  ctx.host!.dispatch("thread.find.open");
  await settle(ctx);
};

const position = (ctx: FindWorld) => Number(findObject(ctx, "timeline").get("contentY"));

it("scrolls to a match off the screen, and stays put for one that is on it", () =>
  searchable(LONG, async (ctx) => {
    await open(ctx);
    const end = position(ctx);
    expect(end).toBeGreaterThan(0);
    await findText(ctx, "reply 29");
    expect(markedMatch(ctx)!.text).toBe("Reply 29");
    expect(position(ctx)).toBe(end);

    ctx.host!.dispatch("thread.find.type", { text: "refund" });
    await pass(ctx);
    expect(markedMatch(ctx)).toEqual({ text: "refund", before: "Fix the " });
    expect(position(ctx)).toBeLessThan(3);
  }));

it("opens a long message the match is folded away in", () => {
  const long = `${"line\n".repeat(60)}the needle`;
  return searchable([message("m1", "user", long, 0)], async (ctx) => {
    await open(ctx);
    await findText(ctx, "needle");
    expect(markedMatch(ctx)!.text).toBe("needle");
    expect(findObject(ctx, "timeline").get("contentY")).toBeGreaterThan(0);
  });
});

it("loads the older turns a match is in", () => {
  const search = async (ctx: FindWorld) => {
    // The MC has the whole thread; this client holds its last messages.
    const held = ctx.thread!;
    ctx.thread = { ...held, messages: LONG } as never;
    const asked = recorded(ctx, "loadOlderThreadTurns").length;
    await open(ctx);
    await findText(ctx, "refund");
    expect(findBar(ctx)!.count).toBe("1/1");
    expect(markedMatch(ctx)).toBeNull();
    expect(recorded(ctx, "loadOlderThreadTurns").slice(asked)).toEqual([[held.id]]);

    ctx.page = { hasMore: false, loadingOlder: false } as never;
    await updateThread(ctx, () => ({ messages: LONG }));
    await settle(ctx);
    expect(markedMatch(ctx)!.text).toBe("refund");
    expect(position(ctx)).toBeLessThan(3);
  };
  const page = { hasMore: true, loadingOlder: false } as never;
  return searchable(LONG.slice(20), search, page);
});

it("counts a reply that is being written without scrolling back to the match", () =>
  searchable(LONG, async (ctx) => {
    await open(ctx);
    await findText(ctx, "refund");
    ctx.host!.dispatch("timeline.showEnd");
    await settle(ctx);
    const read = position(ctx);
    expect(read).toBeGreaterThan(3);

    await updateThread(ctx, ({ messages }) => ({
      messages: [...messages.slice(0, -1), message("m29", "assistant", "Reply: refund", 290)],
    }));
    await pass(ctx);
    expect(findBar(ctx)!.count).toBe("1/2");
    expect(position(ctx)).toBeGreaterThanOrEqual(read);
  }));

it("Escape, the prompt and another thread each close the bar and take its mark away", () =>
  searchable(LONG, async (ctx) => {
    const shell = ctx.fake!.latestShell();
    const [first] = shell.threads;
    ctx.fake!.emitShell({ ...shell, threads: [first, { ...first, id: "t2" }] } as never);
    const ways = [
      () => pressKey(ctx, "Escape"),
      async () => void ctx.host!.dispatch("composer.focus"),
      async () => void ctx.host!.dispatch("thread.next"),
    ];
    for (const leave of ways) {
      await open(ctx);
      expect(hostState(ctx, "mode")).toBe("find");
      await findText(ctx, "reply 29");
      expect(markedMatch(ctx)).not.toBeNull();
      await leave();
      await settle(ctx);
      expect(findBar(ctx)).toBeNull();
      expect(hostState(ctx, "mode")).toBe("compose");
      expect(markedMatch(ctx)).toBeNull();
    }
  }));

it("a new thread takes the keys, and the bar has them back once it is cancelled", () =>
  searchable(LONG, async (ctx) => {
    await open(ctx);
    ctx.host!.dispatch("thread.new");
    await settle(ctx);
    expect(hostState(ctx, "mode")).toBe("newThread");
    ctx.host!.dispatch("newThread.cancel");
    await settle(ctx);
    expect(hostState(ctx, "mode")).toBe("find");
    await findText(ctx, "refund");
    expect(findBar(ctx)!.count).toBe("1/1");
  }));

it("steps with the number pad's Enter, a key of its own on a Kitty terminal", () =>
  searchable([message("m1", "user", "ab ab ab", 0)], async (ctx) => {
    await open(ctx);
    await findText(ctx, "ab");
    for (const [key, count] of [
      ["\x1b[57414u", "2/3"],
      ["\x1b[57414;2u", "1/3"],
    ] as const) {
      ctx.app!.renderer.stdin.emit("data", Buffer.from(key));
      await settle(ctx);
      expect(findBar(ctx)!.count).toBe(count);
    }
  }));
