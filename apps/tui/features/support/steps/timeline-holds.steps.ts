// What the user opens or closes in the timeline stays where they have it, and the end of the
// thread stays in view (features/timeline/streaming.feature, scrolling-and-links.feature).
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { clickText, deferred, latestTurn, message, settle, updateThread } from "../threadWorld.ts";
import {
  addCommand,
  addItem,
  itemsOf,
  linesOf,
  setItem,
  settleRun,
  startRun,
  type TurnWorld,
} from "../turnWorld.ts";
import { findObject, pressKey, snapshot, typeText } from "../world.ts";
import {
  atEnd,
  offset,
  render,
  replies,
  scrollUp,
  type ScrollWorld,
} from "./timeline-scrolling.steps.ts";

interface HoldWorld extends TurnWorld, ScrollWorld {
  /** The screen row a line sat on before the user opened something. */
  heldRow?: number;
  /** How many thoughts the reasoning has so far. */
  thoughts?: number;
  /** Lets an output the MC is still reading arrive. */
  arrives?: () => Promise<void>;
  /** How the scenario sends a message, when its MC does not take it. */
  send?: () => Promise<void>;
}

/** The screen row that shows `text`. */
async function rowOf(ctx: HoldWorld, text: string): Promise<number> {
  const screen = (await snapshot(ctx)).split("\n");
  const row = screen.findIndex((line) => line.includes(text));
  expect(row, `"${text}" is not on screen\n${screen.join("\n")}`).toBeGreaterThanOrEqual(0);
  return row;
}

/** Enough settled replies for the thread to be longer than the view. */
async function history(ctx: HoldWorld, count = 20) {
  for (let n = 1; n <= count; n += 1)
    await addItem(ctx, "assistant_message", { text: `Reply ${n}.` });
}

// --- the turn's heading ------------------------------------------------------------------

step("the user is at the bottom of the timeline", async (ctx: HoldWorld) => {
  await startRun(ctx, 600);
  await history(ctx);
  await settleRun(ctx, "completed", 60);
  await startRun(ctx, 300);
  for (let n = 1; n <= 4; n += 1) {
    await addItem(ctx, "assistant_message", { text: `Note ${n}.` });
    await addCommand(ctx, n);
  }
  await addItem(ctx, "assistant_message", { id: "answer", text: "The cart now shows tax." });
  await settleRun(ctx, "completed", 120);
  await render(ctx);
  expect(atEnd(ctx)).toBe(true);
});

/** 'the user opens "Worked for 2m"' (registered with files' "the user opens {string}"). */
export function foldOpener(ctx: HoldWorld, label: string): (() => Promise<void>) | null {
  if (!ctx.turns || !label.startsWith("Worked for")) return null;
  return async () => {
    ctx.heldRow = await rowOf(ctx, `▸ ${label}`);
    await clickText(ctx, label);
    await render(ctx);
  };
}

step("the {string} heading stays where it was", async (ctx: HoldWorld, label: string) => {
  expect(await rowOf(ctx, `▾ ${label}`)).toBe(ctx.heldRow!);
});

step("the work opens below it", async (ctx: HoldWorld) => {
  expect(await rowOf(ctx, "Note 1.")).toBeGreaterThan(ctx.heldRow!);
  // Closed again, the heading has not moved either, and the end is followed as before.
  await clickText(ctx, "Worked for 2m");
  await render(ctx);
  expect(await rowOf(ctx, "▸ Worked for 2m")).toBe(ctx.heldRow!);
  await startRun(ctx);
  await history(ctx, 3);
  await render(ctx);
  expect(atEnd(ctx)).toBe(true);
});

// --- a fold at the end ---------------------------------------------------------------------

/** The view ends exactly where the content does. */
function staysAtEnd(ctx: HoldWorld) {
  const view = findObject(ctx, "timeline");
  expect(Number(view.get("contentHeight"))).toBeGreaterThan(Number(view.get("layoutHeight")));
  expect(offset(ctx)).toBe(Number(view.get("contentHeight")) - Number(view.get("layoutHeight")));
}

const PRINTED = Array.from({ length: 6 }, (_, n) => `test ${n + 1} passed`);

step("the user is at the bottom of a thread", async (ctx: HoldWorld) => {
  await startRun(ctx);
  await history(ctx, 30);
  await render(ctx);
  expect(atEnd(ctx)).toBe(true);
});

/** The MC answers for a command's output only once `ctx.arrives` is called. */
function servesLate(ctx: HoldWorld) {
  const output = deferred<{ output: string; running: boolean }>();
  ctx.fake!.override("getCommandOutput", () => output.promise as never);
  ctx.arrives = async () => {
    output.resolve({ output: `${PRINTED.join("\n")}\n`, running: false });
    await settle();
    await render(ctx);
    expect(await snapshot(ctx)).toContain(PRINTED.at(-1)!);
  };
}

