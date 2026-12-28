// features/timeline/markdown.feature on the terminal client: how a reply's
// Markdown is drawn, copied and kept safe. Replies arrive as the MC's
// projection (turnWorld.ts).
import { expect, spyOn } from "bun:test";
import * as NodePath from "node:path";
import { getTreeSitterClient, TextAttributes, type RGBA } from "@opentui/core";

import { chipFile } from "../../../src/host/styledText.ts";
import { RUN_LINES, type TimelineRun } from "../../../src/host/timelineRuns.ts";
import { setColourTheme, THEME } from "../../../src/theme.ts";
import { step } from "../../steps.ts";
import {
  BROKEN_FLOWCHART,
  MERMAID_SOURCES,
  mermaidAsks,
  mermaidDrawing,
  mermaidFence,
  serveMermaid,
} from "../fakeMermaid.ts";
import { expectSource, type MermaidWorld } from "./mermaid.steps.ts";
import { cellAt, rectOf, textAt } from "../design.ts";
import {
  findObject,
  pressKey,
  resize,
  settle as settleUi,
  snapshot,
  type World,
} from "../world.ts";
import { findBar, findText, markedMatch, type FindWorld } from "../threadSearch.ts";
import { chooseCommand } from "../threadUi.ts";
import {
  clickText,
  hostState,
  message,
  plain,
  recorded,
  settle,
  updateThread,
} from "../threadWorld.ts";
import {
  addItem,
  linesOf,
  messageItem,
  setItem,
  settleRun,
  startRun,
  sync,
  turns,
  type ShownLine,
  type TurnWorld,
} from "../turnWorld.ts";

export interface MarkdownWorld extends TurnWorld, MermaidWorld {
  /** The text of the reply being written. */
  written?: string;
  /** The reply's entry and the texts it was drawn as, before it grew. */
  shownEntry?: ReturnType<typeof findObject>;
  shownRuns?: Array<[unknown, TimelineRun]>;
  /** The code block's lines before it was closed. */
  codeBefore?: string[];
  /** The code the agent has written so far, in the block it is still writing. */
  codeSoFar?: string[];
  /** Code tree-sitter was asked to read, from when the scenario first watched. */
  codeReads?: string[];
  /** How many readings may go through, and who waits for the next change. */
  reads?: { allowed: number; wake: Array<() => void> };
  /** The reads seen when the code block was first shown coloured. */
  readsWhenColoured?: number;
  /** A reply with code inside another block, and that code. */
  code?: { code: string; reply: string };
  /** What `$EDITOR` was run with, and the name of the file it was given. */
  edited?: Array<{ args: ReadonlyArray<string>; file: string }>;
}

const SOURCE =
  "const total = cart.lines.reduce((sum, line) => sum + line.price, 0);\nreturn roundToCent(total * (1 + rate));";
const TABLE = '| Region | Rate |\n|---|---:|\n| EU, north | 21% |\n| a\\|b | "q" |';

export async function answer(ctx: MarkdownWorld, text: string) {
  await startRun(ctx, 30);
  await addItem(ctx, "assistant_message", { id: "reply", text });
  await settleRun(ctx, "completed", 30);
}

export async function startWriting(ctx: MarkdownWorld, text: string) {
  ctx.written = text;
  await startRun(ctx, 30);
  await addItem(ctx, "assistant_message", {
    id: "reply",
    streaming: true,
    status: "running",
    text,
  });
}

export async function write(ctx: MarkdownWorld, more: string) {
  ctx.written += more;
  await setItem(ctx, "reply", { text: ctx.written });
}

export const reply = (ctx: MarkdownWorld) => messageItem(ctx, "reply");
const copyOf = (line: ShownLine) =>
  line.action === "timeline.copy" ? (line.payload as { text: string; key: string }) : null;
export const codeLines = (ctx: MarkdownWorld) =>
  reply(ctx).lines.filter((line) => copyOf(line) !== null);
const isBold = (part: { attributes?: number } | undefined) =>
  ((part?.attributes ?? 0) & TextAttributes.BOLD) !== 0;
/** The table's rows as drawn: the lines between its borders. */
const tableRows = (ctx: MarkdownWorld) =>
  linesOf(reply(ctx)).filter((line) => line.startsWith("│"));

// --- formatting ------------------------------------------------------------------------

step(
  "the agent answers with a heading, a list, a quote, a code block and a table",
  async (ctx: MarkdownWorld) => {
    await answer(
      ctx,
      `# Cart totals\n\n- Discounts first\n- Tax second\n\n> Old carts keep their totals.\n\n\`\`\`ts\n${SOURCE}\n\`\`\`\n\n${TABLE}`,
    );
  },
);

step("the heading and the list are shown as text", async (ctx: MarkdownWorld) => {
  const lines = reply(ctx).lines;
  const heading = lines.find((line) => plain(line.text) === "Cart totals")!;
  expect(heading.text.chunks.every(isBold)).toBe(true);
  expect(linesOf(reply(ctx))).toEqual(
    expect.arrayContaining(["Cart totals", "- Discounts first", "- Tax second"]),
  );
  const screen = await snapshot(ctx);
  expect(screen).toContain("Cart totals");
  expect(screen).toContain("- Tax second");
  expect(screen).not.toContain("# Cart totals");
});

step(
  "the quote, the code block and the table are each shown in their own form",
  async (ctx: MarkdownWorld) => {
    await settleUi(ctx);
    const lines = linesOf(reply(ctx));
    // The quote sits behind a bar.
    expect(lines).toContain("│ Old carts keep their totals.");
    // The code block is its source, in the code colour, without its fence.
    const code = codeLines(ctx);
    expect(code.map((line) => plain(line.text)).join("\n")).toBe(SOURCE);
    expect(copyOf(code[0]!)!.text).toBe(SOURCE);
    // Its lines open with keywords, in the keyword colour, once tree-sitter has read them.
    for (const line of code) expect(line.text.chunks[0]!.fg).toEqual(THEME.keyword);
    expect(lines.join("\n")).not.toContain("```");
    // The table is a box of its six cells.
    const boxed = lines.filter(
      (line) =>
        /^[┌├└│]/.test(line) && line !== lines[lines.indexOf("│ Old carts keep their totals.")],
    );
    expect(boxed[0]!.startsWith("┌")).toBe(true);
    const cells = boxed
      .filter((line) => line.startsWith("│"))
      .flatMap((line) => line.split("│").map((cell) => cell.trim()))
      .filter((cell) => cell !== "");
    expect(cells).toEqual(["Region", "Rate", "EU, north", "21%", "a|b", '"q"']);
    const screen = await snapshot(ctx);
    expect(screen).toContain("│ Old carts keep their totals.");
    expect(screen).toContain("return roundToCent(total * (1 + rate));");
    expect(screen).toContain("EU, north");
  },
);

// --- code blocks -----------------------------------------------------------------------

step("the agent's reply has a code block", async (ctx: MarkdownWorld) => {
  await answer(ctx, `Here it is:\n\n\`\`\`ts\n${SOURCE}\n\`\`\``);
});

