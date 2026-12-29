// The scenarios of features/timeline/markdown.feature about how a reply's blocks are drawn on the
// terminal client: list numbers, folds, callouts, rules, plain code, and links that need telling apart.
import { expect } from "bun:test";
import { TextAttributes, type RGBA } from "@opentui/core";

import { setColourTheme, THEME } from "../../../src/theme.ts";
import { step } from "../../steps.ts";
import { cellAt, textAt } from "../design.ts";
import { chooseCommand } from "../threadUi.ts";
import { message, recorded, updateThread } from "../threadWorld.ts";
import { linesOf, setItem, type ShownLine } from "../turnWorld.ts";
import { pasteText, pressKey, settle as settleUi } from "../world.ts";
import { backToFront, onTheRight, replyRows } from "./reading-direction.steps.ts";
import {
  answer,
  codeLines,
  isColour,
  linksOf,
  reply,
  sentMessages,
  startWriting,
  write,
  type MarkdownWorld,
} from "./timeline-markdown.steps.ts";

interface DrawingWorld extends MarkdownWorld {
  /** Every paragraph the client laid out, one object each time it did. */
  laidOut?: Set<unknown>;
}

const partsOf = (line: ShownLine) => line.text.chunks;
const textOf = (line: ShownLine) =>
  partsOf(line)
    .map((part) => part.text)
    .join("");

/** Starts the client in one of its colour themes. */
function chooseTheme(ctx: DrawingWorld, id: "gruvbox" | "solarized") {
  ctx.cleanups.push(() => setColourTheme("terminal"));
  setColourTheme(id);
}

// --- list numbers ----------------------------------------------------------------------

step(
  "the user sends a message with the list items {string} and {string}",
  async (ctx: DrawingWorld, first: string, second: string) => {
    await answer(ctx, "1. first\n1. second\n1. third");
    await pasteText(ctx, `${first}\n${second}`);
    await pressKey(ctx, "Enter");
    await settleUi(ctx);
    const [, sent] = recorded(ctx, "sendReply").at(-1) as [string, string];
    expect(sent).toBe(`${first}\n${second}`);
    await updateThread(ctx, () => ({ messages: [message("sent", "user", sent, 90)] }));
  },
);

step("the sent message shows them numbered 3 and 5", (ctx: DrawingWorld) => {
  expect(sentMessages(ctx).at(-1).lines.map(textOf)).toEqual(["3. foo", "5. bar"]);
});

step(
  "an agent's reply with {string} on every item still reads 1, 2, 3",
  async (ctx: DrawingWorld, marker: string) => {
    expect(marker).toBe("1.");
    await answer(ctx, "1. first\n1. second\n1. third");
    expect(linesOf(reply(ctx)).slice(0, 3)).toEqual(["1. first", "2. second", "3. third"]);
  },
);

// --- a reply being written -------------------------------------------------------------

step("a reply streams 30 complete paragraphs one at a time", async (ctx: DrawingWorld) => {
  ctx.laidOut = new Set();
  await startWriting(ctx, "");
  for (let at = 1; at <= 30; at += 1) {
    await write(ctx, `Paragraph ${at} says **one** thing.\n\n`);
    const shown = reply(ctx).lines.filter((line) => textOf(line).startsWith("Paragraph"));
    expect(shown).toHaveLength(at);
    for (const line of shown) ctx.laidOut.add(line.text.chunks);
  }
});

step("the client renders the paragraphs 30 times in total", (ctx: DrawingWorld) => {
  expect(ctx.laidOut!.size).toBe(30);
});

// --- folds -----------------------------------------------------------------------------

const FOLDED = { summary: "ملخص التغييرات", contents: "أضفنا اختبارا جديدا" };

step(
  "the user expands a folded Arabic passage in a reply",
  // The terminal client draws every fold open, under its summary.
  (ctx: DrawingWorld) =>
    answer(
      ctx,
      `<details>\n<summary>${FOLDED.summary}</summary>\n\n${FOLDED.contents}\n\n</details>`,
    ),
);

step("both its summary and its contents read from right to left", async (ctx: DrawingWorld) => {
  const rows = await replyRows(ctx);
  for (const row of rows) onTheRight(row);
  expect(rows.map((row) => row.trim())).toEqual([
    `${backToFront(FOLDED.summary)} ▾`,
    backToFront(FOLDED.contents),
  ]);
});

// --- rules and plain code --------------------------------------------------------------

const luminance = (colour: RGBA) => {
  const [r, g, b] = colour
    .toInts()
    .slice(0, 3)
    .map((part) => part / 255)
    .map((part) => (part <= 0.04045 ? part / 12.92 : ((part + 0.055) / 1.055) ** 2.4)) as [
    number,
    number,
    number,
  ];
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
};
const contrast = (a: RGBA, b: RGBA) => {
  const [low, high] = [luminance(a), luminance(b)].sort((x, y) => x - y) as [number, number];
  return (high + 0.05) / (low + 0.05);
};

step("the user picked a dark theme", (ctx: DrawingWorld) => chooseTheme(ctx, "gruvbox"));

step("a reply or the composer holds a horizontal rule", async (ctx: DrawingWorld) => {
  await answer(ctx, "Above it.\n\n---\n\nBelow it.");
  await pasteText(ctx, "---");
});

