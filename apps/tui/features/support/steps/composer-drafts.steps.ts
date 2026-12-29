// composer/editors-and-keys.feature and drafting-and-sending.feature: the prompt holds what was
// typed and pasted, letter for letter, and each thread keeps its own.
import { expect } from "bun:test";

import type { OrchestrationThread } from "@hal-c2/contracts";
import type { TextareaRenderable } from "@opentui/core";

import { step } from "../../steps.ts";
import { objectRows } from "../design.ts";
import { thread } from "../fakeClient.ts";
import { chooseCommand, selectThread } from "../threadUi.ts";
import { message } from "../threadWorld.ts";
import {
  findObject,
  pasteText,
  pressKey,
  settle,
  snapshot,
  typeText,
  type World,
} from "../world.ts";
import { callsTo, composer, type ComposerWorld, updateThread } from "./composer.steps.ts";

interface DraftWorld extends ComposerWorld {
  /** What the draft must read, as the user made it. */
  wanted?: string;
}

/** The prompt's editor, as the terminal draws it. */
export const promptField = (ctx: World) =>
  (findObject(ctx, "composerInput") as unknown as { renderable: TextareaRenderable }).renderable;

/** What the user sees in the field and what would be sent are the same text. */
export function expectDraft(ctx: World, text: string) {
  expect(composer(ctx).text).toBe(text);
  expect(promptField(ctx).plainText).toBe(text);
}

const newLine = async (ctx: World) => {
  await pressKey(ctx, "Shift+Enter");
  await settle(ctx);
};

/** "Alpha" (t1, open) and "Beta" (t2) in the open thread's project. */
async function openOnTwoThreads(ctx: ComposerWorld) {
  const [open] = ctx.fake!.latestShell()!.threads;
  const named = (id: string, title: string) => ({ ...open!, id, title }) as never;
  ctx.fake!.emitShell({
    ...ctx.fake!.latestShell()!,
    threads: [named("t1", "Alpha"), named("t2", "Beta")],
  });
  ctx.fake!.emitThread({ ...thread(), id: "t2", title: "Beta" } as unknown as OrchestrationThread);
  await settle(ctx);
}

async function open(ctx: World, title: "Alpha" | "Beta") {
  await selectThread(ctx, title);
  await settle(ctx);
  expect(composer(ctx).target).toBe(title === "Alpha" ? "thread:t1" : "thread:t2");
}

async function leaveAndReturn(ctx: World) {
  await open(ctx, "Beta");
  expectDraft(ctx, "");
  await open(ctx, "Alpha");
}

// --- pasted text ------------------------------------------------------------------------------

step(
  "the user pastes text containing {string} line endings and a blank line between two paragraphs",
  async (ctx: World, ending: string) => {
    const end = { CRLF: "\r\n", CR: "\r" }[ending]!;
    await pasteText(ctx, `First paragraph.${end}${end}Second paragraph.`);
  },
);

step("the draft keeps the blank line between the two paragraphs", (ctx: World) => {
  expectDraft(ctx, "First paragraph.\n\nSecond paragraph.");
});

step("typing next appends after the pasted text", async (ctx: World) => {
  await typeText(ctx, " More.");
  await settle(ctx);
  expectDraft(ctx, "First paragraph.\n\nSecond paragraph. More.");
});

const PASTED_URL = "https://example.com/__init__/a_b_c?next=_top_";
const PASTED_PATH = "src/__tests__/my_file_name.ts";

step("the user pastes a URL and path containing paired underscores", async (ctx: DraftWorld) => {
  await openOnTwoThreads(ctx);
  await pasteText(ctx, `${PASTED_URL} ${PASTED_PATH}`);
});

step("the user reopens the draft", leaveAndReturn);

step("both strings retain every underscore as literal text", async (ctx: World) => {
  expectDraft(ctx, `${PASTED_URL} ${PASTED_PATH}`);
  // On the screen too, wherever the field wraps them.
  const shown = (await objectRows(ctx, "composerInput")).map((row) => row.trim()).join("");
  expect(shown.replaceAll(" ", "")).toContain(`${PASTED_URL}${PASTED_PATH}`);
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(callsTo(ctx, "sendReply").map((call) => call.args[1])).toEqual([
    `${PASTED_URL} ${PASTED_PATH}`,
  ]);
});

// --- a plain prompt has no formatting to carry on -----------------------------------------------

const FORMATTED = "run `mix test` and **stop**";

step("the user just closed inline code or bold text", async (ctx: ComposerWorld) => {
  await typeText(ctx, FORMATTED);
});

step("the user presses Shift+Return and types more text", async (ctx: World) => {
  await newLine(ctx);
  await typeText(ctx, "then tell me");
  await settle(ctx);
});