// A click on the code copies the block.
step("the user copies the code block", async (ctx: MarkdownWorld) => {
  await clickText(ctx, "return roundToCent");
});

step("the code block's source is on the clipboard", (ctx: MarkdownWorld) => {
  expect(ctx.clipboard).toEqual([SOURCE]);
});

step("the code block shows it was copied", async (ctx: MarkdownWorld) => {
  const code = codeLines(ctx);
  expect(code).toHaveLength(2);
  for (const line of code) expect(line.text.chunks[0]!.fg).toEqual(THEME.success);
  expect(hostState(ctx, "status")).toEqual({ kind: "success", text: "Code block copied." });
  expect(await snapshot(ctx)).toContain("Code block copied.");
});

// Line wrap: a block with a line wider than the timeline wraps it, or with wrap off cuts it at
// the edge (the toggle on the block's first line names the state; the copy keeps the whole line).
const WORDS = Array.from({ length: 40 }, (_, index) => `word${String(index).padStart(2, "0")}`);
const LONG_LINE = `const words = [${WORDS.map((word) => `"${word}"`).join(", ")}];`;

/** The screen's rows that draw the long line: from its first word to its last. */
async function longLineRows(ctx: MarkdownWorld): Promise<string[]> {
  const rows = (await snapshot(ctx)).split("\n");
  const start = rows.findIndex((row) => row.includes("const words"));
  expect(start).toBeGreaterThan(-1);
  const end = rows.findLastIndex((row) => row.includes("word"));
  return rows.slice(start, end + 1).map((row) => row.trimEnd());
}

step("the agent's reply has a code block with a long line", async (ctx: MarkdownWorld) => {
  await answer(ctx, `Here it is:\n\n\`\`\`ts\n${LONG_LINE}\nreturn words;\n\`\`\``);
  // It starts wrapped, and says so.
  const rows = await longLineRows(ctx);
  expect(rows.length).toBeGreaterThan(1);
  expect(await snapshot(ctx)).toContain("Wrap: on");
});

step("the user turns line wrap off for the code block", async (ctx: MarkdownWorld) => {
  await clickText(ctx, "Wrap: on");
});

step("the long line scrolls sideways", async (ctx: MarkdownWorld) => {
  const screen = await snapshot(ctx);
  // The block says which state it is in.
  expect(screen).toContain("Wrap: off");
  expect(screen).not.toContain("Wrap: on");
  // The long line is one row cut at the edge, › saying there is more, the rest of the block under it.
  const [long, ...rest] = screen.split("\n").filter((row) => row.includes("const words"));
  expect(long).toContain("›");
  expect(long).not.toContain("word39");
  expect(rest).toEqual([]);
  expect(screen.split("\n").filter((row) => row.includes('"word')).length).toBe(1);
  expect(screen).toContain("return words;");
  // Panning right (Alt+→) slides the whole block until the end of the line shows.
  let panned = screen;
  for (let guard = 0; guard < 40 && !panned.includes('"word39"'); guard += 1) {
    await pressKey(ctx, "alt+right");
    await settleUi(ctx);
    panned = await snapshot(ctx);
  }
  const line = rowOf(panned, '"word39"');
  expect(line).toContain("‹");
  expect(line).toContain("];");
  expect(line).not.toContain("›");
  // Its start is off screen, and the block moved as one: its other line left with it.
  expect(panned).not.toContain("const words");
  expect(panned).not.toContain("return words;");
  // The mouse pans it too: the horizontal wheel back to the start, then right to the end.
  const wheel = async (direction: "up" | "down" | "left" | "right", shift = false) => {
    const rows = (await snapshot(ctx)).split("\n");
    const y = rows.findIndex((row) => row.includes("‹") || row.includes("›"));
    await ctx.app!.mockMouse.scroll(50, y, direction, { modifiers: { shift } });
    await settleUi(ctx);
  };
  for (let guard = 0; guard < 40 && (await snapshot(ctx)).includes("‹"); guard += 1)
    await wheel("left");
  const start = await snapshot(ctx);
  expect(start).toContain("const words");
  expect(start).not.toContain("‹");
  // A plain vertical wheel is the timeline's, not the block's.
  await wheel("down");
  expect(await snapshot(ctx)).toContain("const words");
  let wheeled = await snapshot(ctx);
  for (let guard = 0; guard < 40 && !wheeled.includes('"word39"'); guard += 1) {
    await wheel("right");
    wheeled = await snapshot(ctx);
  }
  const wheelLine = rowOf(wheeled, '"word39"');
  expect(wheelLine).toContain("‹");
  expect(wheelLine).not.toContain("›");
  expect(wheeled).not.toContain("const words");
  // Shift with the vertical wheel pans back.
  await wheel("up", true);
  expect(await snapshot(ctx)).toContain("›");
  // Cut on screen only: the code block still copies whole.
  const code = codeLines(ctx);
  expect(copyOf(code[0]!)!.text).toBe(`${LONG_LINE}\nreturn words;`);
});

const rowOf = (screen: string, text: string) =>
  screen.split("\n").find((row) => row.includes(text)) ?? "";

step("the user turns line wrap on for the code block", async (ctx: MarkdownWorld) => {
  await clickText(ctx, "Wrap: off");
});

step("the long line wraps", async (ctx: MarkdownWorld) => {
  const screen = await snapshot(ctx);
  expect(screen).toContain("Wrap: on");
  expect(screen).not.toContain("Wrap: off");
  // Every word of the line is drawn, over more than one row, and none is cut.
  const rows = await longLineRows(ctx);
  expect(rows.length).toBeGreaterThan(1);
  for (const word of WORDS) expect(rows.join(" ")).toContain(`"${word}"`);
  expect(rows.join("")).not.toContain("…");
  expect(screen).toContain("return words;");
});

// --- code colours (OpenTUI's tree-sitter, host/codeColours.ts) ------------------------

// Code in each language, opening with a keyword the language colours.
const SAMPLES: Record<string, string> = {
  ts: SOURCE,
  py: "def refund(order):\n    return order.total",
  exs: "defmodule Cart do\n  def total(cart), do: 0\nend",
  qml: "import QtQuick\n\nItem {\n  id: root\n}",
};

/**
 * Counts tree-sitter's readings. With `hold`, each waits until `release` lets one more
 * through, so a scenario can look at the screen while a reading is under way.
 */
function watchReads(ctx: MarkdownWorld, hold = false) {
  if (ctx.codeReads) return;
  const reads: string[] = (ctx.codeReads = []);
  const gate: NonNullable<MarkdownWorld["reads"]> = { allowed: hold ? 0 : Infinity, wake: [] };
  ctx.reads = gate;
  const client = getTreeSitterClient();
  const read = client.highlightOnce.bind(client);
  const spy = spyOn(client, "highlightOnce").mockImplementation(async (text, filetype) => {
    const turn = reads.push(text) - 1;
    for (const wake of gate.wake.splice(0)) wake();
    while (turn >= gate.allowed) await new Promise<void>((go) => gate.wake.push(go));
    return read(text, filetype);
  });
  ctx.cleanups.push(() => {
    release(ctx, Infinity);
    spy.mockRestore();
  });
}

