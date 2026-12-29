// providers/claude.feature, what Claude has running as the terminal shows it: a command that
// prints, one it left running, a monitor, a wakeup it scheduled, a background subagent and a
// workflow's member. The fake MC sends what claude_work_steps.exs and claude_rest_steps.exs
// find on the MC's streams.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { listedRow, openWorking } from "../threadUi.ts";
import { clickText, hostState, recorded, settle } from "../threadWorld.ts";
import {
  addCommand,
  addItem,
  lastOf,
  itemsOf,
  linesOf,
  NOW_MS,
  setItem,
  setThread,
  settleRun,
  startRun,
  time,
  type TurnWorld,
} from "../turnWorld.ts";
import { advance, pressKey, snapshot, typeText } from "../world.ts";
import {
  addClaudeSubagent,
  cardOf,
  memberThread,
  openMember,
  ownThread,
  setSubagent,
  shownLines,
  startWorkflow,
  type StateWorld,
  subagentEnds,
} from "./subagent-states.steps.ts";
import {
  idleRun,
  leaveRunning,
  lookElsewhere,
  sendRows,
  type StatusWorld,
  syncRow,
} from "./threads-status.steps.ts";
import { ago as agoRow } from "./threads-lifecycle.steps.ts";
import { expectRowReads } from "./threads.steps.ts";
import { listChildThread, startNotifiedRun } from "./timeline-subagents.steps.ts";
import { type CommandWorld, servesReturned } from "./timeline-tool-calls.steps.ts";

const native = (nativeId: string) => ({
  nativeItemRef: { driver: "claudeAgent", nativeId, strength: "strong" },
});

const background = (ctx: TurnWorld) => linesOf(lastOf(ctx, "background"));

/** The open thread's timeline as drawn, and that each of `texts` is on the screen in this order. */
async function expectInOrder(ctx: TurnWorld, texts: ReadonlyArray<string>) {
  const screen = await snapshot(ctx);
  const drawn = texts.map((text) => screen.indexOf(text));
  expect(texts.filter((_, index) => drawn[index]! < 0)).toEqual([]);
  expect(drawn).toEqual(drawn.toSorted((a, b) => a - b));
}

// --- a running command's output ----------------------------------------------------------------

step(/^the MC runs on Linux with TMPDIR set to a folder other than "\/tmp"$/, () => {
  // Where Claude Code writes it is the MC's to know: the client asks for a call's output by its id.
});

step(
  "Claude is running a foreground Bash command that prints as it goes",
  async (ctx: CommandWorld) => {
    await startRun(ctx);
    ctx.printed = "Compiling\n";
    ctx.fake!.override("getCommandOutput", async () => ({ output: ctx.printed!, running: true }));
    await addCommand(ctx, 1, "running");
    await setItem(ctx, "call-1", { outputSize: ctx.printed.length });
  },
);

step("the output printed so far is shown while the command runs", async (ctx: CommandWorld) => {
  expect(await snapshot(ctx)).toContain("Compiling");
  expect(await snapshot(ctx)).not.toContain("Linking");
  ctx.printed += "Linking\n";
  // The client holds a fetch back for the throttle's window.
  await Bun.sleep(150);
  await setItem(ctx, "call-1", { outputSize: ctx.printed!.length });
  await settle();
  await expectInOrder(ctx, ["bun test cart-1", "Compiling", "Linking"]);
  expect(shownLines(ctx).find((line) => line.includes("bun test cart-1"))).toContain("Running");
  for (const [threadId, itemId] of recorded(ctx, "getCommandOutput"))
    expect([threadId, itemId]).toEqual(["t1", "call-1"]);
});

// --- a command left running --------------------------------------------------------------------

step("the user checks a command Claude is running in the background", async (ctx: StatusWorld) => {
  await startRun(ctx, 300);
  await addItem(ctx, "command_execution", {
    id: "build",
    ...native("toolu_build"),
    status: "running",
    input: "run build",
    startedAt: time(NOW_MS - 58_000),
  });
  await settleRun(ctx, "completed", 250);
  await setItem(ctx, "build", { status: "running", completedAt: null });
  await leaveRunning(ctx, [
    { taskId: "toolu_build", taskType: "local_bash", description: "run build" },
  ]);
});