step("the new line is plain and the previous formatting remains", async (ctx: World) => {
  expectDraft(ctx, `${FORMATTED}\nthen tell me`);
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(callsTo(ctx, "sendReply").map((call) => call.args[1])).toEqual([
    `${FORMATTED}\nthen tell me`,
  ]);
});

// --- quotes -------------------------------------------------------------------------------------

const QUOTED = "> Totals are rounded down.\nThey should be rounded to the nearest cent.";

step("a comment follows a quote without a blank line", async (ctx: ComposerWorld) => {
  await openOnTwoThreads(ctx);
  await typeText(ctx, QUOTED.split("\n")[0]!);
  await newLine(ctx);
  await typeText(ctx, QUOTED.split("\n")[1]!);
  await settle(ctx);
  expectDraft(ctx, QUOTED);
});

step("the user leaves the thread and returns", leaveAndReturn);

step("the comment still immediately follows the quote", async (ctx: World) => {
  expectDraft(ctx, QUOTED);
  const rows = (await snapshot(ctx)).split("\n");
  const at = rows.findIndex((row) => row.includes("> Totals are rounded down."));
  expect(at).toBeGreaterThanOrEqual(0);
  expect(rows[at + 1]).toContain("They should be rounded to the nearest cent.");
});

const REPLY = "Totals are rounded down.";

// The terminal's quote is a chip under the prompt: the line under it is the prompt itself.
step("the composer holds a quote from the agent's reply", async (ctx: ComposerWorld) => {
  await updateThread(ctx, (detail) => ({
    ...detail,
    messages: [message("r1", "assistant", REPLY, 1)] as never,
  }));
  await chooseCommand(ctx, "Quote part of a reply in the prompt…");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(composer(ctx).citations.map(({ label }) => label)).toEqual([`“${REPLY}”`]);
});

step("the user types a comment on the line under it and sends the message", async (ctx: World) => {
  await typeText(ctx, "Why down?");
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

step("the quote and the comment arrive as separate paragraphs", (ctx: World) => {
  const [sent, ...others] = callsTo(ctx, "sendReply").map((call) => call.args[1] as string);
  expect(others).toEqual([]);
  const paragraphs = sent!.split("\n\n");
  expect(paragraphs).toHaveLength(2);
  expect(paragraphs).toContain("Why down?");
  const quote = paragraphs.find((paragraph) => paragraph !== "Why down?")!;
  expect(quote).toMatch(/^\[Assistant quote\]\(hal-c2-citation:\/\/v1\/[^)\s]+\)$/);
  expect(new URLSearchParams(quote.slice(quote.indexOf("?") + 1, -1)).get("text")).toBe(REPLY);
});

// --- undo stays in its own thread -----------------------------------------------------------------

const FILE = "src/cart.ts";
const chips = (ctx: World) => composer(ctx).references.map(({ path }) => path);

async function mentionFile(ctx: World) {
  await typeText(ctx, "@");
  await settle(ctx);
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expectDraft(ctx, `@${FILE} `);
  expect(chips(ctx)).toEqual([FILE]);
}

/** Erases the draft key by key, as far as its start. */
async function erase(ctx: World) {
  for (let left = composer(ctx).text.length; left > 0; left -= 1) await pressKey(ctx, "Backspace");
  await settle(ctx);
  expectDraft(ctx, "");
  expect(chips(ctx)).toEqual([]);
}

step(
  "the user deleted a file chip from the draft of {string}",
  async (ctx: ComposerWorld, title: string) => {
    expect(title).toBe("Alpha");
    await openOnTwoThreads(ctx);
    ctx.fake!.override("listEntries", async () => [{ path: FILE, kind: "file" }] as never);
    await mentionFile(ctx);
    await erase(ctx);
  },
);

step("the user switches to {string} and undoes", async (ctx: World, title: string) => {
  await open(ctx, title as "Beta");
  await pressKey(ctx, "Ctrl+Z");
  await settle(ctx);
});

step(
  "nothing from the draft of {string} is put into the draft of {string}",
  async (ctx: World, from: string, into: string) => {
    expect([from, into]).toEqual(["Alpha", "Beta"]);
    expect(composer(ctx).target).toBe("thread:t2");
    expectDraft(ctx, "");
    expect(chips(ctx)).toEqual([]);
  },
);

step(
  "undoing in {string} before switching brings the chip back whole",
  async (ctx: World, title: string) => {
    await open(ctx, title as "Alpha");
    // Its own undo went with the switch too: the chip is put in and deleted once more.
    await mentionFile(ctx);
    await erase(ctx);
    await pressKey(ctx, "Ctrl+Z");
    await settle(ctx);
    expectDraft(ctx, `@${FILE} `);
    expect(chips(ctx)).toEqual([FILE]);
  },
);