step("the user opens the last tool group", async (ctx: HoldWorld) => {
  for (let n = 1; n <= 5; n += 1) await addCommand(ctx, n);
  servesLate(ctx);
  await render(ctx);
  expect(atEnd(ctx)).toBe(true);
  await clickText(ctx, "previous tool calls");
  await render(ctx);
  expect(await snapshot(ctx)).toContain("bun test cart-1");
  expect(atEnd(ctx)).toBe(true);
  await clickText(ctx, "bun test cart-5");
  await render(ctx);
});

const THOUGHT = Array.from({ length: 6 }, (_, n) => `- step ${n + 1} of the thought`).join("\n");

step("the user opens the last thinking fold", async (ctx: HoldWorld) => {
  await addItem(ctx, "reasoning", { id: "thought", text: `The cart total.\n\n${THOUGHT}` });
  await render(ctx);
  expect(atEnd(ctx)).toBe(true);
  await clickText(ctx, "The cart total.");
  await render(ctx);
  expect(await snapshot(ctx)).toContain("step 6 of the thought");
});

step("the user closes the last tool row", async (ctx: HoldWorld) => {
  await addCommand(ctx, 1);
  servesLate(ctx);
  await clickText(ctx, "bun test cart-1");
  await ctx.arrives!();
  delete ctx.arrives;
  expect(atEnd(ctx)).toBe(true);
  await clickText(ctx, "bun test cart-1");
  await render(ctx);
  expect(await snapshot(ctx)).not.toContain(PRINTED[0]!);
});

step(
  "the view is still at the very bottom, including tool output that renders late",
  async (ctx: HoldWorld) => {
    staysAtEnd(ctx);
    await ctx.arrives?.();
    staysAtEnd(ctx);
    // And it goes on following what comes next.
    await addItem(ctx, "assistant_message", { text: "One.\n\nTwo.\n\nThree." });
    await render(ctx);
    staysAtEnd(ctx);
  },
);

// --- a fold while scrolled up ----------------------------------------------------------------

step("the user has scrolled up in a thread", async (ctx: HoldWorld) => {
  await startRun(ctx);
  await history(ctx, 20);
  for (let n = 1; n <= 5; n += 1) await addCommand(ctx, n);
  await history(ctx, 20);
  await render(ctx);
  await scrollUp(ctx, 1);
  for (let at = 0; at < 40; at += 1) {
    if ((await snapshot(ctx)).includes("previous tool calls")) break;
    ctx.host!.dispatch("timeline.scroll", { by: -1 });
    await settle();
  }
  // Clear of the edge, so there is room either side of it.
  ctx.host!.dispatch("timeline.scroll", { by: -5 });
  await render(ctx);
});

step("the user opens a tool group", async (ctx: HoldWorld) => {
  // The group's first row: the call above its "+4 previous tool calls" gives way to the first.
  ctx.heldRow = await rowOf(ctx, linesOf(itemsOf(ctx, "work")[0]!)[0]!.trim());
  await clickText(ctx, "previous tool calls");
  await render(ctx);
});

step("the tool group stays where it was on screen", async (ctx: HoldWorld) => {
  const inPlace = async () => {
    const [first] = linesOf(itemsOf(ctx, "work")[0]!);
    expect(await rowOf(ctx, first!.trim())).toBe(ctx.heldRow!);
    expect(atEnd(ctx)).toBe(false);
  };
  await inPlace();
  expect(await rowOf(ctx, "bun test cart-5")).toBeGreaterThan(ctx.heldRow!);
  // Closed again while an earlier reply grows in the same update: the row is kept, not its line.
  const close = itemsOf(ctx, "work")[0]!.lines.find(
    (line) => line.action === "timeline.workGroup.toggle",
  )!;
  const top = offset(ctx);
  ctx.host!.dispatch(close.action!, close.payload);
  await setItem(ctx, ctx.turns!.items[1]!.id as string, { text: "Reply 2.\n\nWritten again." });
  await render(ctx);
  await inPlace();
  expect(offset(ctx)).toBe(top + 2);
});

// --- a thread without runs --------------------------------------------------------------------

step("a thread from before runs existed", async (ctx: HoldWorld) => {
  // Its messages belong to no turn, and none of its turns is known.
  await updateThread(ctx, () => ({ messages: replies(40), latestTurn: null }));
  expect(ctx.thread!.messages.every((entry) => !entry.turnId)).toBe(true);
  await render(ctx);
  expect(atEnd(ctx)).toBe(true);
});

