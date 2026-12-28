// How a finished turn's work folds (src/turnFolds.ts) on the terminal client: progress
// notes, steers that split the work, replies cut short and subagents a later turn resumes
// (features/timeline/streaming.feature, runs-and-queue.feature).
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { snapshot } from "../world.ts";
import { clickText, plain, settle } from "../threadWorld.ts";
import {
  addCommand,
  addItem,
  currentRun,
  itemsOf,
  linesOf,
  setItem,
  settleRun,
  shownItems,
  startRun,
  type TurnWorld,
} from "../turnWorld.ts";

const ANSWER = "The cart now shows tax.";
const NOTES = ["Looking at the cart first.", "The total is next."];

/** The rows of the thread by their first line, a steer's by the message under its mark. */
export const reading = (ctx: TurnWorld): string[] =>
  shownItems(ctx)
    .filter(({ kind }) => kind === "message" || kind === "fold" || kind === "work")
    .map((item) => {
      const text = linesOf(item).map((row) => row.trim());
      return text.find((row) => row !== "" && row !== "Steered the active turn") ?? "";
    });

/** The `nth` steer into the running turn, as the MC records one the provider took. */
export async function steer(ctx: TurnWorld, nth: number, text: string): Promise<void> {
  const run = currentRun(ctx);
  const fixture = ctx.turns!;
  const opener = fixture.messages.find((message) => message.id === `message:${run}`)!;
  const id = `message:steer-${nth}`;
  await addItem(ctx, "user_message", {
    id: `steer-${nth}`,
    messageId: id,
    text,
    inputIntent: "steer",
  });
  const item = fixture.items.at(-1)!;
  fixture.messages.push({
    ...opener,
    id,
    text,
    createdAt: item.startedAt,
    updatedAt: item.startedAt,
  });
}

const answer = (ctx: TurnWorld) =>
  addItem(ctx, "assistant_message", { id: "answer", text: ANSWER });

step(
  "the agent wrote two progress notes between its tool calls and then answered",
  async (ctx: TurnWorld & { changedFiles?: string[] }) => {
    await startRun(ctx);
    for (const [index, text] of NOTES.entries()) {
      await addCommand(ctx, index + 1);
      await addItem(ctx, "assistant_message", { id: `note-${index}`, text });
    }
    await addCommand(ctx, 3);
    await answer(ctx);
    // "the turn completes" finishes through a checkpoint of the changed files.
    ctx.changedFiles = ["src/cart.ts"];
    // While it works every note is in view.
    const screen = await snapshot(ctx);
    for (const text of [...NOTES, ANSWER]) expect(screen).toContain(text);
  },
);

step("the progress notes fold with the tool calls", async (ctx: TurnWorld) => {
  const screen = await snapshot(ctx);
  for (const text of [...NOTES, "bun test cart-"]) expect(screen).not.toContain(text);
  const label = linesOf(itemsOf(ctx, "fold")[0]!)[0]!;
  await clickText(ctx, label.slice(2));
  // Opened, they read in the order they came.
  const opened = reading(ctx);
  const notes = NOTES.map((text) => opened.findIndex((row) => row.includes(text)));
  expect(notes[0]).toBeGreaterThan(0);
  expect(notes[1]).toBeGreaterThan(notes[0]!);
  await clickText(ctx, label.slice(2));
});

step("only the final answer stays visible", async (ctx: TurnWorld) => {
  expect(reading(ctx).slice(1)).toEqual([expect.stringMatching(/^▸ Worked for /), ANSWER]);
  expect(await snapshot(ctx)).toContain(ANSWER);
});

// --- steers -----------------------------------------------------------------------------

step(
  "the agent ran two tool calls, the user steered, and the agent ran three more and answered",
  async (ctx: TurnWorld) => {
    await startRun(ctx);
    await addCommand(ctx, 1);
    await addCommand(ctx, 2);
    await steer(ctx, 1, "Use the new rates");
    for (let n = 3; n <= 5; n += 1) await addCommand(ctx, n);
    await answer(ctx);
  },
);

