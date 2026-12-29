// features/timeline/streaming.feature on the terminal client: reasoning, turn
// folds, stopped turns and long messages, over the MC's projection (turnWorld.ts).
import { expect } from "bun:test";
import * as DateTime from "effect/DateTime";

import { step } from "../../steps.ts";
import { advance, pressKey, snapshot } from "../world.ts";
import { project } from "../fakeClient.ts";
import { chooseCommand, palette, statusText } from "../threadUi.ts";
import { clickText, hostState, plain, recorded, settle } from "../threadWorld.ts";
import {
  addCommand,
  addItem,
  currentRun,
  itemsOf,
  lastOf,
  linesOf,
  messageItem,
  NOW_MS,
  setItem,
  settleRun,
  shownItems,
  startRun,
  sync,
  turns,
  type ShownLine,
  type TurnWorld,
} from "../turnWorld.ts";

interface StreamWorld extends TurnWorld {
  /** Seconds the scenario's run had been going when it was stopped. */
  ranFor?: number;
  /** The rows on screen before the step under test. */
  rowsBefore?: string[];
  /** The thread shows a turn's duration, which "it reads" reads. */
  durationShown?: boolean;
}

const ANSWER = "The cart now shows tax.";

// --- reasoning -------------------------------------------------------------------------

step("the agent is reasoning before it answers", async (ctx: StreamWorld) => {
  await startRun(ctx);
  await addItem(ctx, "reasoning", {
    id: "reasoning",
    streaming: true,
    status: "running",
    text: "The cart total needs",
  });
});

step("the reasoning is streaming", async (ctx: StreamWorld) => {
  // Streamed text redraws its row; the rows stay the ones they were.
  const before = shownItems(ctx).map((item) => item.key);
  await setItem(ctx, "reasoning", { text: "The cart total needs a tax line" });
  expect(shownItems(ctx).map((item) => item.key)).toEqual(before);
  expect(await snapshot(ctx)).toContain("The cart total needs a tax line");
});

step("the reasoning is finished", async (ctx: StreamWorld) => {
  await setItem(ctx, "reasoning", { streaming: false, status: "completed" });
});

step("the reasoning is labelled {string}", async (ctx: StreamWorld, label: string) => {
  const row = lastOf(ctx, "work").lines.at(-1)!;
  // icon, then the label.
  expect(row.text.chunks[1]!.text).toBe(label);
  expect(await snapshot(ctx)).toContain(`${row.text.chunks[0]!.text}${label}`);
});

// --- turn folds ------------------------------------------------------------------------

async function fourCallsAndAnswer(ctx: StreamWorld) {
  await startRun(ctx);
  for (let n = 1; n <= 4; n += 1) await addCommand(ctx, n);
  await addItem(ctx, "assistant_message", { id: "answer", text: ANSWER });
}

function foldRow(ctx: StreamWorld) {
  return plain(lastOf(ctx, "fold").lines[0]!.text);
}

async function expectFolded(ctx: StreamWorld, label: string) {
  expect(foldRow(ctx)).toBe(`▸ ${label}`);
  expect(itemsOf(ctx, "work")).toEqual([]);
  const screen = await snapshot(ctx);
  expect(screen).toContain(`▸ ${label}`);
  expect(screen).not.toContain("bun test cart-");
}

step("the agent ran four tool calls and then answered", fourCallsAndAnswer);

step(/^the turn completes after (\d+) minutes?$/, async (ctx: StreamWorld, minutes: string) => {
  await settleRun(ctx, "completed", Number(minutes) * 60);
});

step("the tool calls fold behind {string}", expectFolded);

