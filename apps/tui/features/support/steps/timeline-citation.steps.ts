// features/timeline/scrolling-and-links.feature, "The user cites part of a reply": the
// terminal has no pointer selection in the conversation, so the user chooses the reply
// and the sentence from pickers (palette: "Quote part of a reply in the prompt…"). The
// quote is a chip on the prompt, and the message carries it as a citation link.
import { expect } from "bun:test";

import type { TuiComposerState, TuiSelectState } from "../../../src/host/composerState.ts";
import { step } from "../../steps.ts";
import { objectRows } from "../design.ts";
import { chooseCommand } from "../threadUi.ts";
import type { ThreadWorld } from "../threadWorld.ts";
import { clickObject, pressKey, settle, typeText, type World } from "../world.ts";

const composer = (ctx: World) => ctx.host!.state.get("composer") as TuiComposerState;
const select = (ctx: World) => ctx.host!.state.get("select") as TuiSelectState;

// The last reply of the background's long thread reads "Reply 39 / Second paragraph of Reply 39."
const REPLY = "Reply 39";
const SENTENCE = "Second paragraph of Reply 39.";
const COMMENT = "Is this rounded?";

async function choose(ctx: World, label: string) {
  await settle(ctx);
  const index = select(ctx).options.findIndex((option) => option.label === label);
  expect(index, `no "${label}" in the picker`).toBeGreaterThanOrEqual(0);
  for (let i = 0; i < index; i += 1) await pressKey(ctx, "Down");
  await pressKey(ctx, "Enter");
  await settle(ctx);
}

step("the user selects a sentence in the agent's reply and cites it", async (ctx: ThreadWorld) => {
  await chooseCommand(ctx, "Quote part of a reply in the prompt…");
  await choose(ctx, REPLY);
  // The reply's sentences, to choose from.
  expect(select(ctx).options.map((option) => option.label)).toEqual([REPLY, SENTENCE]);
  await choose(ctx, SENTENCE);
});

step("the composer holds a citation of that sentence", async (ctx: World) => {
  const [chip, ...rest] = composer(ctx).citations;
  expect(rest).toEqual([]);
  expect(chip!.label).toBe(`“${SENTENCE}”`);
  // The text is not poured into the prompt: the chip holds it.
  expect(composer(ctx).text).toBe("");
  const [row] = await objectRows(ctx, "composerReferences");
  expect(row!.trim()).toBe(`× “${SENTENCE}”`);
});

step("the user can add a comment to the citation", async (ctx: World) => {
  const [chip] = composer(ctx).citations;
  await clickObject(ctx, `composerCitationLabel-${chip!.id}`);
  expect(ctx.host!.state.get("ask")).toMatchObject({ label: "comment" });
  await typeText(ctx, COMMENT);
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(composer(ctx).citations[0]).toMatchObject({ commented: true, label: `“${COMMENT}”` });
  // Sent, the message carries the quote and the comment in one citation link.
  await typeText(ctx, "See this");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  const sent = ctx.fake!.calls.filter((call) => call.method === "sendReply");
  expect(sent).toHaveLength(1);
  const text = sent[0]!.args[1] as string;
  expect(text.startsWith("See this\n\n[Assistant quote](hal-c2-citation://v1/")).toBe(true);
  const link = /\(hal-c2-citation:\/\/v1\/([^/]+)\/([^/]+)\/([^?]+)\?([^)]+)\)/.exec(text)!;
  expect(link[3]).toBe("Reply-39");
  const query = new URLSearchParams(link[4]);
  expect(query.get("text")).toBe(SENTENCE);
  expect(query.get("comment")).toBe(COMMENT);
  expect(composer(ctx).citations).toEqual([]);
});