step("the user sees how long it has been running", async (ctx: StatusWorld) => {
  const reads = async (time: string) => {
    expect(background(ctx)).toEqual([`● Running: run build · ${time}`]);
    expect(await snapshot(ctx)).toContain(`● Running: run build · ${time}`);
  };
  await reads("58s");
  // It counts by itself, with no news from the MC.
  const pass = async (ms: number) => {
    const wait = hostState(ctx, "timeline").backgroundRefreshInMs;
    expect(wait).toBe(ms);
    ctx.nowMs! += ms;
    await advance(ctx, ms);
    await settle();
  };
  await pass(1000);
  await reads("59s");
  await pass(1000);
  await reads("1m");
  // Past a minute it says whole minutes, so an idle thread redraws once in each.
  expect(hostState(ctx, "timeline").backgroundRefreshInMs).toBe(60_000);
});

// --- a background command's details (timeline/tool-calls) ----------------------------------------

const TESTS = { command: "bun test --watch cart", description: "bun test --watch cart" };
const TESTER = { id: "thread-claude-1", title: "Try the coupons" };

step(
  "the agent started a background command that outlived its turn",
  async (ctx: CommandWorld & StatusWorld) => {
    ctx.columns = 130;
    ctx.printed = "\u001b]0;own\u0007 3 pass\n";
    await listChildThread(ctx, [TESTER]);
    await startRun(ctx, 300);
    ctx.fake!.override("getCommandOutput", async () => ({ output: ctx.printed!, running: true }));
    await addClaudeSubagent(ctx, 1, TESTER.title);
    // What a subagent leaves running is the parent thread's, under the subagent's card.
    await addItem(ctx, "command_execution", {
      id: "tests",
      ...native("toolu_tests"),
      parentItemId: "card-1",
      status: "running",
      input: TESTS.command,
      outputSize: ctx.printed.length,
      startedAt: time(NOW_MS - 120_000),
    });
    await subagentEnds(ctx, 1, "completed", "Watching the tests.");
    await settleRun(ctx, "completed", 60);
    await setItem(ctx, "tests", { status: "running", completedAt: null });
    await leaveRunning(ctx, [
      { taskId: "toolu_tests", taskType: "local_bash", description: TESTS.description },
    ]);
  },
);

step(
  "the user opens the command's details from the background-work banner",
  async (ctx: StatusWorld) => {
    expect(recorded(ctx, "getCommandOutput")).toEqual([]);
    await clickText(ctx, "▸ details");
    await settle();
  },
);

step(
  "they show the task's description, its whole command and whether it is running or waiting",
  async (ctx: StatusWorld) => {
    expect(background(ctx).slice(0, 2)).toEqual([
      `● Running: ${TESTS.description} · 2m ▾ hide details`,
      `    ${TESTS.command}`,
    ]);
  },
);

step(
  "the output captured so far, when the provider gives it",
  async (ctx: CommandWorld & StatusWorld) => {
    expect(background(ctx).slice(2, 4)).toEqual(["    Printed so far:", "     3 pass"]);
    ctx.printed += " 1 fail\n";
    // The client holds a fetch back for the throttle's window.
    await Bun.sleep(150);
    await setItem(ctx, "tests", { outputSize: ctx.printed!.length });
    await settle();
    await expectInOrder(ctx, ["▾ hide details", "Printed so far:", "3 pass", "1 fail"]);
    // Closed, it is not asked for again, however much is printed.
    const asked = recorded(ctx, "getCommandOutput");
    expect(asked).toEqual([
      ["t1", "tests"],
      ["t1", "tests"],
    ]);
    await clickText(ctx, "▾ hide details");
    await setItem(ctx, "tests", { outputSize: ctx.printed!.length + 9 });
    await settle();
    expect(background(ctx)).toEqual([`● Running: ${TESTS.description} · 2m ▸ details`]);
    expect(recorded(ctx, "getCommandOutput")).toHaveLength(2);
    await clickText(ctx, "▸ details");
    await settle();
  },
);