step("the user sends a message", async (ctx: HoldWorld) => {
  if (ctx.send) return ctx.send();
  await typeText(ctx, "Round per line");
  await snapshot(ctx);
  await pressKey(ctx, "Enter");
  await render(ctx);
  // Before the MC has the message, once it is in the thread, and as the first reply is written.
  staysAtEnd(ctx);
  const inTurn = { turnId: "turn-1" } as {};
  const sent = message("m-sent", "user", "Round per line", 100, inTurn);
  await updateThread(ctx, (detail) => ({
    messages: [...detail.messages, sent],
    latestTurn: latestTurn("turn-1", 100),
  }));
  await render(ctx);
  expect(await snapshot(ctx)).toContain("Round per line");
  staysAtEnd(ctx);
  await updateThread(ctx, (detail) => ({
    messages: [
      ...detail.messages,
      message("m-reply", "assistant", "Rounding.\n\nPer line now.", 101, {
        ...inTurn,
        streaming: true,
      }),
    ],
  }));
  await render(ctx);
});

step("the view stays at the bottom", async (ctx: HoldWorld) => {
  expect(await snapshot(ctx)).toContain("Per line now.");
  staysAtEnd(ctx);
});

// --- reasoning opened while it is written ------------------------------------------------------

const thoughts = (count: number) =>
  `Checking the total.\n\n${Array.from({ length: count }, (_, n) => `- thought ${n + 1} about the cart`).join("\n")}`;

/** The reasoning as it stands after `count` thoughts. */
async function think(ctx: HoldWorld, count: number) {
  ctx.thoughts = count;
  const text = thoughts(count);
  if (count === 20) await addItem(ctx, "reasoning", { id: "thought", status: "running", text });
  else await setItem(ctx, "thought", { text });
  // One frame: the newest text is there at once, not after a scroll that takes a while.
  await snapshot(ctx);
}

/** Rows between the box's bottom and the thought's end. */
function boxFromEnd(ctx: HoldWorld) {
  const box = findObject(ctx, "thoughtBox-thought");
  const read = (name: string) => Number(box.get(name));
  expect(read("contentHeight")).toBeGreaterThan(read("layoutHeight"));
  return read("contentHeight") - read("layoutHeight") - read("contentY");
}

async function wheelInBox(ctx: HoldWorld, direction: "up" | "down", times: number) {
  const row = await rowOf(ctx, "about the cart");
  for (let n = 0; n < times; n += 1) await ctx.app!.mockMouse.scroll(50, row + 2, direction);
  await settle();
  await snapshot(ctx);
}

step(
  "the user opened the agent's reasoning while it is still being written",
  async (ctx: HoldWorld) => {
    await startRun(ctx);
    await history(ctx, 30);
    await think(ctx, 20);
    await render(ctx);
    await clickText(ctx, "Checking the total");
    await render(ctx);
    expect(await snapshot(ctx)).toContain("thought 20 about the cart");
  },
);

step("more reasoning arrives", (ctx: HoldWorld) => think(ctx, ctx.thoughts! + 3));

step(
  "the reasoning box stays scrolled to the newest text without animating",
  async (ctx: HoldWorld) => {
    expect(boxFromEnd(ctx)).toBe(0);
    expect(await snapshot(ctx)).toContain(`thought ${ctx.thoughts} about the cart`);
    // The box keeps its height, so the thread under it does not run away with the thought.
    expect(await snapshot(ctx)).not.toContain("thought 1 about the cart");
    expect(atEnd(ctx)).toBe(true);
  },
);

step("the user scrolls up inside the reasoning box", async (ctx: HoldWorld) => {
  const timeline = offset(ctx);
  await wheelInBox(ctx, "up", 3);
  expect(boxFromEnd(ctx)).toBeGreaterThan(0);
  // The box moved, not the thread behind it.
  expect(offset(ctx)).toBe(timeline);
});

step("it stays where the user put it as more reasoning arrives", async (ctx: HoldWorld) => {
  const at = () => Number(findObject(ctx, "thoughtBox-thought").get("contentY"));
  const before = at();
  await think(ctx, ctx.thoughts! + 3);
  expect(at()).toBe(before);
});

step("the user scrolls back to its end", async (ctx: HoldWorld) => {
  await wheelInBox(ctx, "down", 20);
  expect(boxFromEnd(ctx)).toBe(0);
});

step("it follows the newest text again", async (ctx: HoldWorld) => {
  await think(ctx, ctx.thoughts! + 3);
  expect(boxFromEnd(ctx)).toBe(0);
  expect(await snapshot(ctx)).toContain(`thought ${ctx.thoughts} about the cart`);
});
