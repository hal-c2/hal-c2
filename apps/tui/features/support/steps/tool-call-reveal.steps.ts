// An opened call's output comes into view (features/timeline/tool-calls.feature).
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { clickText, settle } from "../threadWorld.ts";
import { addCommand, addItem, startRun } from "../turnWorld.ts";
import { pressKey, snapshot } from "../world.ts";
import { servesReturned, type ReturnsWorld } from "./timeline-tool-calls.steps.ts";

export interface RevealWorld extends ReturnsWorld {
  /** What the rows "the user expands it" opens say, when not the one command's. */
  expands?: ReadonlyArray<string>;
}

const PRINTED = Array.from({ length: 12 }, (_, n) => `test ${n + 1} passed`);

/** The timeline's rows on the screen: the main pane's, down to the offer to scroll to the end. */
async function timelineRows(ctx: ReturnsWorld): Promise<string[]> {
  const rows = (await snapshot(ctx)).split("\n").map((row) => row.split("││").at(-1)!);
  return rows.slice(
    0,
    rows.findIndex((row) => row.includes("Scroll to end")),
  );
}

step("the user has scrolled up in the history of {string}", async (ctx: ReturnsWorld) => {
  await startRun(ctx);
  servesReturned(ctx, { "call-1": `${PRINTED.join("\n")}\n` });
  const reply = (n: number) => addItem(ctx, "assistant_message", { text: `Reply ${n}.` });
  for (let n = 1; n <= 20; n += 1) await reply(n);
  await addCommand(ctx, 1);
  for (let n = 21; n <= 50; n += 1) await reply(n);
  await snapshot(ctx);
  await pressKey(ctx, "PgUp");
  await snapshot(ctx);
});

step("a command's row sits just above the composer", async (ctx: ReturnsWorld) => {
  const last = async () => (await timelineRows(ctx)).at(-1)!;
  for (let at = 0; at < 80 && !(await last()).includes("bun test cart-1"); at += 1) {
    ctx.host!.dispatch("timeline.scroll", { by: -1 });
    await settle();
  }
  expect(await last()).toContain("bun test cart-1");
});

step("the user expands it", async (ctx: RevealWorld) => {
  for (const label of ctx.expands ?? ["bun test cart-1"]) {
    await clickText(ctx, label);
    await settle();
  }
  await snapshot(ctx);
});

step("the command's whole output is in view above the composer", async (ctx: ReturnsWorld) => {
  const rows = (await timelineRows(ctx)).map((row) => row.replace(/│$/, "").trim());
  // Its last row is the view's last, and the call's own row is still above it all.
  expect(rows.slice(-PRINTED.length)).toEqual(PRINTED);
  expect(rows.at(-PRINTED.length - 1)).toContain("bun test cart-1");
});
