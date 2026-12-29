// features/timeline/approvals-and-questions.feature: what an answered question leaves in the
// timeline. The MC keeps the answer on the question's own item; one given after its turn ended
// also starts a run, whose message is the question and the answer (HalC2.Orchestration
// `answer_with_message`).
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { clickText, recorded, settle, timelineText } from "../threadWorld.ts";
import { chooseCommand } from "../threadUi.ts";
import {
  addCommand,
  addItem,
  itemsOf,
  lastOf,
  linesOf,
  messageItem,
  setItem,
  settleRun,
  shownItems,
  startRun,
  sync,
  turns,
  type ShownItem,
  type TurnWorld,
} from "../turnWorld.ts";
import { pressKey, resize, snapshot, typeText } from "../world.ts";

const REQUEST = "request-asked";
const ITEM = "item-asked";
const QUESTION = "Which approach should we use?";
const ANSWER = "Incremental migration";
const WORDS = "\u001b[2J";

/** The agent asks `question`, with its options, in the run the scenario is in. */
async function ask(ctx: TurnWorld, question: string, labels: string[], byMessage = false) {
  (await turns(ctx)).requests.push({
    id: REQUEST,
    kind: "user_input",
    status: "pending",
    responseCapability: { type: byMessage ? "message" : "live" },
  });
  await addItem(ctx, "user_input_request", {
    id: ITEM,
    requestId: REQUEST,
    ...(byMessage ? { responseMode: "message" } : {}),
    status: "waiting",
    questions: [
      {
        id: "q1",
        header: "Choice",
        question,
        options: labels.map((label) => ({ label, description: label })),
      },
    ],
  });
}

/** The MC takes `answer`: the request is resolved and its item keeps what was said. */
async function answered(ctx: TurnWorld, answer: string) {
  Object.assign(ctx.turns!.requests.at(-1)!, { status: "resolved" });
  await setItem(ctx, ITEM, {
    status: "completed",
    questionAnswer: { requestId: REQUEST, answers: { q1: answer } },
  });
}

/** The row of the answered question, which is the only thing in it. */
function questionRow(ctx: TurnWorld, question: string): ShownItem {
  const found = shownItems(ctx).filter((item) =>
    linesOf(item).some((row) => row.includes(question)),
  );
  expect(found.map(linesOf), `the rows with "${question}"`).toHaveLength(1);
  return found[0]!;
}

step(
  "the agent asked {string} and the user answered {string}",
  async (ctx: TurnWorld, question: string, answer: string) => {
    await startRun(ctx, 30);
    // Words from an agent: what would clear the screen is not drawn.
    await ask(ctx, `${WORDS}${question}`, [answer, "Big bang"]);
    await answered(ctx, `${answer}${WORDS}`);
  },
);

step("the timeline shows the exchange collapsed", async (ctx: TurnWorld) => {
  await settle();
  expect(linesOf(questionRow(ctx, QUESTION))).toHaveLength(1);
});

step(
  "the row reads {string} and shows {string} beside it",
  async (ctx: TurnWorld, question: string, answer: string) => {
    const [row] = linesOf(questionRow(ctx, question));
    expect(row).toMatch(new RegExp(`^\\S+ ${question.replace("?", "\\?")}  ${answer}$`));
    expect((await snapshot(ctx)).split("\n").some((line) => line.includes(row!))).toBe(true);
    expect(timelineText(ctx)).not.toContain("Input requested");
    // Beside a question wider than the row, the answer still shows.
    await resize(ctx, 48, 40);
    const [narrow] = linesOf(questionRow(ctx, "Which app"));
    expect(narrow).toContain(`…  ${ANSWER}`);
    await resize(ctx, 100, 40);
  },
);

step("expanding the row still shows the full question and answer", async (ctx: TurnWorld) => {
  const long = `${QUESTION} ${"The tables are large and the site must stay up. ".repeat(4)}`.trim();
  const said = `${ANSWER}, ${"one table at a time, the busiest one last, ".repeat(4)}`.trim();
  await setItem(ctx, ITEM, {
    questions: [{ id: "q1", header: "Choice", question: long, options: [] }],
    questionAnswer: { requestId: REQUEST, answers: { q1: said } },
  });
  const whole = () =>
    linesOf(questionRow(ctx, "The tables")).slice(1).join(" ").replace(/\s+/g, " ");
  const isOpen = () => {
    expect(whole()).toContain(long);
    expect(whole()).toContain(said);
  };
  await clickText(ctx, "Which approach");
  isOpen();
  await clickText(ctx, "Which approach");
  expect(linesOf(questionRow(ctx, "Which approach"))).toHaveLength(1);
  // The same from the keyboard: the conversation's rows are listed in the palette.
  await chooseCommand(ctx, "Conversation actions…");
  await typeText(ctx, "Which approach");
  await pressKey(ctx, "Enter");
  await settle();
  isOpen();
});

