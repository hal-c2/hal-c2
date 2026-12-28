// timeline/runs-and-queue.feature: messages the user sends back to back stand together, and
// what someone else wrote between them parts them. Distances are the rows on the screen.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { clickText, statusText } from "../threadUi.ts";
import { hostState } from "../threadWorld.ts";
import {
  addItem,
  currentRun,
  itemsOf,
  linesOf,
  messageItem,
  NOW_MS,
  settleRun,
  startRun,
  sync,
  time,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { findObject, geometry, settle, snapshot } from "../world.ts";
import { steerInto } from "./queue-steer.steps.ts";

const STEERS = ["Use the new tax table", "And round to cents"] as const;
const [FIRST, SECOND] = STEERS.map((text) => `steer:${text}`) as [string, string];
const LABEL = "Steered the active turn";

/** The empty rows between two timeline items. */
const between = (ctx: TurnWorld, above: string, below: string) => {
  const [top, bottom] = [above, below].map((key) =>
    geometry(findObject(ctx, `timelineItem-${key}`)),
  );
  return bottom!.y - (top!.y + top!.height);
};

step("the user steered the running turn twice in a row", async (ctx: TurnWorld) => {
  const run = await startRun(ctx, 180);
  await addItem(ctx, "assistant_message", { text: "Reading the cart." });
  for (const [index, text] of STEERS.entries()) {
    const at = time(NOW_MS - 120_000 + index * 60_000);
    await steerInto(ctx, text, run, { createdAt: at, updatedAt: at });
  }
});

step("the two messages sit close together as one burst", async (ctx: TurnWorld) => {
  await snapshot(ctx);
  const [first, second] = [messageItem(ctx, FIRST), messageItem(ctx, SECOND)];
  // The first one's time is all that stands between them.
  const keys = (hostState(ctx, "timeline") as { items: Array<{ key: string }> }).items.map(
    ({ key }) => key,
  );
  expect(keys.slice(keys.indexOf(first.key), keys.indexOf(second.key) + 1)).toEqual([
    first.key,
    `stamp:${FIRST}`,
    second.key,
  ]);
  expect(between(ctx, first.key, `stamp:${FIRST}`)).toBe(0);
  expect(between(ctx, `stamp:${FIRST}`, second.key)).toBe(0);
});

step("only the first carries the {string} label", async (ctx: TurnWorld, label: string) => {
  expect(label).toBe("Steer");
  expect(linesOf(messageItem(ctx, FIRST))).toEqual([LABEL, STEERS[0]]);
  expect(linesOf(messageItem(ctx, SECOND))).toEqual([STEERS[1]]);
  expect((await snapshot(ctx)).split(LABEL)).toHaveLength(2);
  // One the agent has not read yet still says so.
  const second = ctx.turns!.messages.find(({ id }) => id === SECOND)!;
  second.steerWaiting = true;
  await sync(ctx);
  expect(linesOf(messageItem(ctx, SECOND))[0]).toMatch(/^Waiting for .* to read this steer$/);
  delete second.steerWaiting;
  await sync(ctx);
});

step("each message keeps its own time and actions", async (ctx: TurnWorld) => {
  const stamps = itemsOf(ctx, "stamp").filter(({ key }) => key.startsWith("stamp:steer:"));
  expect(stamps.map(({ key }) => key)).toEqual([`stamp:${FIRST}`, `stamp:${SECOND}`]);
  const [early, late] = stamps.map((stamp) => linesOf(stamp)[0]!);
  expect(early).not.toBe(late);
  // A click on each tells its own full time.
  const told: string[] = [];
  for (const stamp of [early!, late!]) {
    await clickText(ctx, stamp);
    await settle(ctx);
    told.push(statusText(ctx));
  }
  expect(new Set(told).size).toBe(2);
  // Each can be picked to edit from.
  await settleRun(ctx, "completed", 0);
  ctx.host!.dispatch("checkpoint.edit.open");
  await settle(ctx);
  const picker = await snapshot(ctx);
  for (const text of STEERS) expect(picker.split(text).length).toBeGreaterThan(2);
  ctx.host!.dispatch("checkpoint.revert.close");
});

step(
  /^the user sent a message, then (the agent replied|an automation sent one), then another message$/,
  async (ctx: TurnWorld, other: string) => {
    await startRun(ctx, 300);
    if (other === "the agent replied") {
      await addItem(ctx, "assistant_message", { text: "The cart adds tax now." });
    }
    await settleRun(ctx, "completed", 200);
    if (other === "an automation sent one") {
      const run = await startRun(ctx, 190);
      Object.assign((await turns(ctx)).messages.at(-1)!, {
        text: "Look at open pull requests.",
        createdBy: "system",
        creationSource: "mcp",
        scheduledTaskId: "task-1",
      });
      await sync(ctx);
      expect(run).toBe(currentRun(ctx));
      await settleRun(ctx, "completed", 100);
    }
    await startRun(ctx, 60);
  },
);

step("the user's two messages are spaced apart as separate messages", async (ctx: TurnWorld) => {
  await snapshot(ctx);
  const messages = itemsOf(ctx, "message");
  expect(messages).toHaveLength(3);
  const [first, other, last] = messages;
  // Each keeps the space of a message of its own above and below, whatever stands there.
  const stamps = itemsOf(ctx, "stamp");
  expect(stamps.map(({ key }) => key)).toEqual([first!, last!].map(({ key }) => `stamp:${key}`));
  expect([first!.marginTop, last!.marginTop]).toEqual([1, 1]);
  expect(stamps.map(({ marginBottom }) => marginBottom)).toEqual([1, 1]);
  expect(between(ctx, stamps[0]!.key, other!.key)).toBeGreaterThanOrEqual(1);
  expect(between(ctx, other!.key, last!.key)).toBeGreaterThanOrEqual(1);
  expect(linesOf(last!)).toEqual(["Add tax to the cart"]);
});