// A steer that lands before any output: the MC records it as a user_message
// turn item with the steer intent, ahead of the turn's work.
step("the user steered before the agent produced any output", async (ctx: StreamWorld) => {
  await startRun(ctx);
  const run = currentRun(ctx);
  await addItem(ctx, "user_message", {
    id: "steer-1",
    messageId: `message:${run}`,
    text: "Add tax to the cart",
    inputIntent: "steer",
  });
  for (let n = 1; n <= 2; n += 1) await addCommand(ctx, n);
  await addItem(ctx, "assistant_message", { id: "answer", text: ANSWER });
  // "the turn completes" finishes through a checkpoint of the changed files.
  (ctx as { changedFiles?: string[] }).changedFiles = ["src/cart.ts"];
});

step("the turn's work folds behind one {string} row", async (ctx: StreamWorld, label: string) => {
  const folds = itemsOf(ctx, "fold");
  expect(folds).toHaveLength(1);
  expect(plain(folds[0]!.lines[0]!.text)).toContain(label);
  expect(itemsOf(ctx, "work")).toEqual([]);
  const screen = await snapshot(ctx);
  expect(screen).toContain(label);
  expect(screen).not.toContain("bun test cart-");
});

step("the answer stays visible", async (ctx: StreamWorld) => {
  expect(linesOf(messageItem(ctx, "answer"))).toContain(ANSWER);
  expect(await snapshot(ctx)).toContain(ANSWER);
});

step("a finished turn is folded behind {string}", async (ctx: StreamWorld, label: string) => {
  await fourCallsAndAnswer(ctx);
  await settleRun(ctx, "completed", 120);
  await expectFolded(ctx, label);
});

step("the user opens the folded work", async (ctx: StreamWorld) => {
  await clickText(ctx, foldRow(ctx).slice(2));
});

step("its tool calls are shown", async (ctx: StreamWorld) => {
  expect(foldRow(ctx).startsWith("▾ ")).toBe(true);
  // A finished turn's calls read as what they did.
  expect(linesOf(lastOf(ctx, "work"))).toEqual(["▸ Ran 4 commands"]);
  expect(await snapshot(ctx)).toContain("▸ Ran 4 commands");
});

step("the user closes it again", async (ctx: StreamWorld) => {
  await clickText(ctx, foldRow(ctx).slice(2));
});

step("the tool calls fold away", async (ctx: StreamWorld) => {
  expect(foldRow(ctx).startsWith("▸ ")).toBe(true);
  expect(itemsOf(ctx, "work")).toEqual([]);
  expect(await snapshot(ctx)).not.toContain("bun test cart-");
});

// --- stopped turns ---------------------------------------------------------------------

step(
  "the user interrupted a turn after {int} seconds",
  async (ctx: StreamWorld, seconds: number) => {
    ctx.ranFor = seconds;
    await startRun(ctx, seconds);
    await addCommand(ctx, 1, "interrupted");
  },
);

step("the user interrupted a turn before it did any work", async (ctx: StreamWorld) => {
  ctx.ranFor = 0;
  await startRun(ctx, 0, "starting");
  await addItem(ctx, "run_interrupt_result", { message: "Interrupted by the user" });
});

// Nobody asked for the stop, so the MC records its result alone, in the provider's words if any.
step(
  /^the provider stopped a turn by itself after (\d+) seconds, (?:giving no reason|saying "([^"]*)")$/,
  async (ctx: StreamWorld, seconds: string, reason?: string) => {
    ctx.ranFor = Number(seconds);
    await startRun(ctx, ctx.ranFor);
    await addCommand(ctx, 1);
    await addItem(ctx, "run_interrupt_result", { message: reason ?? "Stopped by the provider" });
  },
);

// The user stops the turn here, with the key the prompt gives it.
step("the user interrupted the running turn a moment ago", async (ctx: StreamWorld) => {
  ctx.ranFor = 5;
  await startRun(ctx, 5);
  await addCommand(ctx, 1);
  await addCommand(ctx, 2, "running");
  await pressKey(ctx, "Esc");
  await settle();
  expect(recorded(ctx, "interrupt")).toEqual([["t1"]]);
});