step("a way to open the subagent that started it, when one did", async (ctx: StatusWorld) => {
  await clickText(ctx, `Started by ${TESTER.title}`);
  await settle();
  expect(hostState(ctx, "page").threadId).toBe(TESTER.id);
});

// --- a monitor ---------------------------------------------------------------------------------

const MONITOR = { description: "Watch the dev log", command: "tail -f log/dev.log" };

/** Claude starts the nth monitor in a turn of its own, which ends and leaves it watching. */
async function startMonitor(ctx: TurnWorld, n: number, secondsAgo: number) {
  await startRun(ctx, secondsAgo);
  await addItem(ctx, "dynamic_tool", {
    id: `monitor-${n}`,
    ...native(`mon-${n}`),
    toolName: "Monitor",
    input: MONITOR,
    status: "running",
    startedAt: time(NOW_MS - secondsAgo * 1000),
  });
  await addItem(ctx, "assistant_message", {
    text: Array.from({ length: 12 }, (_, line) => `Turn ${n}, note ${line}`).join("\n\n"),
  });
  await settleRun(ctx, "completed", 20);
}

step(
  "Claude started a monitor with a description and a shell command",
  async (ctx: StatusWorld) => {
    await startMonitor(ctx, 1, 600);
  },
);

step(
  "the user inspects its background work after newer monitors finish",
  async (ctx: StatusWorld) => {
    await startMonitor(ctx, 2, 400);
    await startMonitor(ctx, 3, 200);
    await setItem(ctx, "monitor-1", { status: "running", completedAt: null });
    await leaveRunning(ctx, [
      { taskId: "mon-1", taskType: "monitor", description: MONITOR.description },
    ]);
    expect(background(ctx)).toEqual([
      "◌ Background work · 1 running",
      "  monitor · Watch the dev log · 10m ▸ details",
    ]);
    await clickText(ctx, "▸ details");
  },
);

step("the full command and a link to the launch are still available", async (ctx: StatusWorld) => {
  expect(background(ctx).slice(2)).toEqual([
    `    ${MONITOR.command}`,
    "    ↑ Go to where it was started",
  ]);
  await expectInOrder(ctx, ["▾ hide details", MONITOR.command, "Go to where it was started"]);
  // The launch is far above; the link opens the turn it is in and goes there.
  expect(await snapshot(ctx)).not.toContain("⚙ Monitor");
  await clickText(ctx, "Go to where it was started");
  await settle();
  await expectInOrder(ctx, ["⚙ Monitor", MONITOR.command, "Turn 1, note 0"]);
  expect(await snapshot(ctx)).not.toContain("Turn 2");
});

// --- a wakeup Claude scheduled -----------------------------------------------------------------

const WAKEUP = {
  taskId: "claude-scheduled-wakeup",
  taskType: "scheduled_wakeup",
  description: "Scheduled wakeup",
};

const ASKED = "Watch the deploy";

/** The thread's row once a turn of it ended `secondsAgo`, with what the MC still holds it for. */
const ended = (ctx: StatusWorld, secondsAgo: number, waitsFor: ReadonlyArray<object>) => {
  sendRows(ctx, [
    [
      ASKED,
      {
        ...idleRun(ctx, secondsAgo),
        lastVisitedAt: agoRow(ctx, 120),
        pendingBackgroundTasks: waitsFor,
      },
    ],
  ]);
  return settle();
};

const listed = (ctx: StatusWorld) => listedRow(ctx, ASKED)!.thread;

step("Claude scheduled a wakeup in ten minutes and ended its turn", async (ctx: StatusWorld) => {
  await lookElsewhere(ctx, ASKED);
  await ended(ctx, 10, [WAKEUP]);
});

step("the thread is still shown as working", async (ctx: StatusWorld) => {
  await openWorking(ctx);
  expect(listed(ctx)).toMatchObject({ section: "working", status: "waiting" });
  await expectRowReads(ctx, ASKED, "Waiting 10s");
});

step(
  "it is shown as done once Claude ends a turn without a pending wakeup",
  async (ctx: StatusWorld) => {
    await ended(ctx, 0, []);
    expect(listed(ctx)).toMatchObject({ section: "active", unread: true });
    await expectRowReads(ctx, ASKED, "Done");
  },
);

// --- a /compact the user typed ------------------------------------------------------------------

