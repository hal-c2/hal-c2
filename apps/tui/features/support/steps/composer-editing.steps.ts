// composer/editors-and-keys.feature: list lines and undo in the prompt (a plain TextArea).
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import {
  findObject,
  pasteText,
  pressKey,
  settle,
  snapshot,
  typeText,
  type World,
} from "../world.ts";
import { composer, openOnThread } from "./composer.steps.ts";

const promptText = (ctx: World) =>
  findObject(ctx, "composerInput").get("plainText") ?? findObject(ctx, "composerInput").get("text");

// Shift+Enter is the prompt's "new line"; plain Enter sends.
async function newLine(ctx: World) {
  await pressKey(ctx, "shift+return");
  await settle(ctx);
}

step("the draft's last line is {string}", async (ctx: World, line: string) => {
  await typeText(ctx, "Steps:");
  await newLine(ctx);
  await typeText(ctx, line);
  await settle(ctx);
  expect(promptText(ctx)).toBe(`Steps:\n${line}`);
});

step("the user starts a new line", newLine);

step(
  "the line {string} is kept and a new line starts below it",
  async (ctx: World, line: string) => {
    // Nothing is removed or turned into a list: the new line is empty and last.
    expect(promptText(ctx)).toBe(`Steps:\n${line}\n`);
    const input = findObject(ctx, "composerInput");
    expect(String(input.get("plainText") ?? input.get("text")).split("\n")).toEqual([
      "Steps:",
      line,
      "",
    ]);
  },
);

step("the user typed, pasted, then typed more", async (ctx: World) => {
  await openOnThread(ctx as never);
  await typeText(ctx, "fix ");
  await pasteText(ctx, "the tax line");
  await typeText(ctx, " today");
  await settle(ctx);
  expect(promptText(ctx)).toBe("fix the tax line today");
});

step("the user undoes once", async (ctx: World) => {
  await pressKey(ctx, "Ctrl+Z");
  await settle(ctx);
});

step("only the last action is undone", async (ctx: World) => {
  // The typing after the paste goes, all of it; the paste and what came before stay. The
  // screen, the field and what would be sent say the same.
  expect(promptText(ctx)).toBe("fix the tax line");
  expect(composer(ctx as never).text).toBe("fix the tax line");
  const frame = await snapshot(ctx);
  expect(frame).toContain("fix the tax line");
  expect(frame).not.toContain("today");
});