/** Lets `count` more held readings through. */
function release(ctx: MarkdownWorld, count = 1) {
  ctx.reads!.allowed += count;
  for (const wake of ctx.reads!.wake.splice(0)) wake();
}

/** Resolves once tree-sitter has been asked for `count` readings in all. */
async function asked(ctx: MarkdownWorld, count: number) {
  while (ctx.codeReads!.length < count) {
    await new Promise<void>((go) => ctx.reads!.wake.push(go));
  }
}

export const isColour = (fg: unknown, colour: RGBA) => colour.equals(fg as RGBA | undefined);
/** Is the line all in one colour, code's or that of plain text, as code nothing has read? */
const plainCode = (line: ShownLine) =>
  [THEME.warning, THEME.text].some((colour) =>
    line.text.chunks.every((part) => isColour(part.fg, colour)),
  );
/** Does the line open with its keyword in the keyword colour? */
const keywordFirst = (line: ShownLine) => {
  const [first] = line.text.chunks;
  return /^\w+$/.test(first?.text ?? "") && isColour(first!.fg, THEME.keyword);
};

step(
  "the agent's reply has a code block whose fence reads {string}",
  async (ctx: MarkdownWorld, fence: string) => {
    watchReads(ctx);
    await answer(ctx, `Here it is:\n\n\`\`\`${fence}\n${SAMPLES[fence] ?? SOURCE}\n\`\`\``);
  },
);

step("the user reads the reply", async (ctx: World) => {
  await settleUi(ctx);
});

step(
  /^the code block is shown coloured as (TypeScript|Python|Elixir|QML)$/,
  async (ctx: MarkdownWorld) => {
    await settleUi(ctx);
    const code = codeLines(ctx);
    expect(code.length).toBeGreaterThan(0);
    expect(keywordFirst(code[0]!)).toBe(true);
    ctx.readsWhenColoured = ctx.codeReads!.length;
    expect(await snapshot(ctx)).toContain(plain(code.at(-1)!.text));
  },
);

step("the code block is shown as plain text", async (ctx: MarkdownWorld) => {
  const code = codeLines(ctx);
  expect(code.map((line) => plain(line.text)).join("\n")).toBe(SOURCE);
  expect(code.every(plainCode)).toBe(true);
});

const STREAMED = ["const a = 1;", "const b = 2;", "const c = 3;"];

step(
  "the agent is writing a code block whose fence reads {string}",
  async (ctx: MarkdownWorld, fence: string) => {
    watchReads(ctx, true);
    await startWriting(ctx, `Totals:\n\n\`\`\`${fence}\n${STREAMED.join("\n")}\n`);
  },
);

step("its first three lines are coloured", async (ctx: MarkdownWorld) => {
  await asked(ctx, 1);
  release(ctx);
  await settleUi(ctx);
  const code = codeLines(ctx);
  expect(code.map((line) => plain(line.text))).toEqual(STREAMED);
  expect(code.every(keywordFirst)).toBe(true);
});

step("the agent adds a fourth line", async (ctx: MarkdownWorld) => {
  await write(ctx, "const d = 4;");
  await snapshot(ctx);
});

step(
  "the first three lines stay coloured while the new line waits to be coloured",
  async (ctx: MarkdownWorld) => {
    // The line being written is not read until it is finished.
    expect(ctx.codeReads).toHaveLength(1);
    const code = codeLines(ctx);
    expect(code.map((line) => plain(line.text))).toEqual([...STREAMED, "const d = 4;"]);
    expect(code.slice(0, 3).every(keywordFirst)).toBe(true);
    expect(plainCode(code[3]!)).toBe(true);
    expect(await snapshot(ctx)).toContain("const d = 4;");
  },
);

step("the block does not flash back to plain text", async (ctx: MarkdownWorld) => {
  // The line is finished: while it is read (held back), the lines read before keep theirs.
  await write(ctx, "\n");
  await asked(ctx, 2);
  expect(ctx.codeReads!.at(-1)).toContain("const d = 4;");
  await snapshot(ctx);
  expect(codeLines(ctx).slice(0, 3).every(keywordFirst)).toBe(true);
  release(ctx);
  await settleUi(ctx);
  expect(codeLines(ctx).every(keywordFirst)).toBe(true);
  expect(ctx.codeReads).toHaveLength(2);
});

// The terminal client has no light or dark appearance of its own; its colour themes stand
// for them: the terminal's own palette (the default) as light, gruvbox as dark.
step("the appearance is Light", (ctx: MarkdownWorld) => {
  ctx.cleanups.push(() => setColourTheme("terminal"));
  setColourTheme("terminal");
});

step("the user switches the app from light to dark", async (ctx: MarkdownWorld) => {
  ctx.host!.dispatch("theme.set", { id: "gruvbox" });
  await settleUi(ctx);
});

step("the code block is coloured for the dark theme", async (ctx: MarkdownWorld) => {
  const code = codeLines(ctx);
  expect(THEME.keyword.intent).toBe("rgb");
  expect(keywordFirst(code[0]!)).toBe(true);
});

step("its code was not read again", (ctx: MarkdownWorld) => {
  expect(ctx.codeReads!.length).toBe(ctx.readsWhenColoured!);
});

// --- selecting -------------------------------------------------------------------------

step("the agent answers {string}", (ctx: MarkdownWorld, text: string) => answer(ctx, text));

async function doubleClick(ctx: MarkdownWorld, word: string) {
  const at = await textAt(ctx, word);
  await ctx.app!.mockMouse.doubleClick(at.x + 1, at.y);
  await settleUi(ctx);
}

/** The selected text, which the screen shows in other colours than the words beside it. */
async function expectSelected(ctx: MarkdownWorld, word: string, beside: string) {
  const { renderer } = ctx.app!;
  expect(renderer.getSelection()?.getSelectedText()).toBe(word);
  const colours = async (text: string) => {
    const at = await textAt(ctx, text);
    const { fg, bg, attributes } = (await cellAt(ctx, at.x, at.y)).span;
    return [...fg.toInts(), ...bg.toInts(), attributes];
  };
  expect(await colours(word)).not.toEqual(await colours(beside));
}

step("the user double-clicks {string} in the reply", async (ctx: MarkdownWorld, word: string) =>
  doubleClick(ctx, word),
);

step("only {string} is selected", (ctx: MarkdownWorld, word: string) =>
  expectSelected(ctx, word, "git"),
);

step(
  "a double-click on {string} still selects only that word",
  async (ctx: MarkdownWorld, word: string) => {
    await doubleClick(ctx, word);
    await expectSelected(ctx, word, "Run");
  },
);

// --- tables ----------------------------------------------------------------------------

step("the agent's reply has a table", async (ctx: MarkdownWorld) => {
  await answer(ctx, TABLE);
});

step(
  /^the user copies the table as (Markdown|CSV)$/,
  async (ctx: MarkdownWorld, format: string) => {
    await clickText(ctx, `⧉ ${format}`);
  },
);

