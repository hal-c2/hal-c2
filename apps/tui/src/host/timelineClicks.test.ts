// What the timeline's rows say, and what a click on one or a Stop leaves the user with.
import { afterEach, describe, expect, it } from "bun:test";

import { composer } from "../../features/support/steps/composer.steps.ts";
import { clickText } from "../../features/support/threadWorld.ts";
import {
  addCommand,
  addItem,
  itemsOf,
  linesOf,
  setThread,
  settleRun,
  startRun,
  turns,
  type TurnWorld,
} from "../../features/support/turnWorld.ts";
import { pressKey, settle, snapshot, typeText } from "../../features/support/world.ts";

const worlds: TurnWorld[] = [];

afterEach(async () => {
  for (const ctx of worlds.splice(0))
    for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
});

function world(): TurnWorld {
  const ctx = { tags: [], cleanups: [] } as unknown as TurnWorld;
  worlds.push(ctx);
  return ctx;
}

describe("a click in the timeline", () => {
  it("leaves the keyboard with the prompt", async () => {
    const ctx = world();
    await startRun(ctx);
    ctx.fake!.override("getCommandOutput", async () => ({ output: "ok\n", running: false }));
    await addItem(ctx, "assistant_message", { text: "The cart is counted." });
    await addCommand(ctx, 1);
    await typeText(ctx, "And ");
    // On text, on a row that opens, and on the empty part of the pane.
    await clickText(ctx, "The cart is counted.");
    await typeText(ctx, "the ");
    await clickText(ctx, "bun test cart-1");
    await typeText(ctx, "tax");
    await settle(ctx);
    expect(await snapshot(ctx)).toContain("ok");
    expect(composer(ctx).text).toBe("And the tax");
  });

  it("brings an opened call's row into view when its output cannot be had", async () => {
    const ctx = world();
    await startRun(ctx);
    ctx.fake!.override("getCommandOutput", () => Promise.reject(new Error("the MC is away")));
    for (let n = 1; n <= 20; n += 1)
      await addItem(ctx, "assistant_message", { text: `Reply ${n}.` });
    await addCommand(ctx, 1);
    for (let n = 21; n <= 50; n += 1)
      await addItem(ctx, "assistant_message", { text: `Reply ${n}.` });
    await snapshot(ctx);
    await pressKey(ctx, "PgUp");
    const above = async () => {
      const rows = (await snapshot(ctx)).split("\n");
      return rows[rows.findIndex((row) => row.includes("Scroll to end")) - 1]!;
    };
    for (let at = 0; at < 80 && !(await above()).includes("bun test cart-1"); at += 1) {
      ctx.host!.dispatch("timeline.scroll", { by: -1 });
      await settle(ctx);
    }
    expect(await above()).toContain("bun test cart-1");
    await clickText(ctx, "bun test cart-1");
    expect(await above()).toContain("Output unavailable");
  });
});

describe("a failed command's row", () => {
  it.each([30, 40, 45, 50, 55, 60])(
    "says a command of %d characters whole once opened",
    async (size) => {
      const ctx = world();
      await startRun(ctx);
      ctx.fake!.override("getCommandOutput", async () => ({ output: "", running: false }));
      const input = `ls ${"a".repeat(size - 3)}`;
      await addItem(ctx, "command_execution", { input, status: "failed", exitCode: 127 });
      ctx.host!.dispatch("command.toggle", { id: (await turns(ctx)).items.at(-1)!.id });
      await settle(ctx);
      // A long one breaks over the rows below its own.
      const said = itemsOf(ctx, "work").flatMap(linesOf).join("").replaceAll(" ", "");
      expect(said).toContain(input.replaceAll(" ", ""));
    },
  );
});

describe("a live thought's row", () => {
  it("says the start of the thought on one row, line breaks or not", async () => {
    const ctx = world();
    await startRun(ctx);
    const text = "Read the cart.\n\nThen the tax.";
    await addItem(ctx, "reasoning", { text, status: "running", streaming: true });
    expect(await snapshot(ctx)).toContain("Read the cart. Then the tax.");
  });
});

describe("Stop on work the turn left running", () => {
  const stopped = async (asked: boolean) => {
    const ctx = world();
    await startRun(ctx, 60);
    await addItem(ctx, "command_execution", {
      id: "server",
      input: "npm run dev",
      status: "running",
    });
    await settleRun(ctx, "completed", 20);
    const command = (await turns(ctx)).items.find((item) => item.id === "server")!;
    (await turns(ctx)).items.splice((await turns(ctx)).items.indexOf(command), 1, {
      ...command,
      status: "running",
      completedAt: null,
    });
    await setThread(ctx, {});
    ctx.fake!.override("interrupt", async () => asked);
    await clickText(ctx, "■ Stop");
    return ctx.host!.state.get("status");
  };

  it("says that it was asked to stop", async () => {
    expect(await stopped(true)).toMatchObject({ text: "Asked the background work to stop." });
  });

  it("says so when it had already ended", async () => {
    expect(await stopped(false)).toMatchObject({ text: "The background work had already ended." });
  });
});
