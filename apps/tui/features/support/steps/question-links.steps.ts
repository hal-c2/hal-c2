// features/timeline/approvals-and-questions.feature: links in the agent's question. They are
// drawn and opened by what draws a reply's (src/host/questionLines.ts).
import { expect } from "bun:test";

import { THEME } from "../../../src/theme.ts";
import { step } from "../../steps.ts";
import { cellAt, expectColour, rectOf, textAt } from "../design.ts";
import {
  clickText,
  hostState,
  latestTurn,
  message,
  questionRequest,
  recorded,
  updateThread,
  type ThreadWorld,
} from "../threadWorld.ts";
import { snapshot } from "../world.ts";

interface QuestionLinkWorld extends ThreadWorld {
  /** The words the link under test reads on screen (moving.steps.ts clicks them). */
  replyLink?: string;
  /** What is picked and highlighted before the press. */
  picked?: unknown;
}

const URL = "https://example.com/device";

const choices = (ctx: ThreadWorld) =>
  hostState(ctx, "userInput").options.map(
    ({ label, selected, highlighted }: Record<string, unknown>) => ({
      label,
      selected,
      highlighted,
    }),
  );

/** The agent asks `question` below a reply that says the same. */
async function ask(ctx: QuestionLinkWorld, question: string, reply = question) {
  await updateThread(ctx, () => ({
    session: { status: "running" } as never,
    latestTurn: latestTurn("turn-1", 0),
    messages: [message("m-1", "user", "Go on", 0), message("m-2", "assistant", reply, 1)],
    activities: [questionRequest("req-1", [{ id: "q1", question, options: ["Done", "Skip"] }], 2)],
  }));
  await snapshot(ctx);
  ctx.picked = choices(ctx);
}

const inCard = (ctx: ThreadWorld, y: number) => {
  const card = rectOf(ctx, "pendingUserInput");
  return y >= card.y && y < card.y + card.height;
};

step("the agent asks {string}", (ctx: QuestionLinkWorld, question: string) => ask(ctx, question));

/** Where `text` stands in the question's card. */
async function placeInCard(ctx: ThreadWorld, text: string) {
  const card = rectOf(ctx, "pendingUserInput");
  const rows = (await snapshot(ctx)).split("\n");
  const y = rows.findIndex((row, at) => inCard(ctx, at) && row.includes(text));
  if (y < 0) throw new Error(`"${text}" is not in the question's card\n${rows.join("\n")}`);
  const x = Bun.stringWidth(rows[y]!.slice(0, rows[y]!.indexOf(text)));
  expect(x).toBeGreaterThanOrEqual(card.x);
  return { x, y };
}

step("the user opens the link in the question", async (ctx: QuestionLinkWorld) => {
  const { x, y } = await placeInCard(ctx, URL);
  await ctx.app!.click(x + 3, y);
  await snapshot(ctx);
});

step("the link opens the way a link in chat does", async (ctx: QuestionLinkWorld) => {
  // The first on screen is the reply's: a web address is the terminal's to open (OSC 8).
  const chat = await textAt(ctx, URL);
  expect(inCard(ctx, chat.y)).toBe(false);
  const asked = await placeInCard(ctx, URL);
  for (const { x, y } of [chat, asked]) {
    expect(ctx.app!.renderer.getLinkAt(x, y)).toBe(URL);
    expect(ctx.app!.renderer.getLinkAt(x + URL.length - 1, y)).toBe(URL);
    // The space after it is no part of the link.
    expect(ctx.app!.renderer.getLinkAt(x + URL.length, y)).toBeFalsy();
  }
});

step("no option is picked", (ctx: QuestionLinkWorld) => {
  expect(choices(ctx)).toEqual(ctx.picked);
  expect(choices(ctx).some((option: { selected: boolean }) => option.selected)).toBe(false);
  expect(hostState(ctx, "userInput")).toMatchObject({ active: true, requestId: "req-1" });
  expect(recorded(ctx, "respondUserInput")).toEqual([]);
});

step("{string} is shown as inline code", async (ctx: QuestionLinkWorld, code: string) => {
  const { x, y } = await placeInCard(ctx, code);
  expectColour((await cellAt(ctx, x, y)).span.fg, THEME.warning);
  // Without the marks it was written in.
  expect((await snapshot(ctx)).split("\n")[y]).not.toContain("`");
});

step(
  "the agent asks a question that links {string} at line {int}",
  async (ctx: QuestionLinkWorld, path: string, line: number) => {
    ctx.replyLink = "the probe notes";
    await updateThread(ctx, () => ({}));
    ctx.fake!.override("readFile", async (_cwd: string, asked: string) => ({
      // The line the link names is the one that shows which file this is.
      contents: Array.from({ length: 60 }, (_, at) =>
        at === line - 1 ? `the text of ${asked}` : `line ${at + 1}`,
      ).join("\n"),
      truncated: false,
    }));
    await ask(
      ctx,
      `Do [the probe notes](${path}#L${line}) match what you saw?`,
      "I have a question.",
    );
    // The words beside the link open nothing.
    await clickText(ctx, "match what you saw");
    expect(hostState(ctx, "files").viewer).toBeNull();
  },
);