const COPIED_TABLE: Record<string, string> = {
  Markdown: '| Region | Rate |\n| --- | ---: |\n| EU, north | 21% |\n| a\\|b | "q" |',
  CSV: 'Region,Rate\n"EU, north",21%\na|b,"""q"""',
};

step(
  /^the table is on the clipboard as (Markdown|CSV)$/,
  async (ctx: MarkdownWorld, format: string) => {
    expect(ctx.clipboard).toEqual([COPIED_TABLE[format]!]);
    expect(await snapshot(ctx)).toContain(`✓ Copied ${format}`);
  },
);

step("the agent's reply has a table with a long cell", async (ctx: MarkdownWorld) => {
  await answer(
    ctx,
    `| Region | Rounding |\n|---|---|\n| EU | ${"per line, then once more ".repeat(8)}|`,
  );
});

step("the long cell wraps", async (ctx: MarkdownWorld) => {
  // The header row, then the one body row on as many lines as its long cell takes.
  const body = tableRows(ctx).slice(1);
  const screen = await snapshot(ctx);
  const cells = body.map((line) => line.split("│")[2]!.trim());
  expect(body.length).toBeGreaterThan(1);
  // Nothing of the cell is lost: its lines read as the whole text.
  expect(cells.join(" ")).toBe("per line, then once more ".repeat(8).trim());
  expect(cells.filter((cell) => screen.includes(cell))).toHaveLength(body.length);
});

step("the table offers no way to collapse its cells", async (ctx: MarkdownWorld) => {
  // What the table offers is the row under it, and nothing on it folds the cells.
  const screen = await snapshot(ctx);
  const offered = screen.split("\n").find((row) => row.includes("⧉ Markdown"))!;
  expect(offered).toMatch(/│ +⧉ Markdown · ⧉ CSV +│/);
  expect(screen.toLowerCase()).not.toContain("collapse");
});

const PROSE_HEAD = ["Finding", "What the reviewer saw first", "What was done about it afterwards"];
const PROSE_CELLS = [
  "Rounding",
  "totals were rounded once per line and then once more for the whole cart, so cents went missing",
  "the cart is rounded once at the end and every stored total was worked out again from its lines",
];
const tableOf = (...rows: string[][]) =>
  [rows[0]!, rows[0]!.map(() => "---"), ...rows.slice(1)]
    .map((cells) => `| ${cells.join(" | ")} |`)
    .join("\n");
/** Column `at` of the drawn table's rows, a cell of the table to each entry, blank lines dropped. */
const column = (rows: string[], at: number) =>
  rows.map((row) => row.split("│")[at + 1]!.trim()).filter((text) => text !== "");

step(
  "the agent's reply has a table wider than the conversation, with long prose cells",
  async (ctx: MarkdownWorld) => {
    await answer(ctx, tableOf(PROSE_HEAD, PROSE_CELLS));
    expect(PROSE_CELLS.join("").length).toBeGreaterThan(rectOf(ctx, "conversationPane").width);
  },
);

step(
  "every column fits in the conversation's width, headings wrapping with the cells at word boundaries",
  async (ctx: MarkdownWorld) => {
    const pane = rectOf(ctx, "conversationPane");
    const screen = (await snapshot(ctx)).split("\n");
    const lines = linesOf(reply(ctx)).filter((line) => /^[┌│├└]/.test(line));
    const divider = lines.findIndex((line) => line.startsWith("├"));
    const head = lines.slice(1, divider);
    const body = lines.slice(divider + 1, -1);
    // The whole table is on screen inside the pane, its right edge too.
    for (const line of lines) {
      const row = screen.find((text) => text.includes(line));
      expect(row).toBeDefined();
      expect(row!.indexOf(line) + line.length).toBeLessThan(pane.x + pane.width);
    }
    expect(head.length).toBeGreaterThan(1);
    // No word is cut: each column's lines, joined by the spaces they broke at, are its text.
    for (const at of [0, 1, 2]) {
      expect(column(head, at).join(" ")).toBe(PROSE_HEAD[at]!);
      expect(column(body, at).join(" ")).toBe(PROSE_CELLS[at]!);
    }
    expect(screen.join("\n")).not.toContain("›");
    // Nor does the scrollbar cover its edge, or push the text aside, once the conversation is
    // long enough to scroll.
    const height = screen.length - 1;
    const left = rectOf(ctx, "timelineColumn").x;
    await resize(ctx, ctx.columns ?? 100, 20);
    await settleUi(ctx);
    expect(await snapshot(ctx)).toContain(lines.at(-1)!);
    expect(rectOf(ctx, "timelineColumn").x).toBe(left);
    await resize(ctx, ctx.columns ?? 100, height);
  },
);

step("only a word too long to break still needs scrolling sideways", async (ctx: MarkdownWorld) => {
  const word = `https://ci.example.com/${"run-".repeat(40)}end`;
  await setItem(ctx, "reply", { text: tableOf(PROSE_HEAD, [word, ...PROSE_CELLS.slice(1)]) });
  await settleUi(ctx);
  const first = await snapshot(ctx);
  expect(first).toContain("https://ci.example.com/run-");
  expect(first).not.toContain("run-end");
  expect(first).toContain("›");
  // The keys slide it on to the word's end and the columns after it.
  let panned = first;
  for (let guard = 0; guard < 60 && panned.includes("›"); guard += 1) {
    await pressKey(ctx, "alt+right");
    await settleUi(ctx);
    panned = await snapshot(ctx);
  }
  expect(panned).toContain("run-end");
  expect(panned).toContain("stored total");
  expect(panned).not.toContain("https://ci.example.com");
  // The wheel over it goes back to the start.
  for (let guard = 0; guard < 60 && (await snapshot(ctx)).includes("‹"); guard += 1) {
    const rows = (await snapshot(ctx)).split("\n");
    const y = rows.findIndex((row) => row.includes("‹"));
    await ctx.app!.mockMouse.scroll(50, y, "left");
    await settleUi(ctx);
  }
  expect(await snapshot(ctx)).toContain("https://ci.example.com/run-");
});

step(
  "the agent's reply has a table whose narrow column links {string}",
  async (ctx: MarkdownWorld, label: string) => {
    // Twelve columns: an equal share of the conversation is less than the label.
    const checks = Array.from({ length: 10 }, (_, at) => `${at + 1}`);
    await answer(
      ctx,
      tableOf(
        ["PR", ...checks, "Why"],
        [`[${label}](https://example.com/pull/9514)`, ...checks.map(() => "ok"), PROSE_CELLS[1]!],
      ),
    );
  },
);

step("{string} is shown on one line", async (ctx: MarkdownWorld, label: string) => {
  const rows = tableRows(ctx);
  expect(column(rows, 0)).toEqual(["PR", label]);
  const row = rows.find((line) => line.includes(label))!;
  expect((row.length - 13) / 12).toBeLessThan(label.length);
  expect(await snapshot(ctx)).toContain(label);
  const link = reply(ctx).lines.flatMap((line) => line.text.chunks);
  expect(link.filter((part) => part.link).map((part) => part.text)).toEqual([label]);
});