/** The commands the fold in the `index`th place holds, read by opening it and closing it. */
async function commandsIn(ctx: TurnWorld, index: number): Promise<number[]> {
  const fold = itemsOf(ctx, "fold")[index]!;
  const label = linesOf(fold)[0]!.slice(2);
  await clickText(ctx, label);
  const works = itemsOf(ctx, "work");
  expect(works).toHaveLength(1);
  // Straight under its row.
  const all = shownItems(ctx).map(({ key }) => key);
  expect(all.indexOf(works[0]!.key)).toBe(all.indexOf(fold.key) + 1);
  const [group] = linesOf(works[0]!);
  await clickText(ctx, group!.replace(/^▸ /, ""));
  const screen = await snapshot(ctx);
  const commands = [...screen.matchAll(/bun test cart-(\d+)/g)].map((match) => Number(match[1]));
  await clickText(ctx, group!.replace(/^▸ /, ""));
  await clickText(ctx, label);
  return commands;
}

step(
  "the first two tool calls fold behind {string} above the steer",
  async (ctx: TurnWorld, label: string) => {
    const rows = reading(ctx);
    expect(rows[1]).toBe(`▸ ${label}`);
    expect(rows[2]).toContain("Use the new rates");
    expect(await commandsIn(ctx, 0)).toEqual([1, 2]);
  },
);

step(
  "the three later tool calls fold behind a {string} row below the steer",
  async (ctx: TurnWorld, label: string) => {
    expect(itemsOf(ctx, "fold")).toHaveLength(2);
    const rows = reading(ctx);
    // The steer came 300 ms into a turn of two minutes.
    expect(rows[3]).toBe(`▸ ${label} 2m`);
    expect(rows[4]).toBe(ANSWER);
    expect(await commandsIn(ctx, 1)).toEqual([3, 4, 5]);
  },
);

step(
  "a finished turn with two steers, each followed by its own {string} row",
  async (ctx: TurnWorld, label: string) => {
    await startRun(ctx);
    await addCommand(ctx, 1);
    await steer(ctx, 1, "Use the new rates");
    await addCommand(ctx, 2);
    await steer(ctx, 2, "Round per line");
    await addCommand(ctx, 3);
    await answer(ctx);
    await settleRun(ctx, "completed", 120);
    const rows = reading(ctx);
    expect(rows.slice(1)).toEqual([
      "▸ Worked for 2m",
      expect.stringContaining("Use the new rates"),
      expect.stringMatching(new RegExp(`^▸ ${label} `)),
      expect.stringContaining("Round per line"),
      expect.stringMatching(new RegExp(`^▸ ${label} `)),
      ANSWER,
    ]);
  },
);

step("the user opens the second steer's {string} row", async (ctx: TurnWorld, label: string) => {
  const row = linesOf(itemsOf(ctx, "fold")[2]!)[0]!;
  expect(row).toStartWith(`▸ ${label} `);
  await clickText(ctx, row.slice(2));
});

step("only the work done after the second steer is shown", async (ctx: TurnWorld) => {
  const screen = await snapshot(ctx);
  expect(screen).toContain("bun test cart-3");
  expect(screen).not.toContain("bun test cart-1");
  expect(screen).not.toContain("bun test cart-2");
  expect(itemsOf(ctx, "fold").map((item) => plain(item.lines[0]!.text)[0])).toEqual([
    "▸",
    "▸",
    "▾",
  ]);
});

// --- a reply the user steered over --------------------------------------------------------

const PARTIAL = "The cart now shows tax, and the total";
const COMMENTARY = "Looking at the cart first.";

step("the agent is writing its final reply", async (ctx: TurnWorld) => {
  await startRun(ctx);
  await addItem(ctx, "assistant_message", { id: "note", text: COMMENTARY });
  await addCommand(ctx, 1);
  await addItem(ctx, "assistant_message", {
    id: "reply",
    text: PARTIAL,
    status: "running",
    streaming: true,
  });
});