step(
  "the rule is visible against the background without being selected",
  async (ctx: DrawingWorld) => {
    expect(ctx.app!.renderer.getSelection()).toBeNull();
    const above = await textAt(ctx, "Above it.");
    for (const { x, y, mark } of [
      { ...above, y: above.y + 2, mark: "─" },
      { ...(await textAt(ctx, "---")), mark: "-" },
    ]) {
      const { text, span } = await cellAt(ctx, x, y);
      expect(text).toBe(mark);
      expect(contrast(span.fg, THEME.bg)).toBeGreaterThanOrEqual(3);
    }
  },
);

step("the user's theme has a muted grey text colour", (ctx: DrawingWorld) => {
  chooseTheme(ctx, "solarized");
  const [r, g, b] = THEME.text.toInts();
  expect(Math.max(r, g, b) - Math.min(r, g, b)).toBeLessThan(20);
  expect(Math.max(r, g, b)).toBeLessThan(180);
});

step("the code block's text is the theme's grey text colour", async (ctx: DrawingWorld) => {
  const parts = codeLines(ctx).flatMap(partsOf);
  expect(parts.length).toBeGreaterThan(0);
  for (const part of parts) expect(isColour(part.fg, THEME.text)).toBe(true);
});

// --- callouts --------------------------------------------------------------------------

const BAR = "─".repeat(49);
const NOTE = `\`★ Insight ${BAR.slice(10)}\`\nTotals are kept per line.\n- Rounded once\n\`${BAR}\``;
const INSIGHT = `Done.\n\n${NOTE}\n\nThat is all.`;

step("the agent's reply has a note fenced as {string}", (ctx: DrawingWorld, title: string) => {
  expect(INSIGHT).toContain(title);
  return answer(ctx, INSIGHT);
});

step(
  "the note is shown as a callout titled {string}, without the fence lines",
  (ctx: DrawingWorld, title: string) => {
    const rows = linesOf(reply(ctx));
    const at = rows.findIndex((row) => row.includes(title));
    expect(rows.slice(at - 2, at + 5)).toEqual([
      "Done.",
      "",
      expect.stringMatching(new RegExp(`^│ \\S* ?${title}$`)),
      "│ Totals are kept per line.",
      "│ - Rounded once",
      "",
      "That is all.",
    ]);
    expect(rows.join("\n")).not.toMatch(/★|───/);
  },
);

step("the stored reply is unchanged", async (ctx: DrawingWorld) => {
  await chooseCommand(ctx, "Copy reply");
  expect(ctx.clipboard).toEqual([INSIGHT]);
});

step(
  "an insight inside a code block or a user's message stays as written",
  async (ctx: DrawingWorld) => {
    await setItem(ctx, "reply", { text: `\`\`\`\n${NOTE}\n\`\`\`` });
    expect(codeLines(ctx).map(textOf)).toEqual(NOTE.split("\n"));
    await updateThread(ctx, () => ({ messages: [message("sent", "user", NOTE, 90)] }));
    const shown = sentMessages(ctx).at(-1).lines.map(textOf).join("\n");
    expect(shown).toContain("★ Insight ───");
    expect(shown).not.toContain("│");
  },
);

// --- links -----------------------------------------------------------------------------

step(
  "an agent reply links to {string} and {string}",
  (ctx: DrawingWorld, first: string, second: string) =>
    answer(ctx, `See [[id].tsx](${first}) and [\\[id\\].tsx](${second}).`),
);

step(
  "each link keeps enough of its folder path to tell the two {string} files apart",
  (ctx: DrawingWorld, name: string) => {
    expect(linesOf(reply(ctx))[0]).toMatch(
      new RegExp(
        `^See \\S*\\s?web/routes/X and \\S*\\s?admin/routes/X\\.$`.replaceAll(
          "X",
          RegExp.escape(name),
        ),
      ),
    );
  },
);

const MARKS = ["،", "؛", "؟", "۔"];

step(
  "an assistant message contains a bare URL immediately followed by an Arabic comma, semicolon, question mark or full stop",
  (ctx: DrawingWorld) =>
    answer(
      ctx,
      MARKS.flatMap((mark, at) => [
        `Read https://example.com/a${at}${mark}`,
        `**Read https://example.com/b${at}${mark}** then stop.`,
      ]).join("\n\n"),
    ),
);

step("the message is rendered in the timeline", async (ctx: DrawingWorld) => {
  await settleUi(ctx);
});

step(
  "the link target stops before the Arabic punctuation and any surrounding bold formatting stays intact",
  (ctx: DrawingWorld) => {
    expect(linksOf(ctx).map((link) => link.url)).toEqual(
      MARKS.flatMap((_, at) => [`https://example.com/a${at}`, `https://example.com/b${at}`]),
    );
    const shown = reply(ctx).lines.filter((line) => textOf(line).includes("then stop"));
    expect(shown).toHaveLength(MARKS.length);
    for (const line of shown) {
      expect(textOf(line)).not.toContain("*");
      const bold = partsOf(line).filter((part) => (part.attributes ?? 0) & TextAttributes.BOLD);
      expect(bold.map((part) => part.text).join("")).toMatch(/^Read .*[،؛؟۔]$/u);
    }
  },
);
