// The scenarios of features/timeline/markdown.feature about what copying from a reply gives, on
// the terminal client: "⧉ Copy" and "Copy reply" copy its Markdown, dragging over it copies what
// is on the screen.
import { expect } from "bun:test";
import { TextAttributes } from "@opentui/core";

import { step } from "../../steps.ts";
import { textAt } from "../design.ts";
import { chooseCommand } from "../threadUi.ts";
import { clickText, message, recorded, updateThread } from "../threadWorld.ts";
import {
  addItem,
  itemsOf,
  linesOf,
  setItem,
  setThread,
  settleRun,
  startRun,
  type ShownLine,
} from "../turnWorld.ts";
import { pasteText, pressKey, settle as settleUi, snapshot } from "../world.ts";
import { composer } from "./composer.steps.ts";
import { openFold } from "./timeline-tool-calls.steps.ts";
import {
  answer,
  codeLines,
  linksOf,
  reply,
  sentMessages,
  type MarkdownWorld,
} from "./timeline-markdown.steps.ts";

interface CopyingWorld extends MarkdownWorld {
  /** The reply that was copied, as the agent wrote it. */
  source?: string;
  /** The reply's rows and links before it was read from its copy. */
  shownBefore?: { rows: string[]; links: ReturnType<typeof linksOf> };
}

/** Drags from the start of `from` to the end of `to`, both on the screen. */
async function dragOver(ctx: MarkdownWorld, from: string, to: string) {
  const start = await textAt(ctx, from);
  const end = await textAt(ctx, to);
  await ctx.app!.mockMouse.drag(start.x, start.y, end.x + to.length, end.y);
  await settleUi(ctx);
}

async function copyReply(ctx: CopyingWorld, text: string) {
  ctx.source = text;
  await answer(ctx, text);
  ctx.shownBefore = { rows: linesOf(reply(ctx)), links: linksOf(ctx) };
  await chooseCommand(ctx, "Copy reply");
  expect(ctx.clipboard).toHaveLength(1);
}

const copied = (ctx: MarkdownWorld) => ctx.clipboard!.at(-1)!;

/** Sends what the composer holds, and shows it as the thread's message. */
async function send(ctx: MarkdownWorld): Promise<ShownLine[]> {
  await pressKey(ctx, "Enter");
  await settleUi(ctx);
  const [, sent] = recorded(ctx, "sendReply").at(-1) as [string, string];
  await updateThread(ctx, () => ({ messages: [message("sent", "user", sent, 90)] }));
  return sentMessages(ctx).at(-1).lines;
}

// --- selecting with the mouse ----------------------------------------------------------

const COMMAND = "mise run mc --port 4021";
const AFTER = "Then pair the terminal with it.";

step("a reply holds a shell command in a code block between two sentences", (ctx: MarkdownWorld) =>
  answer(ctx, `Start the server first.\n\n\`\`\`sh\n${COMMAND}\n\`\`\`\n\n${AFTER}`),
);

step(
  "the user selects from the command into the next sentence and copies it",
  async (ctx: MarkdownWorld) => dragOver(ctx, COMMAND, AFTER),
);

step(
  "the clipboard holds the command and the sentence without code fences",
  async (ctx: MarkdownWorld) => {
    // Once, by letting go of the mouse: the drag was no click on the code block.
    expect(ctx.clipboard).toEqual([`${COMMAND}\n\n${AFTER}`]);
    expect(await snapshot(ctx)).toContain("Selection copied.");
  },
);

step(
  "the user copies items 2 and 3 of a reply through the following paragraph",
  async (ctx: MarkdownWorld) => {
    await answer(
      ctx,
      "1. Count the carts\n2. Round each total\n3. Store the rate\n\nThe tests cover all three.",
    );
    await dragOver(ctx, "2. Round", "cover all three.");
  },
);

step("pasting into the composer numbers the items 2 and 3", async (ctx: MarkdownWorld) => {
  await pasteText(ctx, copied(ctx));
  expect(composer(ctx).text).toBe(
    "2. Round each total\n3. Store the rate\n\nThe tests cover all three.",
  );
  expect(
    (await send(ctx)).map((line) => line.text.chunks.map((part) => part.text).join("")),
  ).toEqual(["2. Round each total", "3. Store the rate", "", "The tests cover all three."]);
});

// --- a Windows path outside the project ------------------------------------------------

const WINDOWS_ROOT = String.raw`C:\work\shop`;
const OUTSIDE = String.raw`D:\logs\checkout.log`;

step("the agent cites a Windows file outside the workspace", async (ctx: MarkdownWorld) => {
  await startRun(ctx, 30);
  await setThread(ctx, { worktreePath: WINDOWS_ROOT });
  for (const path of [String.raw`${WINDOWS_ROOT}\src\cart.ts`, OUTSIDE])
    await addItem(ctx, "file_change", { fileName: path });
  await addItem(ctx, "assistant_message", { id: "reply", text: `It failed at \`${OUTSIDE}:12\`` });
  await settleRun(ctx, "completed", 30);
});

step("the user copies its path from the timeline", async (ctx: MarkdownWorld) => {
  await dragOver(ctx, `${OUTSIDE}:12`, `${OUTSIDE}:12`);
});

step(
  "the displayed and copied paths retain the drive letter without a project prefix",
  async (ctx: MarkdownWorld) => {
    expect(ctx.clipboard).toEqual([`${OUTSIDE}:12`]);
    expect(linesOf(reply(ctx))[0]).toBe(`It failed at ${OUTSIDE}:12`);
    // The calls too: the project's own file is named from its root, the other one in full.
    await openFold(ctx);
    await clickText(ctx, "Changed 2 files");
    const calls = itemsOf(ctx, "work").flatMap(linesOf).join("\n");
    expect(calls).toContain("src/cart.ts");
    expect(calls).not.toContain(WINDOWS_ROOT);
    expect(calls).toContain(OUTSIDE);
    expect(calls).not.toContain(`/${OUTSIDE}`);
  },
);

