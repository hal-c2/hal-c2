// tui/appearance.feature: escape sequences in the text of a reply, a command or an error stay
// out of the terminal, read from the bytes it is sent.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { clickText, openThread } from "../threadWorld.ts";
import { addCommand, addItem, settleRun, startRun, type TurnWorld } from "../turnWorld.ts";
import { pressKey, settle, snapshot, typeText } from "../world.ts";

// Every pattern here is about control characters.
/* oxlint-disable no-control-regex */

interface EscapeWorld extends TurnWorld {
  /** Bring the text on screen, where it is not there yet. */
  read?: () => Promise<unknown>;
}

/** A colour, a bell, a window title and, as their one-character forms, a clear and a title. */
const TEXT =
  "alpha \x1b[31mbravo\x1b[0m \x07charlie \x1b]0;stolen title\x07delta \x9b2Jecho \x9d0;stolen too\x9cfoxtrot";
const DRAWN = "alpha bravo charlie delta echo foxtrot";

const TEXTS: Record<string, (ctx: EscapeWorld) => Promise<void>> = {
  "the agent's reply": async (ctx) => {
    await startRun(ctx, 30);
    await addItem(ctx, "assistant_message", { id: "answer", text: TEXT });
    await settleRun(ctx, "completed", 30);
  },
  "a command's output": async (ctx) => {
    await startRun(ctx);
    ctx.fake!.override("getCommandOutput", async () => ({ output: TEXT, running: false }));
    await addCommand(ctx, 1);
    ctx.read = () => clickText(ctx, "bun test cart-1");
  },
  "a failed turn's error": async (ctx) => {
    await startRun(ctx);
    await addItem(ctx, "error", {
      status: "failed",
      failure: { class: "provider_error", code: "turn_failed", message: TEXT, retryable: false },
    });
    await settleRun(ctx, "failed", 1);
  },
  "the reason a send failed": async (ctx) => {
    ctx.fake!.override("sendReply", () => Promise.reject(new Error(TEXT)));
    ctx.read = async () => {
      await typeText(ctx, "Add tax to the cart");
      await pressKey(ctx, "Enter");
    };
  },
  "the cluster settings' error": async (ctx) => {
    ctx.fake!.override("clusterStatus", () => Promise.reject(new Error(TEXT)));
    ctx.read = async () => ctx.host!.dispatch("settings.open");
  },
};

step(
  /^(the agent's reply|a command's output|a failed turn's error|the reason a send failed|the cluster settings' error) holds escape sequences between its words$/,
  async (ctx: EscapeWorld, name: string) => {
    ctx.readsTerminal = true;
    await openThread(ctx);
    await TEXTS[name]!(ctx);
  },
);

step("the user reads it in the terminal client", async (ctx: EscapeWorld) => {
  await ctx.read?.();
  await settle(ctx);
});

step("every word of it is on the screen", async (ctx: EscapeWorld) => {
  expect(await snapshot(ctx)).toContain(DRAWN);
});

step("the terminal is sent none of its escape sequences", (ctx: EscapeWorld) => {
  const { written } = ctx.terminal!;
  expect(written).not.toContain("stolen");
  expect(written).not.toContain("[31m");
  // The one bell OpenTUI writes itself ends the cursor's colour.
  const texts = written.replace(/\u001b\]12;#[0-9a-f]{6}\u0007/g, "");
  expect(texts).not.toMatch(/[\u0007\u0080-\u009f]/);
  // The words went out by the bytes read here.
  for (const word of DRAWN.split(" ")) expect(written).toContain(word);
});

step("only its words are on the clipboard", (ctx: EscapeWorld) => {
  expect(ctx.clipboard).toEqual([DRAWN]);
});
