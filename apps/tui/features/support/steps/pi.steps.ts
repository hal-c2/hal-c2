// features/providers/pi.feature: what the terminal shows of Pi's own items.

import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { clickText } from "../threadWorld.ts";
import {
  addCommand,
  addItem,
  itemsOf,
  lastOf,
  linesOf,
  settleRun,
  shownItems,
  startRun,
  type TurnWorld,
} from "../turnWorld.ts";
import { snapshot } from "../world.ts";

const NOTICE = "pi-notice";

// --- An extension's notification ------------------------------------------------------------------

// The MC writes Pi's `notify` dialog as a notice it marks as an extension's
// (HalC2.Pi.ThreadRuntime), between the turn's tool calls.
step("a Pi extension sends the notification {string}", async (ctx: TurnWorld, text: string) => {
  const message = text.replaceAll("\\n", "\n");
  await startRun(ctx, 60);
  await addCommand(ctx, 1);
  await addItem(ctx, "system_notice", {
    id: NOTICE,
    title: message,
    message,
    origin: "extension",
  });
  await addCommand(ctx, 2);
  await addItem(ctx, "assistant_message", { text: "Done." });
  await settleRun(ctx, "completed", 20);
});

const noticeLines = (ctx: TurnWorld) =>
  shownItems(ctx)
    .filter((item) => item.key === NOTICE)
    .flatMap(linesOf);

step("the thread shows a notice with both lines", async (ctx: TurnWorld) => {
  // In view while the settled turn's work stays folded.
  expect(linesOf(lastOf(ctx, "fold"))[0]!.startsWith("▸ ")).toBe(true);
  expect(itemsOf(ctx, "notice").map((item) => item.key)).toContain(NOTICE);
  expect(noticeLines(ctx)).toEqual(["• Lint finished", "  3 warnings"]);
  const screen = await snapshot(ctx);
  expect(screen).toContain("Lint finished");
  expect(screen).toContain("3 warnings");
});

step("it is not folded into the tool calls", async (ctx: TurnWorld) => {
  // The turn's work, opened: the commands are there, the notice is not among them.
  const fold = linesOf(lastOf(ctx, "fold"))[0]!;
  await clickText(ctx, fold.slice(2));
  // Its group counts the two commands and nothing else, and opened lists only them.
  const summary = itemsOf(ctx, "work").flatMap(linesOf)[0]!;
  expect(summary).toBe("▸ Ran 2 commands");
  await clickText(ctx, summary.slice(2));
  const work = itemsOf(ctx, "work").flatMap(linesOf).join("\n");
  expect(work).toContain("bun test cart-1");
  expect(work).toContain("bun test cart-2");
  expect(work).not.toContain("Lint finished");
  expect(work).not.toMatch(/update/i);
  expect(itemsOf(ctx, "notice").filter((item) => item.key === NOTICE)).toHaveLength(1);
});