const LABELS = ["cart rounding totals kept per line", "every stored total worked out again"];

step(
  "an agent reply contains a Markdown table cell with a link whose label is inline code or bold text wider than the column",
  async (ctx: MarkdownWorld) => {
    const url = "https://example.com/rounding";
    const cells = [`[\`${LABELS[0]}\`](${url})`, `[**${LABELS[1]}**](${url})`, "next to it"];
    await answer(ctx, tableOf(["Code", "Bold", "Notes", "More"], [...cells, "and more"]));
  },
);

step("the reply is rendered", async (ctx: MarkdownWorld) => {
  await settleUi(ctx);
});

step(
  "the link label wraps inside its cell without overflowing into the neighbouring column",
  async (ctx: MarkdownWorld) => {
    const [head, ...body] = tableRows(ctx);
    const screen = await snapshot(ctx);
    const borders = (row: string) => [...row.matchAll(/│/g)].map((match) => match.index);
    for (const row of body) {
      expect(borders(row)).toEqual(borders(head!));
      expect(screen).toContain(row.trim());
    }
    LABELS.forEach((label, at) => {
      expect(column(body, at).length).toBeGreaterThan(1);
      expect(column(body, at).join(" ")).toBe(label);
    });
    expect(column(body, 2).join(" ")).toBe("next to it");
    // Every line of a label still opens the link.
    const linked = reply(ctx).lines.flatMap((line) => line.text.chunks.filter((part) => part.link));
    const words = linked
      .map((part) => part.text)
      .join(" ")
      .split(/\s+/);
    expect(words.sort()).toEqual(LABELS.join(" ").split(" ").sort());
  },
);

step(/^the agent's reply has a table cell "(.+)"$/, async (ctx: MarkdownWorld, cell: string) => {
  await answer(ctx, tableOf(["Fruit", "Tag"], [cell, "`a<br>b`"]));
});

step(
  "the cell shows {string} and {string} on separate lines",
  async (ctx: MarkdownWorld, first: string, second: string) => {
    const body = tableRows(ctx).slice(1);
    expect(column(body, 0)).toEqual([first, second]);
    // In code it is text, not a line break.
    expect(column(body, 1)).toEqual(["a<br>b"]);
    const screen = (await snapshot(ctx)).split("\n");
    const at = screen.findIndex((row) => row.includes(first));
    expect(screen[at]).not.toContain(second);
    expect(screen[at + 1]).toContain(second);
  },
);

step("the cell reads {string}", (ctx: MarkdownWorld, cell: string) => {
  expect(ctx.clipboard).toEqual([tableOf(["Fruit", "Tag"], [cell, "`a<br>b`"])]);
});

// --- untrusted text --------------------------------------------------------------------

const HTML = '<script>alert(1)</script> <b>bold?</b> <img src="https://example.com/x.png">';

step("the agent answers with HTML and an image", async (ctx: MarkdownWorld) => {
  await answer(ctx, `${HTML}\n\n![pic](https://example.com/y.png)`);
});

step("the HTML is shown as written", async (ctx: MarkdownWorld) => {
  expect(linesOf(reply(ctx))[0]).toBe(HTML);
  const screen = await snapshot(ctx);
  expect(screen).toContain("<script>alert(1)</script> <b>bold?</b>");
});

step(
  "the image is a link to its address and nothing is loaded from the web",
  async (ctx: MarkdownWorld) => {
    const chunks = reply(ctx).lines.flatMap((line) => line.text.chunks);
    const picture = chunks.find((part) => part.text === "pic");
    expect(picture?.link?.url).toBe("https://example.com/y.png");
    // No picture is drawn and nothing was fetched for one.
    expect(reply(ctx).lines.every((line) => !("image" in line) || line.image === null)).toBe(true);
    expect(recorded(ctx, "getAttachmentImage")).toEqual([]);
    expect(recorded(ctx, "getAttachmentUrl")).toEqual([]);
    expect(await snapshot(ctx)).not.toContain("![pic]");
  },
);

step("the agent answers with a link to {string}", async (ctx: MarkdownWorld, url: string) => {
  await answer(ctx, `Open [the pricing docs](${url}) now.`);
});

step("the link's text is shown and nothing can be opened", async (ctx: MarkdownWorld) => {
  const lines = reply(ctx).lines;
  // The reply's text, above its time-and-copy row.
  expect(linesOf(reply(ctx))[0]).toBe("Open the pricing docs now.");
  expect(lines.flatMap((line) => line.text.chunks).some((part) => part.link)).toBe(false);
  expect(await snapshot(ctx)).not.toContain("javascript:");
  const before = ctx.dispatched!.length;
  await clickText(ctx, "the pricing docs");
  expect(ctx.dispatched!.slice(before)).toEqual([]);
});

// --- a reply being written -------------------------------------------------------------

/** The texts the reply is drawn as, each with the run of its lines it was given. */
function drawnRuns(ctx: MarkdownWorld) {
  const runs = (object: ReturnType<typeof findObject>): Array<[unknown, TimelineRun]> =>
    object.children.flatMap((child) => {
      // A drawn text has a `run`; the column and its repeater hold them.
      const run = child.get("run") as TimelineRun | null | undefined;
      return run ? [[child, run] as [unknown, TimelineRun]] : runs(child as typeof object);
    });
  return runs(findObject(ctx, "timelineItem-reply"));
}

step("the agent is writing a reply of several paragraphs", async (ctx: MarkdownWorld) => {
  // Longer than the lines one text holds, so that some of it is finished being drawn.
  const rules = Array.from({ length: RUN_LINES }, (_, i) => `Rule ${i + 1} holds.`);
  await startWriting(
    ctx,
    [...rules, "Discounts apply first.", "Tax rounds to the cent.", "Totals"].join("\n\n"),
  );
  await snapshot(ctx);
  ctx.shownRuns = drawnRuns(ctx);
  // A paragraph is its line and the blank one after it; the last text is still being written.
  expect(ctx.shownRuns.map(([, run]) => run.lines.length === RUN_LINES)).toEqual([
    true,
    true,
    false,
  ]);
  ctx.shownEntry = findObject(ctx, "timelineItem-reply");
});

step("the reply grows by another paragraph", async (ctx: MarkdownWorld) => {
  await write(ctx, " are cached");
  await write(ctx, " until the cart changes.");
  await write(ctx, "\n\nVAT is rounded per line.");
});

step("the paragraphs already shown are not drawn again", async (ctx: MarkdownWorld) => {
  const screen = await snapshot(ctx);
  expect(screen).toContain("Discounts apply first.");
  expect(screen).toContain("Totals are cached until the cart changes.");
  expect(screen).toContain("VAT is rounded per line.");
  // The same message and the same texts in it. What came after the finished ones gave them
  // nothing to draw; only the text the reply ends in was set again.
  expect(findObject(ctx, "timelineItem-reply")).toBe(ctx.shownEntry!);
  const now = drawnRuns(ctx);
  expect(now.map(([text]) => text)).toEqual(ctx.shownRuns!.map(([text]) => text));
  const setAgain = now.map(([, run], index) => run !== ctx.shownRuns![index]![1]);
  expect(setAgain).toEqual([false, false, true]);
});

