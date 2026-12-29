// features/mc/orchestration/delegation.feature, the @shared scenarios the terminal client
// answers: what the agents panel shows after the user's Stop, and how a subagent's title,
// cut by the MC from its prompt, is drawn. The fake MC sends what the MC would produce;
// the steps check what the client asks and what it draws.
import { expect } from "bun:test";
import * as DateTime from "effect/DateTime";

import { step } from "../../steps.ts";
import { hostState, recorded, settle } from "../threadWorld.ts";
import {
  addCommand,
  addItem,
  NOW_MS,
  settleRun,
  startRun,
  sync,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { pressKey, resize, snapshot } from "../world.ts";

const time = (secondsAgo: number) => DateTime.makeUnsafe(new Date(NOW_MS - secondsAgo * 1000));

const CHILD = "thread-delegated";
const TASK = "task-delegated";
const TITLE = "Fix the tests";

interface DelegationWorld extends TurnWorld {
  /** How the MC says the task ended when the user's Stop reaches it. */
  endedAs?: string;
}

function task(fields: Record<string, unknown>): Record<string, unknown> {
  return {
    id: TASK,
    threadId: "t1",
    runId: null,
    parentNodeId: "node-1",
    origin: "app_owned",
    createdBy: "agent",
    driver: "codex",
    providerInstanceId: "codex",
    providerThreadId: null,
    childThreadId: CHILD,
    nativeTaskRef: null,
    prompt: TITLE,
    title: TITLE,
    model: "gpt-5.5",
    status: "running",
    result: null,
    progress: null,
    startedAt: time(90),
    completedAt: null,
    updatedAt: time(5),
    ...fields,
  };
}

step(
  "thread {string} has a running turn on {string} in worktree {string}",
  async (ctx: TurnWorld) => {
    await startRun(ctx, 30);
  },
);

/** The open thread lists one delegated task as running; its own turn is over. */
async function showRunning(ctx: DelegationWorld) {
  const fixture = await turns(ctx);
  fixture.thread = { title: "parent" };
  fixture.subagents.splice(0, fixture.subagents.length, task({}));
  await settleRun(ctx, "completed", 20);
}

step("{string} is idle and lists a delegated task as running", (ctx, _parent: string) =>
  showRunning(ctx),
);

// The subagent's thread has no run at all: nothing on it can be interrupted.
step("no run of the subagent was ever bound to that task", (ctx: DelegationWorld) => {
  ctx.endedAs = "cancelled";
  ctx.fake!.override("interruptibleRun", async () => null);
});

step(
  "the task, its node and its turn item are {string}",
  async (ctx: DelegationWorld, status: string) => {
    expect(recorded(ctx, "stopWithoutRun")).toEqual([[CHILD]]);
    expect(recorded(ctx, "interrupt")).toEqual([]);
    expect(hostState(ctx, "agents").rows[0].state).toBe(
      status === "cancelled" ? "stopped" : status,
    );
  },
);

step("{string} is not woken with a result", async (ctx: DelegationWorld) => {
  // The stop ended the task and nothing else: no turn was sent for the parent.
  expect(recorded(ctx, "sendReply")).toEqual([]);
  expect(await snapshot(ctx)).not.toContain("delegated_task_result");
});

// The client's copy has no run for the task: its projection never held one.
step(
  "a client still shows a delegated task of {string} as running",
  async (ctx, _parent: string) => {
    await showRunning(ctx);
    ctx.fake!.override("interruptibleRun", async () => null);
  },
);

step(
  "a delegated child finished with no live work but a native subagent still appears active",
  (ctx) => showRunning(ctx),
);

step("the task already ended as {string}", (ctx: DelegationWorld, status: string) => {
  ctx.endedAs = status;
});

/**
 * The user's Stop from the agents panel: the panel asks first, then interrupts the run it
 * read. The MC ends the task (or sends again how it already ended) and the client hears it.
 */
async function stop(ctx: DelegationWorld) {
  const ended = ctx.endedAs ?? "completed";
  // Either way the MC ends the task and the client hears it.
  const mcEndsTask = async () => {
    const fixture = ctx.turns!;
    fixture.subagents.splice(
      0,
      fixture.subagents.length,
      task({ status: ended, completedAt: time(0), updatedAt: time(0) }),
    );
    await sync(ctx);
  };
  ctx.fake!.override("interrupt", () => mcEndsTask().then(() => true));
  ctx.fake!.override("stopWithoutRun", mcEndsTask);
  await pressKey(ctx, "Ctrl+X");
  await pressKey(ctx, "a");
  await pressKey(ctx, "c");
  await settle();
  await pressKey(ctx, "Up");
  await pressKey(ctx, "Enter");
  await settle();
  await settle();
}

step("the user stops the subagent", stop);
step("the user stops the task", stop);

step("the client shows the task as {string}", async (ctx: DelegationWorld, status: string) => {
  expect(recorded(ctx, "stopWithoutRun")).toEqual([[CHILD]]);
  // "cancelled" is a task the user's Stop ended: the panel calls it stopped.
  const row = hostState(ctx, "agents").rows[0];
  expect(row).toMatchObject({ state: status === "cancelled" ? "stopped" : status });
  expect(await snapshot(ctx)).toContain("Stopped");
});

step("the task leaves the parent's running list", async (ctx: DelegationWorld) => {
  expect(recorded(ctx, "interrupt")).toEqual([[CHILD, `run-${CHILD}`]]);
  const agents = hostState(ctx, "agents");
  expect(agents.live).toBe(false);
  expect(agents.rows.map((row: { state: string }) => row.state)).toEqual(["completed"]);
  expect(await snapshot(ctx)).not.toContain("Working");
});

// ---- Titles the MC cut from a subagent's prompt -------------------------------------

const BUDGET = 69;
const ELLIPSIS = "...";
const graphemes = new Intl.Segmenter(undefined, { granularity: "grapheme" });

/** The MC's title for an untitled subagent: the prompt cut to 69 UTF-16 units on a grapheme edge. */
function mcTitle(prompt: string): string {
  if (prompt.length <= 72) return prompt;
  let kept = "";
  for (const { segment } of graphemes.segment(prompt)) {
    if (kept.length + segment.length > BUDGET) break;
    kept += segment;
  }
  return kept + ELLIPSIS;
}

const LONE_SURROGATE = /[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/;

interface TitleWorld extends TurnWorld {
  prompt?: string;
}

/** The provider started a subagent with no title: the MC titled its thread from `prompt`. */
async function startUntitled(ctx: TitleWorld, prompt: string) {
  const fixture = await turns(ctx);
  fixture.thread = { title: "parent" };
  // No start time: the row has no elapsed time and gives its whole width to the title.
  fixture.subagents.splice(
    0,
    fixture.subagents.length,
    task({ title: mcTitle(prompt), prompt, startedAt: null }),
  );
  ctx.prompt = prompt;
  await sync(ctx);
}

step(
  "the provider of {string} starts a subagent with no title and a prompt with an emoji where the cut falls",
  (ctx: TitleWorld, _parent: string) => startUntitled(ctx, "a".repeat(68) + "🔥" + "b".repeat(30)),
);

step(
  "the provider of {string} starts a subagent with no title and a prompt with a joined emoji where the cut falls",
  (ctx: TitleWorld, _parent: string) => startUntitled(ctx, "a".repeat(66) + "👨‍👩‍👧" + "b".repeat(30)),
);

step(
  "the provider of {string} starts a subagent with no title and a prompt of {int} letters and the emoji {string}",
  (ctx: TitleWorld, _parent: string, letters: number, emoji: string) =>
    startUntitled(ctx, "a".repeat(letters) + emoji + "b".repeat(30)),
);

/**
 * The agents panel with `columns` terminal columns: below 80 it is the main pane, and a
 * title with no elapsed time has `columns - 6` cells. Returns the title row as drawn.
 */
async function drawTitle(ctx: TitleWorld, columns: number): Promise<string> {
  await resize(ctx, columns);
  await settle();
  if (hostState(ctx, "layout").rightPanel.kind !== "agents") {
    await pressKey(ctx, "Ctrl+X");
    await pressKey(ctx, "a");
    await settle();
  }
  const screen = await snapshot(ctx);
  expect(screen).not.toContain("\uFFFD");
  return hostState(ctx, "agents").rows[0].title.trim();
}

const parts = (text: string) => [...graphemes.segment(text)].map(({ segment }) => segment);

/**
 * The MC's title is drawn whole; in a panel one cell into its first emoji the title is
 * clipped before that emoji, never through it.
 */
async function expectTitle(ctx: TitleWorld, expected: string) {
  expect(await drawTitle(ctx, 79)).toBe(expected);
  const at = [...expected].findIndex((char) => char.charCodeAt(0) > 0x7f);
  if (at < 0) return;
  const clipped = (await drawTitle(ctx, at + 8)).replace(/…$/, "");
  expect(clipped).not.toMatch(LONE_SURROGATE);
  // Whole graphemes of the title, none of them cut short.
  expect(parts(clipped)).toEqual(parts(expected).slice(0, parts(clipped).length));
  expect(clipped).toBe(expected.slice(0, at));
}

step(
  "the subagent's title is cut before the emoji, not through it, and followed by {string}",
  (ctx: TitleWorld, suffix: string) => expectTitle(ctx, "a".repeat(68) + suffix),
);

step(
  "the agents list shows that title without a replacement character",
  async (ctx: TitleWorld) => {
    expect(await snapshot(ctx)).not.toContain("�");
    expect(hostState(ctx, "agents").rows[0].title).not.toMatch(LONE_SURROGATE);
  },
);

step(
  "the subagent's title is cut before the joined emoji, and is followed by {string}",
  (ctx: TitleWorld, suffix: string) => expectTitle(ctx, "a".repeat(66) + suffix),
);

step(
  "the subagent's title is {int} letters and the emoji {string} followed by {string}",
  (ctx: TitleWorld, kept: number, emoji: string, suffix: string) =>
    expectTitle(ctx, "a".repeat(kept) + (emoji === "none" ? "" : emoji) + suffix),
);

// --- an agent's stop (upstream #33420) -------------------------------------------------------

/** The open thread, whose turn runs since the Background, is the one stopped: its MC records the stop and ends the run, as it words it. */
step(
  "the agent of {string} stops the run of {string} with the reason {string}",
  async (ctx: TurnWorld, _caller: string, stopped: string, reason: string) => {
    const fixture = await turns(ctx);
    fixture.thread = { title: stopped };
    await addCommand(ctx, 1);
    await addItem(ctx, "run_interrupt_request", { message: reason, stoppedBy: "agent" });
    await addItem(ctx, "run_interrupt_result", {
      title: "Interrupted",
      message: `Stopped by an agent: ${reason}`,
    });
    await settleRun(ctx, "interrupted", 30);
  },
);

step("the user looks at the run of {string}", async (ctx: TurnWorld, title: string) => {
  expect(await snapshot(ctx)).toContain(title);
});

step(
  "it says an agent stopped it, with the reason {string}",
  async (ctx: TurnWorld, reason: string) => {
    const screen = await snapshot(ctx);
    expect(screen).toContain(`An agent stopped after 30s: ${reason}`);
    expect(screen).not.toContain("Working");
  },
);

step("it does not say the user stopped it", async (ctx: TurnWorld) => {
  expect(await snapshot(ctx)).not.toMatch(/you stopped|by (the )?user/i);
});
