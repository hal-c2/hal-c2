// composer/editors-and-keys.feature: list lines in the prompt (a plain TextArea).
// "One undo undoes one action" stays @backlog-tui: see the PR for why.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { findObject, pressKey, settle, typeText, type World } from "../world.ts";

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