// --- copying a reply's Markdown --------------------------------------------------------

step(
  "the user copies a link labelled {string} addressed to {string} with subject {string}",
  (ctx: CopyingWorld, label: string, address: string, subject: string) =>
    copyReply(ctx, `[${label}](mailto:${address}?subject=${subject})`),
);

step(
  /^pasting into the composer gives "(\[.+\))"$/,
  async (ctx: MarkdownWorld, markdown: string) => {
    await pasteText(ctx, copied(ctx));
    expect(composer(ctx).text).toBe(markdown);
  },
);

/** The text of the reply's code in its lines of prose. */
const inlineCode = (ctx: MarkdownWorld) =>
  reply(ctx)
    .lines.flatMap((line) => line.text.chunks)
    .map((part) => part.text)
    .filter((text) => text.includes("total"));

step(
  "the user copies inline code as Markdown with a space on each side of its text",
  async (ctx: CopyingWorld) => {
    // One space at each end is the Markdown's own; the second is the code's.
    await copyReply(ctx, "Join them with `  total  ` in between.");
    expect(inlineCode(ctx)).toEqual([" total "]);
  },
);

/** Shows the copy in the reply's place: it is all the thread has now. */
async function renderCopy(ctx: MarkdownWorld) {
  await setItem(ctx, "reply", { text: "Gone." });
  expect(linesOf(reply(ctx))).toContain("Gone.");
  await setItem(ctx, "reply", { text: copied(ctx) });
}

step(
  "rendering the copied Markdown keeps both spaces inside the code",
  async (ctx: CopyingWorld) => {
    await renderCopy(ctx);
    expect(inlineCode(ctx)).toEqual([" total "]);
    expect(await snapshot(ctx)).toContain("with  total  in between.");
  },
);

const LITERAL = "Write *total* and [label](address) as they are.";

step(
  "a reply shows literal asterisks around a word and literal link notation",
  async (ctx: MarkdownWorld) => {
    await answer(ctx, String.raw`Write \*total\* and \[label\](address) as they are.`);
    expect(linesOf(reply(ctx))[0]).toBe(LITERAL);
  },
);

step("the user copies that prose into the composer and sends it", async (ctx: MarkdownWorld) => {
  await clickText(ctx, "⧉ Copy");
  await pasteText(ctx, copied(ctx));
  await send(ctx);
});

step(
  "the new message shows the same punctuation without adding emphasis or links",
  async (ctx: MarkdownWorld) => {
    const [line] = sentMessages(ctx).at(-1).lines as ShownLine[];
    expect(line!.text.chunks.map((part) => part.text).join("")).toBe(LITERAL);
    for (const part of line!.text.chunks) {
      expect(part.link).toBeUndefined();
      expect((part.attributes ?? 0) & (TextAttributes.ITALIC | TextAttributes.BOLD)).toBe(0);
    }
  },
);

step(
  "the user copies an image whose source is {string} as Markdown",
  async (ctx: CopyingWorld, source: string) => {
    await copyReply(ctx, `![The totals](<${source}>)`);
  },
);

step("pasting the Markdown renders the same image", async (ctx: CopyingWorld) => {
  await renderCopy(ctx);
  expect(linesOf(reply(ctx))).toEqual(ctx.shownBefore!.rows);
  expect(linksOf(ctx)).toEqual(ctx.shownBefore!.links);
});

step("the user copies a complete warning from a reply", (ctx: CopyingWorld) =>
  copyReply(ctx, "> [!WARNING]\n> Prices are per region.\n> Round once."),
);

step(
  "the copied Markdown includes the quoted [!WARNING] marker and its body",
  async (ctx: CopyingWorld) => {
    expect(copied(ctx)).toBe("> [!WARNING]\n> Prices are per region.\n> Round once.");
    await renderCopy(ctx);
    expect(linesOf(reply(ctx))).toEqual(ctx.shownBefore!.rows);
    expect(linesOf(reply(ctx))[0]).toContain("Warning");
  },
);

const TASKS = [
  "- [x] Count the carts",
  "  - [x] By region",
  "  - [ ] By week",
  "    - [ ] And by day",
  "- [ ] Round each total",
  "",
  "  ```ts",
  "  round(total);",
  "  ```",
  "- [ ] Store the rate",
];

step(
  "a reply holds a task list with nested items and a code block under one item",
  (ctx: MarkdownWorld) => answer(ctx, TASKS.join("\n")),
);

step("the user selects the list and copies it", (ctx: MarkdownWorld) => clickText(ctx, "⧉ Copy"));

step("the copied Markdown nests each item under its parent", async (ctx: CopyingWorld) => {
  expect(
    copied(ctx)
      .split("\n")
      .filter((line) => line.trimStart().startsWith("- ")),
  ).toEqual(TASKS.filter((line) => line.trimStart().startsWith("- ")));
  const shown = linesOf(reply(ctx));
  await renderCopy(ctx);
  expect(linesOf(reply(ctx))).toEqual(shown);
});

step("the code block stays under its item", async (ctx: MarkdownWorld) => {
  expect(copied(ctx).split("\n").slice(4, 9)).toEqual(TASKS.slice(4, 9));
  expect(codeLines(ctx).map((line) => line.text.chunks.map((part) => part.text).join(""))).toEqual([
    "  round(total);",
  ]);
});