step("the turn settles", async (ctx: StreamWorld) => {
  await settleRun(ctx, "interrupted", ctx.ranFor ?? 0);
});

step("its work folds behind {string}", async (ctx: StreamWorld, label: string) => {
  expect(foldRow(ctx)).toBe(`▸ ${label}`);
  expect(await snapshot(ctx)).toContain(`▸ ${label}`);
});

step("its work stays expanded so the user can see where it stopped", async (ctx: StreamWorld) => {
  expect(foldRow(ctx)).toBe("▾ You stopped after 5s");
  // Its calls are open too, the stopped one among them.
  const group = linesOf(lastOf(ctx, "work"));
  expect(group[0]!.startsWith("▾ Ran 2 commands")).toBe(true);
  const stopped = group.find((line) => line.includes("bun test cart-2"));
  expect(stopped).toContain("Stopped");
  const screen = await snapshot(ctx);
  expect(screen).toContain("▾ You stopped after 5s");
  expect(screen).toContain("bun test cart-2");
});

// --- long messages ---------------------------------------------------------------------

const LONG_MESSAGE = Array.from({ length: 30 }, (_, index) => `Requirement ${index + 1}`).join(
  "\n",
);

step("a message longer than the preview length", async (ctx: StreamWorld) => {
  await startRun(ctx);
  const fixture = await turns(ctx);
  fixture.messages[fixture.messages.length - 1]!.text = LONG_MESSAGE;
  await sync(ctx);
  const screen = await snapshot(ctx);
  expect(screen).toContain("Requirement 1 ");
  expect(screen).not.toContain("Requirement 30");
});

step("the user shows the full message", async (ctx: StreamWorld) => {
  await clickText(ctx, "Show full");
});

step("the whole message is shown", async (ctx: StreamWorld) => {
  const lines = linesOf(lastOf(ctx, "message"));
  for (let line = 1; line <= 30; line += 1) expect(lines).toContain(`Requirement ${line}`);
  const screen = await snapshot(ctx);
  expect(screen).toContain("Requirement 30");
  expect(screen).toContain("⌃ Show less");
});

step("the user shows less", async (ctx: StreamWorld) => {
  await clickText(ctx, "Show less");
});

step("the message returns to its preview", async (ctx: StreamWorld) => {
  const lines = linesOf(lastOf(ctx, "message"));
  expect(lines).not.toContain("Requirement 30");
  const screen = await snapshot(ctx);
  expect(screen).toContain("Requirement 1 ");
  expect(screen).toContain("⌄ Show full");
  expect(screen).not.toContain("Requirement 30");
});

// --- copying a reply -------------------------------------------------------------------

const REPLY = "Tax is **8%** on the subtotal.\n\n- applied per line\n- rounded once";

step("the agent has answered", async (ctx: StreamWorld) => {
  await startRun(ctx, 30);
  await addItem(ctx, "assistant_message", { id: "answer", text: REPLY });
  await settleRun(ctx, "completed", 30);
});

step("the user copies the reply", async (ctx: StreamWorld) => {
  await chooseCommand(ctx, "Copy reply");
});

step("the reply's markdown is on the clipboard", async (ctx: StreamWorld) => {
  expect(ctx.clipboard).toEqual([REPLY]);
  expect(hostState(ctx, "status")).toEqual({ kind: "success", text: "Reply copied." });
});

/** The reply a thread link sits in: the label is the title the link had when it was written. */
let linkedReply = "";

step("a reply links to thread {string}", async (ctx: StreamWorld, id: string) => {
  linkedReply = `Continue in [Old name](hal-c2://thread/local/${id}) when you are ready.`;
  await startRun(ctx, 30);
  await addItem(ctx, "assistant_message", { id: "answer", text: linkedReply });
  await settleRun(ctx, "completed", 30);
});

