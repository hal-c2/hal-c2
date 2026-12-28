// What an opened tool call shows of itself: its result to the digit, the screen its command
// left, its command and input in their own languages (features/timeline/tool-calls.feature).
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { snapshot } from "../world.ts";
import { clickText, settle } from "../threadWorld.ts";
import { addItem, setItem, startRun } from "../turnWorld.ts";
import {
  ranPrinting,
  returnedRows,
  servesReturned,
  showsRows,
  type CommandWorld,
  type ReturnsWorld,
} from "./timeline-tool-calls.steps.ts";

// --- integers a double cannot hold ------------------------------------------------------------

interface DigitsWorld extends ReturnsWorld {
  /** The digits as the scenario writes them, never read as a number. */
  integers?: string[];
}

step(
  /^a tool returns JSON text containing a 64-bit integer such as (\d+) or (\d+)$/,
  async (ctx: DigitsWorld, ...integers: string[]) => {
    // Each is one a JavaScript number would write differently.
    for (const digits of integers) expect(String(Number(digits))).not.toBe(digits);
    ctx.integers = integers;
    await startRun(ctx);
    servesReturned(ctx, { ids: `{"ids":[${integers.join(",")}]}` });
    await addItem(ctx, "dynamic_tool", { id: "ids", toolName: "tracker.search", input: {} });
  },
);

step("the work log formats that tool output for display", async (ctx: DigitsWorld) => {
  await clickText(ctx, "tracker.search");
  await settle();
});

step(
  "the exact integer digits are preserved without floating-point rounding",
  async (ctx: DigitsWorld) => {
    const [first, second] = ctx.integers!;
    const shown = `{"ids":[${first},${second}]}`;
    expect(returnedRows(ctx, "tracker.search")).toEqual([shown]);
    expect(await snapshot(ctx)).toContain(shown);
  },
);

// --- wide and combining characters --------------------------------------------------------------

step(/^a command printed "([^"]+)"$/, async (ctx: CommandWorld, text: string) => {
  await ranPrinting(ctx, text);
  await clickText(ctx, "bun test cart-1");
  await settle();
  await showsRows(ctx, [text]);
});

/** Resolves when the client next asks for the command's output, which it does a throttle apart. */
const nextOutputAsked = (ctx: CommandWorld) =>
  new Promise<void>((resolve) => {
    ctx.fake!.override("getCommandOutput", async () => {
      resolve();
      return { output: ctx.printed ?? "", running: false };
    });
  });

/** What is drawn in the output's column `column` (from 1), a cell of its first row. */
async function outputCell(ctx: CommandWorld, column: number): Promise<string> {
  const rows = (await snapshot(ctx)).split("\n");
  const call = rows.findIndex((row) => row.includes("bun test cart-1"));
  // The output is set in four columns from its call's icon.
  const left = Bun.stringWidth(rows[call]!.slice(0, rows[call]!.indexOf("$"))) + 4;
  const { width, buffers } = ctx.app!.setup.renderer.currentRenderBuffer;
  return String.fromCodePoint(buffers.char[(call + 1) * width + left + column - 1]!);
}

// The MC draws the command's screen (test/steps/timeline/tool_calls_steps.exs overwrites the
// column there); what it answers with then is what the terminal has to show, cell for cell.
step(
  "the command replaces the fourth terminal column with {string}",
  async (ctx: CommandWorld, text: string) => {
    ctx.printed = ctx.printed!.replace(/.$/u, text);
    const asked = nextOutputAsked(ctx);
    await setItem(ctx, "call-1", { outputSize: ctx.printed.length + 100 });
    await asked;
    await settle();
    // 界 takes two columns and é one, so what replaced the fourth column is drawn in it.
    expect(await outputCell(ctx, 4)).toBe(text);
  },
);