// --- after its turn ------------------------------------------------------------------

step(
  "the agent asked the user a question during a turn and the user answered",
  async (ctx: TurnWorld) => {
    await startRun(ctx, 30);
    await addCommand(ctx, 1);
    await addCommand(ctx, 2);
    await ask(ctx, QUESTION, [ANSWER, "Big bang"]);
    await answered(ctx, ANSWER);
    await addCommand(ctx, 3);
    await addCommand(ctx, 4);
    // While the turn runs, too, the question is no part of the calls around it.
    const rows = itemsOf(ctx, "work").map(linesOf);
    expect(rows.map((lines) => lines.join().includes(QUESTION))).toEqual([false, true, false]);
    await addItem(ctx, "assistant_message", { text: "Migrated the first table." });
  },
);

step(
  "the question and its answer are shown outside the turn's folded work",
  async (ctx: TurnWorld) => {
    const kinds = shownItems(ctx).map((item) => item.kind);
    expect(kinds.filter((kind) => kind === "fold")).toHaveLength(1);
    expect(linesOf(questionRow(ctx, QUESTION))).toEqual([
      expect.stringContaining(`${QUESTION}  ${ANSWER}`),
    ]);
    const screen = await snapshot(ctx);
    expect(screen).toContain(QUESTION);
    expect(screen).not.toContain("bun test cart-1");
  },
);

step("they are not merged into a summary of commands and tools", async (ctx: TurnWorld) => {
  // Opened, the turn's work is its four calls: the question stands beside them, once.
  await clickText(ctx, "Worked for");
  const shown = shownItems(ctx).flatMap(linesOf);
  expect(shown.filter((row) => row.includes("commands"))).toEqual([
    expect.stringMatching(/4 commands/),
  ]);
  expect(shown.filter((row) => row.includes(QUESTION))).toHaveLength(1);
  expect(linesOf(questionRow(ctx, QUESTION))).toHaveLength(1);
});

step("the agent asked {string} and its turn ended", async (ctx: TurnWorld, question: string) => {
  await startRun(ctx, 60);
  await ask(ctx, question, ["Green", "Red"], true);
  await settleRun(ctx, "completed", 30);
  // The MC resolves the question and starts a run on the answer, as `answer_with_message` does.
  ctx.respond!.respondUserInput = async (_thread, _request, answers) => {
    const said = Object.values(answers).flat().join(", ");
    Object.assign(ctx.turns!.requests.at(-1)!, { status: "resolved" });
    const item = ctx.turns!.items.find(({ id }) => id === ITEM)!;
    item.questionAnswer = { requestId: REQUEST, answers };
    const run = await startRun(ctx, 5);
    const message = ctx.turns!.messages.find(({ id }) => id === `message:${run}`)!;
    Object.assign(message, { text: `${question}\n${said}`, creationSource: "server" });
    await sync(ctx);
  };
});

step(
  "a new run shows the answer {string} as its message",
  async (ctx: TurnWorld, answer: string) => {
    expect(recorded(ctx, "respondUserInput")).toEqual([["t1", REQUEST, { q1: answer }]]);
    const message = messageItem(ctx, "message:run-2");
    expect(message.align).toBe(messageItem(ctx, "message:run-1").align);
    expect(linesOf(message).map((row) => row.trim())).toContain(answer);
    expect(await snapshot(ctx)).toContain(answer);
  },
);

step("the agent's reply follows it", async (ctx: TurnWorld) => {
  const reply = await addItem(ctx, "assistant_message", { text: "Painted it blue." });
  await settleRun(ctx, "completed", 4);
  const keys = shownItems(ctx).map((item) => item.key);
  expect(keys.indexOf(reply)).toBeGreaterThan(keys.indexOf("message:run-2"));
  expect(lastOf(ctx, "message").key).toBe(reply);
});
