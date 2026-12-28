// features/timeline/markdown.feature on the terminal client: the links in a reply that name
// files. A file's chip opens the file viewer when clicked; a web link is the terminal's.
import { expect } from "bun:test";
import { TextAttributes } from "@opentui/core";

import type { TuiFilesState } from "../../../src/host/filesState.ts";
import { chipFile } from "../../../src/host/styledText.ts";
import { THEME } from "../../../src/theme.ts";
import { step } from "../../steps.ts";
import { cellAt, expectColour, rectOf, regionRows, textAt } from "../design.ts";
import { clickText } from "../threadWorld.ts";
import { addItem, messageItem, startRun, turns, type TurnWorld } from "../turnWorld.ts";
import { resize, settle as settleUi, snapshot } from "../world.ts";

const FILES: Record<string, string> = { "data/q3.csv": "Region,Total\nNorth,12\nSouth,30\n" };

/** A reply on screen, in a project whose files read as `FILES` or as their own path. */
async function answer(ctx: TurnWorld, text: string) {
  await turns(ctx);
  ctx.fake!.override("readFile", async (_cwd: string, path: string) => ({
    contents: FILES[path] ?? `the text of ${path}`,
    truncated: false,
  }));
  await startRun(ctx, 5);
  await addItem(ctx, "assistant_message", { id: "cite", text, streaming: false });
  await settleUi(ctx);
}

const chunksOf = (ctx: TurnWorld) =>
  messageItem(ctx, "cite").lines.flatMap((line) => line.text.chunks);
const viewer = (ctx: TurnWorld) => (ctx.host!.state.get("files") as TuiFilesState).viewer;

step(
  /^the agent's reply holds "(\[[^\]]*(?:\][^\]]*)?\]\([^"]+\))"$/,
  async (ctx: TurnWorld, link: string) => answer(ctx, `See ${link} and [the site](https://a.dev).`),
);

const cellOf = async (ctx: TurnWorld, text: string) => {
  const { x, y } = await textAt(ctx, text);
  return (await cellAt(ctx, x, y)).span;
};

const labelOf = (path: string) =>
  path.endsWith("考試.pdf") ? "exam" : path.slice(path.lastIndexOf("/") + 1);

step(
  "it is shown as a file chip for {string}, not as a web link",
  async (ctx: TurnWorld, path: string) => {
    const label = labelOf(path);
    const chips = chunksOf(ctx).filter((part) => chipFile(part));
    expect(chips.map((part) => [part.text, chipFile(part), part.link])).toEqual([
      [label, { path, line: null }, undefined],
    ]);
    // A web link beside it is underlined; the chip only has the accent colour.
    const [chip, web] = [await cellOf(ctx, label), await cellOf(ctx, "the site")];
    expectColour(chip.fg, THEME.accent);
    expect(chip.attributes & TextAttributes.UNDERLINE).toBe(0);
    expect(web.attributes & TextAttributes.UNDERLINE).toBe(TextAttributes.UNDERLINE);
    // The words around the chip open nothing, and the chip opens its file.
    await clickText(ctx, "See ");
    expect(viewer(ctx)).toBeNull();
    await clickText(ctx, label);
    expect(viewer(ctx)).toMatchObject({ path });
    expect(await snapshot(ctx)).toContain("the text of");
  },
);

step("it is not shown as a file chip", async (ctx: TurnWorld) => {
  const written = chunksOf(ctx).find((part) => part.text === "write");
  expect(written).toBeDefined();
  expect(chipFile(written!)).toBeNull();
  await clickText(ctx, "write");
  expect(viewer(ctx)).toBeNull();
});

const SENTENCE =
  "Totals are in [the site](https://a.dev), rounded by `roundToCent`, and tested in [cart.test.ts](src/cart.test.ts).";
const PLAIN = "Totals are in the site, rounded by roundToCent, and tested in cart.test.ts.";

step(
  "the agent's reply ends a sentence with a file chip followed by a full stop",
  // The same words without a link or code follow, to compare where they wrap.
  async (ctx: TurnWorld) => answer(ctx, `${SENTENCE}\n\n${PLAIN}`),
);

/** The rows the sentence takes on screen, and those of the same words as plain text. */
async function sentenceRows(ctx: TurnWorld): Promise<[string[], string[]]> {
  const drawn = await regionRows(ctx, rectOf(ctx, "timelineColumn"));
  const rows = drawn.map((row) => row.trim());
  const take = (from: number) => {
    const at = rows.findIndex((row, index) => index >= from && row.startsWith("Totals are"));
    const end = rows.indexOf("", at);
    return { taken: rows.slice(at, end), end };
  };
  const sentence = take(0);
  return [sentence.taken, take(sentence.end).taken];
}

const wraps = new WeakMap<object, Array<[string[], string[]]>>();

step("the chip reaches the end of a line", async (ctx: TurnWorld) => {
  const seen: Array<[string[], string[]]> = [];
  // One cell at a time: at one of the widths the chip fits and its full stop does not.
  for (let columns = 100; columns >= 76; columns -= 1) {
    await resize(ctx, columns, 40);
    seen.push(await sentenceRows(ctx));
  }
  wraps.set(ctx, seen);
});

step(
  "the full stop wraps with the chip and is never alone at the start of a line",
  (ctx: TurnWorld) => {
    const rows = wraps.get(ctx)!.map(([lines]) => lines);
    const lengths = new Set(rows.map((lines) => lines.length));
    expect(lengths.size).toBeGreaterThan(1);
    for (const lines of rows) {
      expect(lines.at(-1)).toMatch(/[a-z]\.$/);
      expect(lines.filter((line) => /^[.,]/.test(line))).toEqual([]);
    }
  },
);

step("ordinary links and code in the reply wrap as before", (ctx: TurnWorld) => {
  for (const [styled, plain] of wraps.get(ctx)!) expect(styled).toEqual(plain);
});

step("the agent's reply links to {string} in the workspace", async (ctx: TurnWorld, path: string) =>
  answer(ctx, `The totals are in [the file](${path}).`),
);

step("the user opens it", (ctx: TurnWorld) => clickText(ctx, ctx.toOpen ?? "the file"));

step("{string} opens in the file viewer as a table", async (ctx: TurnWorld, path: string) => {
  expect(viewer(ctx)).toMatchObject({ path });
  const screen = await snapshot(ctx);
  expect(screen).toMatch(/│Region +│Total +│/);
  expect(screen).toMatch(/│South +│30 +│/);
  expect(screen).not.toContain("Region,Total");
});
