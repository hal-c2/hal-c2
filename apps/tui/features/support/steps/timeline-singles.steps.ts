// Scenarios of features/timeline that stand alone on the terminal client: a reply line
// that starts with inline triple-backtick code (markdown.feature), an edit the provider
// lists no changes for (tool-calls.feature).
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { plain } from "../threadWorld.ts";
import {
  addItem,
  lastOf,
  linesOf,
  setItem,
  startRun,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { snapshot } from "../world.ts";

// --- markdown.feature: a line that starts with inline triple-backtick code ----------------

/** What the MC sends in paragraph mode: the reply so far, once per paragraph it finishes. */
const PARAGRAPHS = ["```npm ci``` installs it.", "Read **https://example.com/two**.", "Three."];
const AS_READ = ["npm ci installs it.", "Read https://example.com/two.", "Three."];

type ReplyWorld = TurnWorld & { paragraphs?: string[]; replies?: string[][] };

step("response streaming is set to paragraph mode", async (ctx: ReplyWorld) => {
  await turns(ctx);
  // The MC holds a reply back to whole paragraphs; the client draws what it sends.
  ctx.paragraphs = PARAGRAPHS;
});

step(
  "an assistant streams a paragraph whose line starts with inline triple-backtick code followed by more paragraphs",
  async (ctx: ReplyWorld) => {
    await startRun(ctx, 5);
    ctx.replies = [];
    for (const count of ctx.paragraphs!.keys()) {
      const text = ctx.paragraphs!.slice(0, count + 1).join("\n\n");
      if (count === 0)
        await addItem(ctx, "assistant_message", { id: "reply", text, streaming: true });
      else await setItem(ctx, "reply", { text, streaming: true });
      const screen = await snapshot(ctx);
      const shown = replyLines(ctx);
      for (const line of shown) expect(screen).toContain(line);
      ctx.replies.push(shown);
    }
  },
);

/** The reply's own lines, without the blank ones between its paragraphs. */
const replyLines = (ctx: ReplyWorld) =>
  (lastOf(ctx, "message").lines as { text: never }[])
    .map((entry) => plain(entry.text).trim())
    .filter((text) => text !== "");

step("that line is not treated as an opening code fence", (ctx: ReplyWorld) => {
  expect(ctx.replies![0]).toEqual(AS_READ.slice(0, 1));
});

step("subsequent paragraphs continue streaming incrementally as they arrive", (ctx: ReplyWorld) => {
  expect(ctx.replies).toEqual([AS_READ.slice(0, 1), AS_READ.slice(0, 2), AS_READ]);
  // Prose, not the inside of a code block: its address is a link.
  const links = (
    lastOf(ctx, "message").lines as { text: { chunks: { link?: { url: string } }[] } }[]
  )
    .flatMap((entry) => entry.text.chunks)
    .flatMap((part) => (part.link ? [part.link.url] : []));
  expect(links).toEqual(["https://example.com/two"]);
});

// --- tool-calls.feature: an edit the provider lists no changes for ------------------------

step(
  "the provider reports a file change for {string} with an empty list of changes",
  async (ctx: TurnWorld, fileName: string) => {
    await startRun(ctx, 5);
    await addItem(ctx, "file_change", { fileName, changes: [], status: "completed" });
  },
);

// The handoff history is text the MC writes for the next agent and never sends to a
// client; the MC's own run of this scenario reads it. The client's half is the work log.
step(
  "the work log and handoff history both name {string}",
  async (ctx: TurnWorld, name: string) => {
    expect(linesOf(lastOf(ctx, "work"))).toEqual([`✎ Changed ${name} ✓  ${name}`]);
    expect(await snapshot(ctx)).toContain(name);
  },
);