step(
  "the copied text links {string} by its id, not by a baked title",
  async (ctx: StreamWorld, id: string) => {
    expect(ctx.clipboard).toHaveLength(1);
    const copied = ctx.clipboard![0]!;
    // Every thread link in the text names the thread by its id alone.
    const links = [...copied.matchAll(/\]\((hal-c2:\/\/[^)\s]*)\)/g)].map((m) => m[1]);
    expect(links).toEqual([`hal-c2://thread/local/${id}`]);
    expect(copied).toBe(linkedReply);
  },
);

step("the agent reasoned in Markdown", async (ctx: StreamWorld) => {
  await startRun(ctx);
  await addItem(ctx, "reasoning", {
    id: "reasoning",
    streaming: false,
    status: "completed",
    text: "## **Checking** the `cart` total\n\n![a chart](chart.png)",
  });
});

// --- the working timer -----------------------------------------------------------------

/** The working row as the host publishes it, and as it is on screen. */
export async function workingRow(ctx: StreamWorld): Promise<string> {
  const working = hostState(ctx, "timeline").working;
  expect(working).not.toBeNull();
  const text = plain(working.text);
  expect(await snapshot(ctx)).toContain(text);
  return text;
}

step("the agent has been working for {int} seconds", async (ctx: StreamWorld, seconds: number) => {
  await startRun(ctx, seconds);
  await addCommand(ctx, 1, "running");
});

step("the thread says the agent is working", async (ctx: StreamWorld) => {
  expect(await workingRow(ctx)).toMatch(/^● Working for \d+s$/);
});

// The row's own timer moves it a second on: no stream update is needed.
step("the elapsed time keeps counting", async (ctx: StreamWorld) => {
  const before = await workingRow(ctx);
  const { refreshInMs } = hostState(ctx, "timeline").working;
  expect(refreshInMs).toBeGreaterThan(0);
  expect(refreshInMs).toBeLessThanOrEqual(1000);
  ctx.nowMs! += 1000;
  await advance(ctx, refreshInMs);
  await settle();
  const seconds = (text: string) => Number(/(\d+)s$/.exec(text)![1]);
  expect(seconds(await workingRow(ctx))).toBe(seconds(before) + 1);
});

step(
  "the user sent a message and the agent's session is still starting",
  async (ctx: StreamWorld) => {
    await startRun(ctx, 7, "starting");
  },
);

step("the agent has not yet begun the turn", async (ctx: StreamWorld) => {
  const fixture = await turns(ctx);
  expect(fixture.runs.at(-1)!.startedAt).toBeNull();
});

step("the elapsed time counts from when the message was sent", async (ctx: StreamWorld) => {
  expect(await workingRow(ctx)).toBe("● Working for 7s");
});

step("it does not disappear and come back when the agent begins", async (ctx: StreamWorld) => {
  const fixture = await turns(ctx);
  const run = fixture.runs.at(-1)!;
  // The agent began at the pinned clock and two seconds have passed; from now on
  // it counts from when the agent began (deriveActiveWorkStartedAt).
  run.status = "running";
  run.startedAt = DateTime.makeUnsafe(new Date(NOW_MS));
  ctx.nowMs = NOW_MS + 2000;
  await sync(ctx);
  expect(await workingRow(ctx)).toBe("● Working for 2s");
});

// --- durations -------------------------------------------------------------------------

const UNIT_MS: Record<string, number> = {
  millisecond: 1,
  second: 1000,
  minute: 60_000,
  hour: 3_600_000,
};

/** "1 hour 5 seconds" in milliseconds. */
function durationMs(text: string): number {
  let total = 0;
  for (const [, amount, unit] of text.matchAll(/([\d.]+) (millisecond|second|minute|hour)s?/g)) {
    total += Number(amount) * UNIT_MS[unit!]!;
  }
  return total;
}