step(
  'the user sends "/compact" to the idle Claude thread {string}',
  async (ctx: StatusWorld, id: string) => {
    ctx.columns = 130;
    await setThread(ctx, {
      modelSelection: { instanceId: "claudeAgent", model: "claude-opus-5-5" },
    });
    await startRun(ctx, 600);
    await addItem(ctx, "assistant_message", { text: "Tax added." });
    await settleRun(ctx, "completed", 60);
    await syncRow(ctx);
    // The MC runs it as a turn, the user's own message its first.
    ctx.fake!.override("sendReply", async (_thread: unknown, text: unknown) => {
      await startRun(ctx, 40);
      Object.assign(ctx.turns!.messages.at(-1)!, { text });
      await addItem(ctx, "compaction", { driver: "claudeAgent", status: "running" });
      return undefined;
    });
    await typeText(ctx, "/compact");
    await settle();
    await pressKey(ctx, "Enter");
    await settle();
    // Not in the send above: it settles the client, which would wait for that very send.
    await syncRow(ctx);
    expect(
      recorded(ctx, "sendReply").map((args) => [(args[0] as { id: string }).id, args[1]]),
    ).toEqual([[id, "/compact"]]);
  },
);

step(
  "{string} shows as Working until the compaction ends",
  async (ctx: StatusWorld, id: string) => {
    const row = () => listedRow(ctx, ctx.thread!.title)!.thread;
    await openWorking(ctx);
    expect(row()).toMatchObject({ threadId: id, section: "working" });
    expect(row().statusLabel).toStartWith("Working");
    expect(await snapshot(ctx)).toContain("Compacting for");
    await settleRun(ctx, "completed", 30);
    await syncRow(ctx);
    expect(row().statusLabel ?? "").not.toContain("Working");
    expect(await snapshot(ctx)).not.toContain("Compacting for");
  },
);

step("{string} is listed with its finished turn as usual", async (ctx: StatusWorld, id: string) => {
  expect(listedRow(ctx, ctx.thread!.title)!.thread).toMatchObject({
    threadId: id,
    section: "active",
  });
  const screen = await snapshot(ctx);
  // Both turns show their messages; this one is the user's, not one HAL-C2 sent for itself.
  expect(itemsOf(ctx, "message").flatMap(linesOf)).toContain("/compact");
  expect(screen).not.toContain("from HAL-C2");
  // The earlier turn has only its answer; this one's work folds as any turn's does.
  expect(shownLines(ctx)).toEqual(expect.arrayContaining(["Tax added.", "▸ Worked for 30s"]));
});

// --- a background subagent ---------------------------------------------------------------------

const READER = { id: "thread-claude-1", title: "Read the repo" };

interface WatchedWork extends TurnWorld {
  child?: TurnWorld;
  /** What the card and the subagent's own thread read after each thing it did. */
  seen?: { card: string; thread: ReadonlyArray<string>; runs: number }[];
}

step("a Claude turn started a background subagent and ended", async (ctx: WatchedWork) => {
  ctx.columns = 130;
  await listChildThread(ctx, [READER]);
  await startRun(ctx, 60);
  await addClaudeSubagent(ctx, 1, READER.title);
  await addItem(ctx, "assistant_message", { text: "It is reading." });
  await settleRun(ctx, "completed", 20);
  await setItem(ctx, "card-1", { status: "running", completedAt: null });
  ctx.child = ownThread(ctx, READER);
  await startRun(ctx.child, 50);
});

step("the subagent runs tools and writes its answer", async (ctx: WatchedWork) => {
  const child = ctx.child!;
  ctx.seen = [];
  const progress = async (said: string) => {
    await setSubagent(ctx, "claude-task-1", { progress: said });
    await setItem(ctx, "card-1", { progress: said });
  };
  const look = async () => {
    const card = cardOf(ctx, READER.title)!;
    expect(await snapshot(ctx)).toContain(card);
    await openMember(ctx, READER.title, child);
    const thread = shownLines(ctx);
    ctx.seen!.push({ card, thread, runs: ctx.turns!.runs.length });
    await clickText(ctx, "Subagent of Thread one");
    await settle();
    expect(hostState(ctx, "page").threadId).toBe("t1");
  };
  await addItem(child, "command_execution", {
    id: "ls",
    input: "ls",
    output: "",
    status: "running",
  });
  await progress("Listing the repo");
  await look();
  await setItem(child, "ls", { status: "completed", output: "README.md", exitCode: 0 });
  await progress("Reading README.md");
  await look();
  await addItem(child, "assistant_message", { text: "One file, a README." });
  await progress("Writing it up");
  await look();
});

