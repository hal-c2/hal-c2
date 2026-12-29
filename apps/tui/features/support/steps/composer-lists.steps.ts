// composer/editors-and-keys.feature: Tab, Shift+Tab and a new line in a Markdown list. The
// prompt is plain text, so a list is what its lines read as.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { pasteText, pressKey, settle, typeText, type World } from "../world.ts";
import { expectDraft, promptField } from "./composer-drafts.steps.ts";
import { composer } from "./composer.steps.ts";

const press = async (ctx: World, key: string, times = 1) => {
  for (let at = 0; at < times; at += 1) await pressKey(ctx, key);
  await settle(ctx);
};

/** Types the lines, a new line between them: none may turn into something else on the way. */
const typeLines = async (ctx: World, ...lines: string[]) => {
  for (const [at, line] of lines.entries()) {
    if (at > 0) await press(ctx, "Shift+Enter");
    await typeText(ctx, line);
  }
  await settle(ctx);
  expectDraft(ctx, lines.join("\n"));
};

/** The draft and its caret, where `marked` has "|"; and typing goes in there. */
const expectAt = async (ctx: World, ...marked: string[]) => {
  const [ahead, rest] = marked.join("\n").split("|") as [string, string];
  const field = promptField(ctx);
  expectDraft(ctx, ahead + rest);
  expect(field.getTextRange(0, field.cursorOffset)).toBe(ahead);
  await typeText(ctx, "~");
  await settle(ctx);
  expectDraft(ctx, `${ahead}~${rest}`);
  await press(ctx, "Backspace");
  expectDraft(ctx, ahead + rest);
};

step(
  "the draft reads {string} and then {string} on the next line",
  async (ctx: World, first: string, second: string) => {
    if (ctx.stepType === "Context") await typeLines(ctx, first, second);
    else expectDraft(ctx, `${first}\n${second}`);
  },
);

// "nes|ted", to tell a caret that stays from one that jumps to the end.
step("the caret is in {string}", async (ctx: World, line: string) => {
  expect(composer(ctx).text.endsWith(line)).toBe(true);
  await press(ctx, "Left", 3);
});

step(
  "{string} becomes the first item of a numbered list under {string}",
  (ctx: World, nested, outer) => expectDraft(ctx, `1. ${outer}\n   1. ${nested}`),
);

step("it lines up with the text of {string}, not its number", (ctx: World, outer: string) => {
  const [first, second] = promptField(ctx).plainText.split("\n");
  expect(second!.search(/\S/)).toBe(first!.indexOf(outer));
});

step("the caret is still in {string}", async (ctx: World, word: string) => {
  const at = word.length - 3;
  await expectAt(ctx, "1. first", `   1. ${word.slice(0, at)}|${word.slice(at)}`);
  // The Tab was one action: one undo more than the "~" and its Backspace takes it back.
  await press(ctx, "Ctrl+Z", 3);
  expectDraft(ctx, `1. first\n2. ${word}`);
});

step("{string} already has a nested item {string}", async (ctx: World, outer: string, nested) => {
  await typeLines(ctx, `1. ${outer}`, `   ${nested}`);
});

step("the next line reads {string} at the outer level", async (ctx: World, line: string) => {
  await press(ctx, "Shift+Enter");
  await typeText(ctx, line);
  await settle(ctx);
  expectDraft(ctx, `1. first\n   1. one\n${line}`);
});

step("the user presses Tab on {string}", async (ctx: World, line: string) => {
  expect(composer(ctx).text.endsWith(`\n${line}`)).toBe(true);
  await press(ctx, "Tab");
});

step("{string} is numbered 2 under {string}", async (ctx: World, word: string, outer: string) => {
  await expectAt(ctx, `1. ${outer}`, "   1. one", `   2. ${word}|`);
});

step(
  "the draft reads {string}, then {string} nested under it as {string}",
  async (ctx: World, first: string, _second: string, nested: string) => {
    await typeLines(ctx, first, `   ${nested}`);
  },
);

step("the caret is at the end of {string}", (ctx: World, word: string) => {
  const field = promptField(ctx);
  expect(field.getTextRange(0, field.cursorOffset).endsWith(word)).toBe(true);
});

step("the user presses Shift+Tab", (ctx: World) => press(ctx, "Shift+Tab"));

step("{string} is item 2 of the outer list again", (ctx: World, word: string) =>
  expectDraft(ctx, `1. first\n2. ${word}`),
);

step("the caret stays at the end of {string}", (ctx: World, word: string) =>
  expectAt(ctx, "1. first", `2. ${word}|`),
);

step("Shift+Tab on a top-level line still switches between Build and Plan", async (ctx: World) => {
  const { text, interactionMode } = composer(ctx);
  expect(interactionMode).toBe("default");
  await press(ctx, "Shift+Tab");
  expect(composer(ctx).interactionMode).toBe("plan");
  await press(ctx, "Shift+Tab");
  expect(composer(ctx).interactionMode).toBe("default");
  expectDraft(ctx, text);
});

step("the caret is on an empty item nested under {string}", async (ctx: World, outer: string) => {
  await typeLines(ctx, outer, "   1. ");
});

step("{string} follows at the outer level", async (ctx: World, line: string) => {
  const { text } = composer(ctx);
  // Pasted, for a new line typed here is what the scenario is about.
  await pasteText(ctx, `\n${line}`);
  await press(ctx, "Up");
  const field = promptField(ctx);
  expect(field.getTextRange(0, field.cursorOffset)).toBe(text);
  expectDraft(ctx, `${text}\n${line}`);
});

step("the user adds a new line", (ctx: World) => press(ctx, "Shift+Enter"));

step("the empty item becomes item 2 of the outer list", async (ctx: World) => {
  expect(composer(ctx).text.split("\n").slice(0, 2)).toEqual(["1. first", "2. "]);
  await expectAt(ctx, "1. first", "2. |", composer(ctx).text.split("\n")[2]!);
});

step("{string} is renumbered 3", (ctx: World, word: string) =>
  expectDraft(ctx, `1. first\n2. \n3. ${word}`),
);

step(
  "the caret is on an empty item that was just moved out to the outer list",
  async (ctx: World) => {
    await typeLines(ctx, "1. first", "   1. ");
    await press(ctx, "Shift+Enter");
    expectDraft(ctx, "1. first\n2. ");
  },
);

step("that line is no longer a list item", (ctx: World) => expectAt(ctx, "1. first", "|"));

// The prompt shows Markdown as it is typed, so the marker is what there is to keep.
step(
  "the user types {string} on a new line in the composer so it becomes a list",
  async (ctx: World, marker: string) => {
    await typeLines(ctx, "Steps:", `${marker} `);
  },
);

step("the user presses Backspace immediately", (ctx: World) => press(ctx, "Backspace"));

step("the line is plain text reading {string}", async (ctx: World, marker: string) => {
  await expectAt(ctx, "Steps:", `${marker}|`);
  // Plain: a new line goes on below it, and the marker stays.
  await press(ctx, "Shift+Enter");
  expectDraft(ctx, `Steps:\n${marker}\n`);
});