// A finished turn folds behind how long it took: the duration the thread shows.
step(/^the thread shows a duration of (.+)$/, async (ctx: StreamWorld, duration: string) => {
  await startRun(ctx);
  await addCommand(ctx, 1);
  await addItem(ctx, "assistant_message", { id: "answer", text: ANSWER });
  await settleRun(ctx, "completed", durationMs(duration) / 1000);
  ctx.durationShown = true;
});

// The turn that has worked this long has finished: a running one counts whole seconds, and
// the time it leaves on the fold is the one a duration is written for.
step(
  /^a turn has been working for ([\d.]+) seconds$/,
  async (ctx: StreamWorld, seconds: string) => {
    await startRun(ctx);
    await addCommand(ctx, 1);
    await addItem(ctx, "assistant_message", { id: "answer", text: ANSWER });
    await settleRun(ctx, "completed", Number(seconds));
    ctx.durationShown = true;
  },
);

step(
  /^its elapsed time reads "([^"]*)", not "([^"]*)"$/,
  async (ctx: StreamWorld, shown: string, not: string) => {
    expect(foldRow(ctx)).not.toContain(not);
    await expectFolded(ctx, `Worked for ${shown}`);
  },
);

// "it reads" after a duration is the fold's (timeline-tool-calls.steps.ts reads a group's otherwise).
export const readsDuration = (ctx: StreamWorld, shown: string) =>
  expectFolded(ctx, `Worked for ${shown}`);

// --- when a message the user sent is shortened -----------------------------------------

const SENT: Record<string, string> = {
  "600 characters on one line": "a".repeat(600),
  "601 characters on one line": "a".repeat(601),
  "8 short lines": Array.from({ length: 8 }, (_, n) => `line ${n + 1}`).join("\n"),
  "9 short lines": Array.from({ length: 9 }, (_, n) => `line ${n + 1}`).join("\n"),
  "only spaces and blank lines": Array.from({ length: 12 }, () => "   ").join("\n"),
};

step(/^the user sent a message of (.+)$/, async (ctx: StreamWorld, kind: string) => {
  const text = SENT[kind];
  if (text === undefined) throw new Error(`no message of ${kind}`);
  await startRun(ctx);
  const fixture = await turns(ctx);
  fixture.messages[fixture.messages.length - 1]!.text = text;
});

// A 200-character message as the user reads it; its reference is shown by a
// short label while what it points at is long.
step(
  /^the user sent a 200 character message holding (.+)$/,
  async (ctx: StreamWorld, reference: string) => {
    const held = reference.startsWith("a quote")
      ? "[the earlier reply](hal-c2-context://v1/quote/q1)"
      : `[the rates page](https://example.com/${"a".repeat(680)})`;
    const label = /\[([^\]]*)\]/.exec(held)![1]!;
    const before = "See ";
    const after = " for details";
    const pad = 200 - before.length - label.length - after.length;
    const text = `${before}${held}${after}${" and the rest of the note".repeat(Math.ceil(pad / 25)).slice(0, pad)}`;
    await startRun(ctx);
    const fixture = await turns(ctx);
    fixture.messages[fixture.messages.length - 1]!.text = text;
  },
);

step("the user looks at it in the conversation", async (ctx: StreamWorld) => {
  await sync(ctx);
});

step(/^it is (shown in full|shortened)$/, async (ctx: StreamWorld, shown: string) => {
  const sent = lastOf(ctx, "message");
  const screen = await snapshot(ctx);
  if (shown === "shortened") {
    expect(sent.clip).not.toBeNull();
    expect(linesOf(sent).at(-1)).toBe("⌄ Show full message");
    // The bubble stays as narrow as its text, so the toggle may wrap.
    expect(screen).toContain("⌄ Show");
  } else {
    expect(sent.clip).toBeNull();
    expect(linesOf(sent).join("\n")).not.toContain("Show full message");
    expect(screen).not.toContain("Show full message");
  }
});

// --- running a reply's shell command -----------------------------------------------------