step("the agent is writing a code block", async (ctx: MarkdownWorld) => {
  ctx.codeSoFar = ["def refund(order):", "    return order.total"];
  await startWriting(ctx, `Checking the refund path:\n\n\`\`\`py\n${ctx.codeSoFar.join("\n")}`);
});

step("the code written so far is shown as a code block", async (ctx: MarkdownWorld) => {
  const code = codeLines(ctx);
  ctx.codeBefore = code.map((line) => plain(line.text));
  expect(ctx.codeBefore).toEqual(ctx.codeSoFar!);
  for (const line of code) expect(line.text.chunks[0]!.fg).toEqual(THEME.warning);
  const screen = await snapshot(ctx);
  expect(screen).toContain(ctx.codeSoFar![0]!);
  expect(screen).not.toContain("```");
  // Nothing is drawn from a block the agent is still writing.
  expect(ctx.fake!.settings.callsTo("mermaid.render")).toEqual([]);
});

step("the agent closes the code block", async (ctx: MarkdownWorld) => {
  await write(ctx, "\n```");
});

step("the same code block is shown, finished", async (ctx: MarkdownWorld) => {
  const code = codeLines(ctx);
  expect(code.map((line) => plain(line.text))).toEqual(ctx.codeBefore!);
  expect(linesOf(reply(ctx)).at(-1)).toBe("    return order.total");
  expect(await snapshot(ctx)).not.toContain("```");
});

// --- alerts ----------------------------------------------------------------------------

step("the agent answers with a {string} alert", async (ctx: MarkdownWorld, marker: string) => {
  await answer(ctx, `> [!${marker}]\n> Refunds reuse the old rate.`);
});

step("the quote is titled {string}", async (ctx: MarkdownWorld, title: string) => {
  const [head, body] = reply(ctx).lines;
  expect(plain(head!.text)).toBe(`│ ${title}`);
  expect(isBold(head!.text.chunks[1])).toBe(true);
  expect(plain(body!.text)).toBe("│ Refunds reuse the old rate.");
  const screen = await snapshot(ctx);
  expect(screen).toContain(`│ ${title}`);
  expect(screen).not.toContain("[!");
});

// --- the user's own message ------------------------------------------------------------

step("the user's message has two lines", async (ctx: MarkdownWorld) => {
  await startRun(ctx, 30);
  const fixture = await turns(ctx);
  fixture.messages.at(-1)!.text = "Thanks!\nWhat about refunds?";
  await sync(ctx);
  await settle();
});

step("the message is shown on two lines", async (ctx: MarkdownWorld) => {
  // The last message, above the time it was sent.
  const bubble = hostState(ctx, "timeline").items.findLast(
    (item: { kind: string }) => item.kind === "message",
  );
  expect(bubble).toMatchObject({ kind: "message", boxed: true });
  expect(linesOf(bubble)).toEqual(["Thanks!", "What about refunds?"]);
  const rows = (await snapshot(ctx)).split("\n");
  const first = rows.findIndex((row) => row.includes("Thanks!"));
  expect(first).toBeGreaterThan(-1);
  expect(rows[first + 1]).toContain("What about refunds?");
});

/** The user's messages as the timeline draws them. */
export const sentMessages = (ctx: MarkdownWorld) =>
  hostState(ctx, "timeline").items.filter(
    (item: { kind: string; boxed: boolean }) => item.kind === "message" && item.boxed,
  );

step(
  "both paths keep their literal tildes in the message and in thread search",
  async (ctx: MarkdownWorld & FindWorld) => {
    // The MC is sent the text as typed, and the thread then holds that message.
    const [, sent] = recorded(ctx, "sendReply")[0] as [string, string];
    await updateThread(ctx, () => ({ messages: [message("sent", "user", sent, 1)] }));
    const shown = sentMessages(ctx);
    expect(shown).toHaveLength(1);
    expect(linesOf(shown[0])).toEqual(["compare ~/one with ~/two"]);
    expect(await snapshot(ctx)).toContain("compare ~/one with ~/two");
    // Between the two tildes nothing is struck out.
    for (const { attributes = 0 } of shown[0].lines[0].text.chunks)
      expect(attributes & TextAttributes.STRIKETHROUGH).toBe(0);
    for (const [path, before] of [
      ["~/one", "compare "],
      ["~/two", "compare ~/one with "],
    ] as const) {
      await pressKey(ctx, "Ctrl+X");
      await pressKey(ctx, "/");
      await findText(ctx, path);
      expect(findBar(ctx)).toMatchObject({ count: "1/1", error: "" });
      expect(markedMatch(ctx)).toEqual({ text: path, before });
      await pressKey(ctx, "Escape");
    }
  },
);

// --- Mermaid diagrams (the MC draws them in characters: fakeMermaid.ts) ----------------

/** The reply's diagram is the one on screen; its lines are the reply's. */
const showsDiagram = (ctx: MarkdownWorld, source: string) => {
  ctx.diagram = { source, lines: async () => linesOf(reply(ctx)) };
};

step(
  /^the agent answers with a "mermaid" code block holding a flowchart( with an unclosed bracket)?$/,
  async (ctx: MarkdownWorld, broken?: string) => {
    serveMermaid(ctx);
    const source = broken ? BROKEN_FLOWCHART : MERMAID_SOURCES.flowchart!;
    await answer(ctx, `Here is the checkout:\n\n${mermaidFence(source)}`);
    await settleUi(ctx);
    showsDiagram(ctx, source);
  },
);

step("the user can switch to the diagram's source and copy it", async (ctx: MarkdownWorld) => {
  const source = ctx.diagram!.source;
  await clickText(ctx, "⇄ Source");
  await expectSource(ctx);
  expect(linesOf(reply(ctx))).toContain("◇ flowchart diagram · source");
  await clickText(ctx, source.split("\n")[1]!.trim());
  expect(ctx.clipboard).toEqual([source]);
  await clickText(ctx, "⇄ Drawing");
  expect(linesOf(reply(ctx))).toContain(mermaidDrawing(source)[1]!);
});

step("the diagram's source is shown as a code block", async (ctx: MarkdownWorld) => {
  await expectSource(ctx);
  const code = codeLines(ctx).filter((line) => copyOf(line)!.text === ctx.diagram!.source);
  const sourceLines = ctx.diagram!.source.split("\n");
  const shownSource = code.filter((line) => sourceLines.includes(plain(line.text)));
  expect(shownSource).toHaveLength(sourceLines.length);
  for (const line of shownSource) expect(line.text.chunks[0]!.fg).toEqual(THEME.warning);
});

step(
  "the agent is still writing a {string} code block",
  async (ctx: MarkdownWorld, info: string) => {
    serveMermaid(ctx);
    const source = MERMAID_SOURCES.flowchart!;
    ctx.codeSoFar = source.split("\n");
    await startWriting(ctx, `Here is the checkout:\n\n\`\`\`${info}\n${source}`);
    showsDiagram(ctx, source);
  },
);