step("the user steers the run", async (ctx: TurnWorld) => {
  // The provider takes the steer into the running turn: the reply ends where it was.
  await setItem(ctx, "reply", { streaming: false, status: "completed" });
  await steer(ctx, 1, "Round per line");
  await addCommand(ctx, 2);
  await answer(ctx);
  await settleRun(ctx, "completed", 120);
});

step("the reply written so far stays shown", async (ctx: TurnWorld) => {
  expect(await snapshot(ctx)).toContain(PARTIAL);
  const rows = reading(ctx);
  expect(rows.slice(1)).toEqual([
    "▸ Worked for 2m",
    PARTIAL,
    expect.stringContaining("Round per line"),
    "▸ Continued for 2m",
    ANSWER,
  ]);
});

step("the agent's earlier commentary folds into the run's work", async (ctx: TurnWorld) => {
  expect(await snapshot(ctx)).not.toContain(COMMENTARY);
  await clickText(ctx, "Worked for 2m");
  expect(await snapshot(ctx)).toContain(COMMENTARY);
});

// --- a subagent resumed by a later turn -----------------------------------------------------

const SUBAGENT = {
  id: "subagent",
  subagentId: "task-1",
  origin: "provider_native",
  driver: "claudeAgent",
  providerInstanceId: "claudeAgent",
  childThreadId: null,
  title: "Tax tests",
  prompt: "write the tax tests",
};
const FIRST_ANSWER = "The tax tests are written.";
const SECOND_ANSWER = "The tax tests pass.";

step("the first turn started a subagent and answered", async (ctx: TurnWorld) => {
  await startRun(ctx, 600);
  await addItem(ctx, "subagent", { ...SUBAGENT, status: "completed", result: "written" });
  await addItem(ctx, "assistant_message", { id: "first-answer", text: FIRST_ANSWER });
  await settleRun(ctx, "completed", 60);
});

step("the second turn resumes that subagent and answers", async (ctx: TurnWorld) => {
  await startRun(ctx, 300);
  const [prompt] = ctx.turns!.messages.slice(-1);
  prompt!.text = "Now run them";
  await addCommand(ctx, 1);
  // The MC runs the first turn's item again (native_subagent.ex): it keeps its run and start.
  await setItem(ctx, "subagent", { status: "running", result: null, completedAt: null });
  // At work again, its card is in view, still in the turn that started it.
  const shown = shownItems(ctx).map((item) => linesOf(item).join(" "));
  const card = shown.findIndex((text) => text.includes("Tax tests"));
  expect(card).toBeGreaterThan(0);
  expect(card).toBeLessThan(shown.findIndex((text) => text.includes(FIRST_ANSWER)));
  await setItem(ctx, "subagent", { status: "completed", result: "green" });
  await addItem(ctx, "assistant_message", { id: "second-answer", text: SECOND_ANSWER });
  await settleRun(ctx, "completed", 90);
});

step(
  "the thread reads the first prompt, its {string} row and its answer",
  async (ctx: TurnWorld, label: string) => {
    expect(reading(ctx).slice(0, 3)).toEqual([
      expect.stringContaining("Add tax to the cart"),
      expect.stringMatching(new RegExp(`^▸ ${label}`)),
      FIRST_ANSWER,
    ]);
  },
);

step(
  "then the second prompt, its own {string} row and its answer",
  async (ctx: TurnWorld, label: string) => {
    expect(reading(ctx).slice(3)).toEqual([
      expect.stringContaining("Now run them"),
      expect.stringMatching(new RegExp(`^▸ ${label}`)),
      SECOND_ANSWER,
    ]);
  },
);

step("the subagent's card stays in the first turn's fold", async (ctx: TurnWorld) => {
  expect(await snapshot(ctx)).not.toContain("Tax tests");
  const [first] = itemsOf(ctx, "fold");
  await clickText(ctx, linesOf(first!)[0]!.slice(2));
  await settle();
  const rows = reading(ctx);
  expect(rows[2]).toContain("Tax tests");
  expect(rows[3]).toBe(FIRST_ANSWER);
});