const SHELL_BLOCKS: Record<string, { readonly fence: string; readonly streaming?: boolean }> = {
  "a single-line shell command": { fence: "```bash\nbun test\n```" },
  "a shell command still streaming": { fence: "```bash\nbun test\n```", streaming: true },
  "a shell command that spans several lines": { fence: "```bash\ncd web\nbun test\n```" },
  "an empty shell block": { fence: "```bash\n\n```" },
  "a shell command ending in a backslash": { fence: "```bash\nbun test \\\n```" },
  "a Python snippet": { fence: "```python\nprint('tax')\n```" },
};

const SCRIPTS = [
  { id: "test", name: "Test", command: "bun test", icon: "test", runOnWorktreeCreate: false },
  { id: "lint", name: "Lint", command: "bun run lint", icon: "lint", runOnWorktreeCreate: false },
];

step(/^the agent's reply has (.+) in a code block$/, async (ctx: StreamWorld, kind: string) => {
  const block = SHELL_BLOCKS[kind];
  if (!block) throw new Error(`no code block for ${kind}`);
  await turns(ctx);
  const current = ctx.fake!.latestShell();
  ctx.fake!.emitShell({
    ...current,
    projects: current.projects.map((entry) => ({ ...entry, scripts: SCRIPTS })),
  } as never);
  await settle();
  // The user last ran Lint, so the palette offers it first.
  ctx.host!.dispatch("script.run", { id: "lint" });
  await settle();
  ctx.fake!.calls.length = 0;
  ctx.fake!.terminals.clear();
  await startRun(ctx);
  const id = await addItem(ctx, "assistant_message", {
    id: "answer",
    text: `Run the tests:\n\n${block.fence}`,
    streaming: block.streaming === true,
  });
  if (!block.streaming) {
    await settleRun(ctx, "completed", 5);
    return;
  }
  await setItem(ctx, id, { streaming: true });
});

step("the user runs the command from its code block", async (ctx: StreamWorld) => {
  await clickText(ctx, "▶ Run");
  await settle();
});

step(
  "the command runs in the thread's terminal in the thread's folder",
  async (ctx: StreamWorld) => {
    const opened = ctx.fake!.calls.find((call) => call.method === "terminalOpen");
    expect(opened).toBeDefined();
    const input = opened!.args[0] as { threadId: string; cwd: string; worktreePath: string | null };
    expect(input.threadId).toBe(ctx.thread!.id);
    expect(input.cwd).toBe(ctx.thread!.worktreePath ?? project.workspaceRoot);
    const writes = [...ctx.fake!.terminals.values()].flatMap((terminal) => terminal.writes);
    expect(writes).toEqual(["bun test\r"]);
  },
);

step("the project's selected script is not changed", async (ctx: StreamWorld) => {
  await pressKey(ctx, "Ctrl+K");
  const titles = palette(ctx).commands.map((command) => command.title);
  expect(titles).toContain("Run Lint");
  expect(titles).not.toContain("Run Chat code block");
  await pressKey(ctx, "Escape");
});

step("the code block offers no run action", async (ctx: StreamWorld) => {
  const answer = messageItem(ctx, "answer");
  expect(answer.lines.some((line) => line.right && plain(line.right.text) === "▶ Run")).toBe(false);
  expect(await snapshot(ctx)).not.toContain("▶ Run");
});

// --- message times and actions ---------------------------------------------------------

const COPY = "⧉ Copy";

/** Whether a message's item ends with its time-and-copy row. */
function showsMeta(ctx: StreamWorld, id: string): boolean {
  return messageItem(ctx, id).lines.some((line) => {
    const parts = (line as { parts?: ReadonlyArray<{ text: ShownLine["text"] }> | null }).parts;
    return parts?.some((part) => plain(part.text) === COPY) ?? false;
  });
}