// --- bare addresses, lists and tables under text (backlog hookup) ---------------------

/** The reply's link chunks: their shown text and where they point. */
/** The reply's links, one to a file with the path its chip opens. */
export const linksOf = (ctx: MarkdownWorld) =>
  reply(ctx)
    .lines.flatMap((line) => line.text.chunks)
    .flatMap((part) => {
      const url = part.link?.url ?? chipFile(part)?.path;
      return url === undefined ? [] : [{ text: part.text, url }];
    });

step("the agent answers with {string}", async (ctx: MarkdownWorld, text: string) => {
  await answer(ctx, text);
});

step("the reply reads {string}", async (ctx: MarkdownWorld, text: string) => {
  expect(linesOf(reply(ctx))[0]).toBe(text);
  expect(await snapshot(ctx)).toContain(text);
});

step("the agent's reply reads {string}", async (ctx: MarkdownWorld, text: string) => {
  await answer(ctx, text);
});

step("the reply shows {string}", async (ctx: MarkdownWorld, text: string) => {
  expect(linesOf(reply(ctx))[0]).toBe(text);
  expect(await snapshot(ctx)).toContain(text);
});

step(
  "the reply contains the bare address {string}",
  async (ctx: MarkdownWorld, address: string) => {
    await answer(ctx, `See ${address} for the rates.`);
  },
);

step(
  "the reply contains the bare address {string} followed by {string}",
  async (ctx: MarkdownWorld, address: string, punctuation: string) => {
    await answer(ctx, `See ${address}${punctuation} Then carry on.`);
  },
);

step("the link is {string} in full", async (ctx: MarkdownWorld, address: string) => {
  expect(linksOf(ctx)).toContainEqual({ text: address, url: address });
  expect(await snapshot(ctx)).toContain(address);
});

step("the link is {string}", (ctx: MarkdownWorld, address: string) => {
  expect(linksOf(ctx)).toContainEqual({ text: address, url: address });
});

step("{string} is shown after it", async (ctx: MarkdownWorld, punctuation: string) => {
  const line = reply(ctx).lines[0]!;
  const at = line.text.chunks.findIndex((part) => part.link);
  expect(at).toBeGreaterThan(-1);
  const after = line.text.chunks
    .slice(at + 1)
    .map((part) => part.text)
    .join("");
  expect(after.startsWith(punctuation)).toBe(true);
  expect(line.text.chunks[at]!.link!.url.endsWith(punctuation)).toBe(false);
});

step("the agent's reply contains {string}", async (ctx: MarkdownWorld, address: string) => {
  await answer(ctx, `Open ${address} in the browser.`);
});

step("{string} is shown as one link", async (ctx: MarkdownWorld, address: string) => {
  expect(linksOf(ctx)).toEqual([{ text: address, url: address }]);
  expect(await snapshot(ctx)).toContain(address);
});

// --- Windows paths as link and image destinations ---------------------------------------

/** The destinations the reply links, and the paths they must point at. */
interface WindowsPathWorld extends MarkdownWorld {
  expectedLinks?: Array<{ text: string; url: string }>;
}

const WINDOWS_IMAGE = String.raw`C:\Users\me\shot.png`;

step(
  String.raw`a message with an image destination like C:\Users\me\shot.png`,
  async (ctx: WindowsPathWorld) => {
    await answer(ctx, `The shot: ![shot](${WINDOWS_IMAGE}) and [the file](${WINDOWS_IMAGE}).`);
    ctx.expectedLinks = [
      { text: "shot", url: WINDOWS_IMAGE },
      { text: "the file", url: WINDOWS_IMAGE },
    ];
  },
);

step("it is shown", async (ctx: WindowsPathWorld) => {
  await settleUi(ctx);
});

step("the path is used as written, not read as escapes", (ctx: WindowsPathWorld) => {
  expect(linksOf(ctx)).toEqual(ctx.expectedLinks!);
});

// A destination with a space is written in angle brackets, as Markdown asks.
// Beside the path as written, the same path with its ampersand as a character
// reference, and one whose reference is itself escaped, so it decodes once.
step(
  "an assistant reply contains a Markdown link or image pointing to {string}",
  async (ctx: WindowsPathWorld, path: string) => {
    const referenced = path.replaceAll("&", "&amp;");
    const twice = path.replaceAll("&", "&amp;amp;");
    await answer(
      ctx,
      `See ![shot](<${path}>), [the shot](<${referenced}>) and [the name](<${twice}>).`,
    );
    ctx.expectedLinks = [
      { text: "shot", url: path },
      { text: "the shot", url: path },
      { text: "the name", url: path.replaceAll("&", "&amp;") },
    ];
  },
);

step("the Markdown destination is parsed", async (ctx: WindowsPathWorld) => {
  await settleUi(ctx);
});

step(
  "the Windows path separators are preserved intact while valid Markdown character references decode once",
  (ctx: WindowsPathWorld) => {
    expect(linksOf(ctx)).toEqual(ctx.expectedLinks!);
  },
);

step(
  "the agent answers with an ordered list numbered {int} to {int}",
  async (ctx: MarkdownWorld, from: number, to: number) => {
    const items = Array.from({ length: to - from + 1 }, (_, i) => `${from + i}. Item ${from + i}`);
    await answer(ctx, items.join("\n"));
  },
);

step(
  "every item shows its whole number, from {string} to {string}",
  async (ctx: MarkdownWorld, first: string, last: string) => {
    const from = Number.parseInt(first, 10);
    const to = Number.parseInt(last, 10);
    const lines = linesOf(reply(ctx)).filter((line) => /^\d+\. /.test(line));
    expect(lines).toHaveLength(to - from + 1);
    lines.forEach((line, i) => expect(line.startsWith(`${from + i}. `)).toBe(true));
    expect(await snapshot(ctx)).toContain(`${to}. Item ${to}`);
  },
);

const TABLE_UNDER_TEXT: Record<string, string> = {
  "at the top level": "Rates follow\n| Region | Rate |\n|---|---|\n| EU | 21% |",
  "inside a quote": "> Rates follow\n> | Region | Rate |\n> |---|---|\n> | EU | 21% |",
  "inside a list item": "- Rates follow\n  | Region | Rate |\n  |---|---|\n  | EU | 21% |",
};

step(
  /^the agent answers with a line of text and, on the next line with no blank line between, a table (.+)$/,
  async (ctx: MarkdownWorld, where: string) => {
    const text = TABLE_UNDER_TEXT[where];
    if (!text) throw new Error(`unknown place for a table under text: ${where}`);
    await answer(ctx, text);
  },
);

step("the table is shown as a table and not as a run-on paragraph", async (ctx: MarkdownWorld) => {
  const lines = linesOf(reply(ctx));
  // Boxed as a table (borders and cells), never the raw pipe rows. Inside a
  // quote the box sits behind the quote's bar.
  expect(lines.some((line) => line.startsWith("┌") || line.startsWith("│ ┌"))).toBe(true);
  expect(tableRows(ctx).length).toBeGreaterThan(0);
  expect(lines.join("\n")).not.toContain("| Region | Rate |");
  expect(await snapshot(ctx)).toContain("EU");
});