step("its thread and its card show that work as it happens", (ctx: WatchedWork) => {
  const [call, result, answer] = ctx.seen!;
  expect(call!.card).toContain("Listing the repo");
  expect(call!.thread.slice(3)).toEqual(["$ Ran command ⟳ Running  ls"]);
  expect(result!.card).toContain("Reading RE");
  expect(result!.thread.slice(3)).toEqual(["$ Ran command ✓  ls"]);
  expect(answer!.card).toContain("Writing it");
  expect(answer!.thread.slice(3)).toEqual(["$ Ran command ✓  ls", "One file, a README."]);
  for (const { card } of ctx.seen!) expect(card).toContain("Working");
});

step("not all at once when Claude wakes the parent", async (ctx: WatchedWork) => {
  expect(ctx.seen!.map(({ runs }) => runs)).toEqual([1, 1, 1]);
  await subagentEnds(ctx, 1, "completed", "One file, a README.");
  await startNotifiedRun(ctx, "Background task completed.", {
    source: { kind: "background_task" },
    outcome: "completed",
    summary: "Read the repo finished",
  });
  await openMember(ctx, READER.title, ctx.child!);
  expect(shownLines(ctx)).toEqual([...ctx.seen!.at(-1)!.thread]);
});

// --- a workflow's member -----------------------------------------------------------------------

const runsWith = async (ctx: StateWorld, label: string) => {
  await startWorkflow(ctx, [{ label }]);
  ctx.members = [await memberThread(ctx, 0, "Check the tests")];
};

step("a Claude workflow is running with an agent {string}", runsWith);

step("{string} thinks, calls tools and replies", async (ctx: StateWorld, label: string) => {
  const member = ctx.members![0]!;
  await addItem(member, "reasoning", { text: "Where are the tests?", streaming: false });
  await addItem(member, "command_execution", { id: "ls", input: "ls test", exitCode: 0 });
  await addItem(member, "assistant_message", { text: "There is one. Running it." });
  await openMember(ctx, label, member);
  await addItem(member, "command_execution", { id: "run", input: "mix test", exitCode: 0 });
  await addItem(member, "assistant_message", { text: "It passes" });
});

step(
  "the thread of {string} shows its thinking, its tool calls with their results and its replies in the order they happened",
  async (ctx: StateWorld, label: string) => {
    expect(hostState(ctx, "page").title).toBe(label);
    await clickText(ctx, "previous tool call");
    servesReturned(ctx, { ls: "a_test.exs\n", run: "1 passed\n" });
    await clickText(ctx, "ls test");
    await clickText(ctx, "mix test");
    await settle();
    await expectInOrder(ctx, [
      "Where are the tests?",
      "$ Ran command ✓  ls test",
      "a_test.exs",
      "There is one. Running it.",
      "$ Ran command ✓  mix test",
      "1 passed",
      "It passes",
    ]);
  },
);

step(
  "the Claude workflow agent {string} has a tool call that has not returned",
  async (ctx: StateWorld, label: string) => {
    await runsWith(ctx, label);
    await addItem(ctx.members![0]!, "command_execution", {
      id: "run",
      input: "mix test",
      output: "",
      status: "running",
    });
    await openMember(ctx, label, ctx.members![0]!);
    expect(shownLines(ctx).find((line) => line.includes("mix test"))).toContain("Running");
  },
);

step("that tool call is shown as interrupted, not as still running", async (ctx: StateWorld) => {
  await clickText(ctx, "Worked for");
  const call = shownLines(ctx).find((line) => line.includes("mix test"))!;
  expect(call).toContain("− Stopped");
  expect(await snapshot(ctx)).toContain(call);
  expect(await snapshot(ctx)).not.toContain("Running");
});