step("the agent commented, ran a tool call and then answered", async (ctx: StreamWorld) => {
  await startRun(ctx);
  await addItem(ctx, "assistant_message", { id: "comment", text: "Looking at the cart." });
  await addCommand(ctx, 1);
  await addItem(ctx, "assistant_message", { id: "answer", text: ANSWER });
});

step("neither message shows its time and actions while the agent works", (ctx: StreamWorld) => {
  expect(showsMeta(ctx, "comment")).toBe(false);
  expect(showsMeta(ctx, "answer")).toBe(false);
});

step("only the answer shows its time and actions", async (ctx: StreamWorld) => {
  expect(showsMeta(ctx, "comment")).toBe(false);
  expect(showsMeta(ctx, "answer")).toBe(true);
  const screen = await snapshot(ctx);
  expect(screen.split(COPY).length - 1).toBe(1);
});

step("this device's {string} is set to {string}", async (ctx: StreamWorld, _key, format) => {
  await turns(ctx);
  ctx.host!.dispatch("timestampFormat.set", { format });
  await settle();
});

const SENT_ON: Record<string, (now: Date) => Date> = {
  today: (now) => now,
  yesterday: (now) => new Date(now.getFullYear(), now.getMonth(), now.getDate() - 1),
  "on September 20": (now) => new Date(now.getFullYear(), 8, 20),
  "on December 30, 2025": () => new Date(2025, 11, 30),
};

step(
  /^the user sent a message (today|yesterday|on September 20|on December 30, 2025) at 9:05 in the morning$/,
  async (ctx: StreamWorld, when: string) => {
    const day = SENT_ON[when]!(new Date(NOW_MS));
    const sentMs = new Date(day.getFullYear(), day.getMonth(), day.getDate(), 9, 5).getTime();
    await startRun(ctx, 0, "running", sentMs);
    await settleRun(ctx, "completed", 30);
  },
);

const stampOf = (ctx: StreamWorld) => {
  const item = shownItems(ctx).find((entry) => entry.key === `stamp:message:${currentRun(ctx)}`);
  if (!item) throw new Error("the user's message shows no time");
  return item;
};

step("the message is stamped {string}", async (ctx: StreamWorld, stamp: string) => {
  expect(linesOf(stampOf(ctx))).toEqual([stamp]);
  expect(await snapshot(ctx)).toContain(stamp);
});

step("its full time reads {string}", async (ctx: StreamWorld, full: string) => {
  await clickText(ctx, linesOf(stampOf(ctx))[0]!);
  expect(statusText(ctx)).toBe(full);
});

// --- the model that answered -----------------------------------------------------------

step(
  "the agent answered a turn picked as {string} that ran on {string}",
  async (ctx: StreamWorld, picked: string, ran: string) => {
    await startRun(ctx, 30);
    const run = (await turns(ctx)).runs.at(-1)!;
    run.modelSelection = { instanceId: "claude", model: picked };
    run.appliedModel = ran;
    await addItem(ctx, "assistant_message", { id: "answer", text: ANSWER });
    await settleRun(ctx, "completed", 30);
  },
);

/** The parts of the answer's time-and-copy row, as plain text. */
function metaParts(ctx: StreamWorld): string[] {
  const meta = messageItem(ctx, "answer").lines.find((line) => {
    const parts = (line as { parts?: ReadonlyArray<{ text: ShownLine["text"] }> | null }).parts;
    return parts?.some((part) => plain(part.text) === COPY) ?? false;
  }) as { parts: ReadonlyArray<{ text: ShownLine["text"] }> } | undefined;
  expect(meta).toBeDefined();
  return meta!.parts.map((part) => plain(part.text));
}

step("the reply says {string} answered it", (ctx: StreamWorld, model: string) => {
  expect(metaParts(ctx).slice(0, 3)).toEqual([COPY, " · ", model]);
});

step("the reply names no model that answered it", (ctx: StreamWorld) => {
  expect(metaParts(ctx)).toHaveLength(3);
});