step(
  "the agent's reply has a line {string} with an image alone on the next line",
  async (ctx: MarkdownWorld, label: string) => {
    await answer(ctx, `${label}\n![palette](https://example.com/palette.png)`);
  },
);

step(
  "the image is shown below {string}, not beside it",
  async (ctx: MarkdownWorld, label: string) => {
    const lines = linesOf(reply(ctx));
    const at = lines.findIndex((line) => line === label);
    expect(at).toBeGreaterThan(-1);
    expect(lines[at + 1]).toBe("palette");
    expect(linksOf(ctx)).toContainEqual({
      text: "palette",
      url: "https://example.com/palette.png",
    });
    const rows = (await snapshot(ctx)).split("\n");
    const labelRow = rows.findIndex((row) => row.includes(label));
    expect(rows[labelRow + 1]).toContain("palette");
  },
);

step(
  "the agent's reply has a sentence with a badge image in the middle of it",
  async (ctx: MarkdownWorld) => {
    await answer(ctx, "Builds are ![passing](https://example.com/badge.svg) on main today.");
  },
);

step("the badge is shown inline within the sentence", async (ctx: MarkdownWorld) => {
  // The whole sentence is one drawn line, the badge's name inside it.
  expect(linesOf(reply(ctx))).toContain("Builds are passing on main today.");
  expect(linksOf(ctx)).toContainEqual({
    text: "passing",
    url: "https://example.com/badge.svg",
  });
  expect(await snapshot(ctx)).toContain("Builds are passing on main today.");
});

step("the diagram is drawn", async (ctx: MarkdownWorld) => {
  await settleUi(ctx);
  const { source } = ctx.diagram!;
  const lines = linesOf(reply(ctx));
  expect(lines).toContain("◇ flowchart diagram");
  for (const text of mermaidDrawing(source)) expect(lines).toContain(text);
  expect(mermaidAsks(ctx, source)).toBe(1);
});

// --- Codex file citations --------------------------------------------------------------

step(
  "the user copies a Codex citation for {string} as Markdown and opens the copied link",
  async (ctx: MarkdownWorld, path: string) => {
    const edited: NonNullable<MarkdownWorld["edited"]> = [];
    ctx.edited = edited;
    ctx.hostOptions = {
      env: { EDITOR: "vim" },
      runEditor: async ({ args }, file) => {
        edited.push({ args, file: NodePath.basename(file) });
      },
    };
    await turns(ctx);
    ctx.fake!.override("readFile", async () => ({ contents: "three carts\n", truncated: false }));
    // Codex writes the path as an attribute: its ampersand as a character reference.
    const attribute = path.replaceAll("&", "&amp;");
    await answer(
      ctx,
      `See :codex-file-citation{path="${attribute}" line_range_start="7" line_range_end="9"}.`,
    );
    expect(linesOf(reply(ctx))).toContain(`See ${path}.`);
    await chooseCommand(ctx, "Copy reply");
    expect(ctx.clipboard).toHaveLength(1);
    // The copy is read as Markdown again: it is all the thread has now.
    await setItem(ctx, "reply", { text: ctx.clipboard![0]! });
    expect(linesOf(reply(ctx))).toContain(`See ${path}.`);
    await chooseCommand(ctx, "Open a file reference in $EDITOR…");
    await pressKey(ctx, "Enter");
    await settleUi(ctx);
  },
);

step("it points to {string} with the original line number", (ctx: MarkdownWorld, path: string) => {
  const read = ctx.fake!.calls.find((call) => call.method === "readFile");
  expect(read!.args[1]).toBe(path);
  expect(ctx.edited).toEqual([{ args: ["+7"], file: path }]);
});

// --- reference links -------------------------------------------------------------------

const REFERENCED = "https://example.com/totals";

step("a reply defines a reference after a fold and an artifact", async (ctx: MarkdownWorld) => {
  await answer(
    ctx,
    [
      "Start with [the totals][totals].",
      "<details>\n<summary>Full log</summary>\n\nThe log cites [the same page][totals].\n\n</details>",
      '::artifact-template{artifact_kind="document" display_name="Cart report" skill_name="artifact-template-cart"}',
      `[totals]: ${REFERENCED} "Totals"`,
    ].join("\n\n"),
  );
});

step("the user expands the reply", async (ctx: MarkdownWorld) => {
  // The terminal client draws every fold open, so the whole reply is in sight already.
  const screen = await snapshot(ctx);
  expect(screen).toContain("Start with the totals.");
  expect(screen).toContain("The log cites the same page.");
});

step(
  "links before and inside the fold open the defined destination",
  async (ctx: MarkdownWorld) => {
    // The terminal opens a web link itself, from the address its text carries.
    expect(linksOf(ctx)).toEqual([
      { text: "the totals", url: REFERENCED },
      { text: "the same page", url: REFERENCED },
    ]);
  },
);

// --- code inside other blocks ------------------------------------------------------------

const MAIN = ["import sys", "x = 1  ", "", "", "def main():", "    return x"];
const inside = (margin: string, code: ReadonlyArray<string>) =>
  code.map((row) => (row === "" ? margin.trimEnd() : margin + row));
/** The code's lines, and the reply that holds them. */
const PLACES: Record<string, { code: string[]; reply: string[] }> = {
  "right under a numbered list item": {
    code: MAIN,
    reply: ["10. Add it:", ...inside("    ", ["```python", ...MAIN, "```"]), "11. Run it."],
  },
  "in a loose list item": {
    code: MAIN,
    reply: ["1. Add it:", "", ...inside("   ", ["```python", ...MAIN, "```"]), "", "2. Run it."],
  },
  "in a quote": {
    code: MAIN,
    reply: ["> Add it:", ...inside("> ", ["```python", ...MAIN, "```"]), "> and run it."],
  },
  "after a fence written inside it, in a longer fence": {
    code: ["```sh", "python app.py", "```", ...MAIN],
    reply: ["````python", "```sh", "python app.py", "```", ...MAIN, "````", "Run it."],
  },
};

step(
  /^a reply holds a Python code block with two blank lines before "def main\(\):", (.+)$/,
  async (ctx: MarkdownWorld, where: string) => {
    const { code, reply } = PLACES[where]!;
    ctx.code = { code: code.join("\n"), reply: reply.join("\n") };
    await answer(ctx, ctx.code.reply);
  },
);

// The terminal client copies a reply by its button, and the code in it by a click on it.
step("the user selects the reply and copies it", async (ctx: MarkdownWorld) => {
  await clickText(ctx, "⧉ Copy");
  await clickText(ctx, "def main():");
});

step(
  "the copied code keeps both blank lines and its trailing spaces",
  async (ctx: MarkdownWorld) => {
    expect(ctx.clipboard).toEqual([ctx.code!.reply, ctx.code!.code]);
    // What follows the code is no part of it.
    expect(codeLines(ctx)).toHaveLength(ctx.code!.code.split("\n").length);
    expect(await snapshot(ctx)).toMatch(/run it\./i);
  },
);
