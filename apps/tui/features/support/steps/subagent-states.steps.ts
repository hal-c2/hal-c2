// features/timeline/plans-and-subagents.feature: what a subagent, a workflow's members
// and a finished turn's background work say they are doing, and stopping one of them.
// The MC decides each state; the steps change what it sends and read the screen.
import { expect } from "bun:test";
import * as DateTime from "effect/DateTime";

import type { TuiAgentRow } from "../../../src/host/agentsState.ts";
import { step } from "../../steps.ts";
import { thread as baseThread } from "../fakeClient.ts";
import { listedRow, openWorking } from "../threadUi.ts";
import { clickText, hostState, plain, recorded, settle } from "../threadWorld.ts";
import {
  addCommand,
  addItem,
  currentRun,
  itemsOf,
  lastOf,
  linesOf,
  NOW_MS,
  setItem,
  setRequest,
  settleRun,
  shownItems,
  startRun,
  sync,
  time,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { advance, pressKey, resize, snapshot } from "../world.ts";
import { openPanel, subagent } from "./agents.steps.ts";
import {
  type AskingWorld,
  CHILD,
  listChildThread,
  sendFamilyRows,
  startNotifiedRun,
  SUBAGENT,
  subagentRow,
} from "./timeline-subagents.steps.ts";

export const ago = (seconds: number) => time(NOW_MS - seconds * 1000);
const openThreadId = (ctx: TurnWorld) => hostState(ctx, "page").threadId as string;
export const shownLines = (ctx: TurnWorld) => shownItems(ctx).flatMap(linesOf);
const agentRows = (ctx: TurnWorld): ReadonlyArray<TuiAgentRow> => hostState(ctx, "agents").rows;

/** The panel's row of `title` (a member's is indented), drawn as the host built it. */
async function panelRow(ctx: TurnWorld, title: string) {
  const row = agentRows(ctx).find((each) => each.title.trim().replace(/^└ /, "") === title);
  if (!row) throw new Error(`"${title}" is not in the agents panel:\n${await snapshot(ctx)}`);
  const screen = await snapshot(ctx);
  // A line longer than the panel is cut at its end; what it runs with and says may take several.
  const said = [`${row.stateLabel}${row.meta}`, row.activity].flatMap((text) => text.split("\n"));
  for (const line of [`${row.glyph} ${row.title}`, ...said])
    expect(screen).toContain(line.trimEnd().slice(0, 24).trimEnd());
  if (row.elapsed) expect(screen).toMatch(new RegExp(`${row.title.trim()} +${row.elapsed}`));
  return row;
}

/** Move the highlight to `title` with the arrow keys. */
async function highlight(ctx: TurnWorld, title: string) {
  const { index } = await panelRow(ctx, title);
  for (let at = hostState(ctx, "agents").selectedIndex; at < index; at += 1)
    await pressKey(ctx, "Down");
  for (let at = hostState(ctx, "agents").selectedIndex; at > index; at -= 1)
    await pressKey(ctx, "Up");
  await settle();
  expect((await panelRow(ctx, title)).selected).toBe(true);
}

/** Press `c` on `title` and confirm the question it asks. */
async function stopFromPanel(ctx: TurnWorld, title: string) {
  if (hostState(ctx, "mode") !== "agents") await openPanel(ctx);
  await highlight(ctx, title);
  expect(await snapshot(ctx)).toContain("c stop");
  await pressKey(ctx, "c");
  await settle();
  await confirmStop(ctx, title);
}

async function confirmStop(ctx: StateWorld, title: string) {
  expect(hostState(ctx, "select")).toMatchObject({ open: true, title: `Stop ${title}?` });
  await pressKey(ctx, "Up");
  await pressKey(ctx, "Enter");
  await settle();
  await ctx.stopping?.catch(() => {});
  await settle();
}

/** A second passes, on the clock of whatever is on screen. */
async function aSecondPasses(ctx: TurnWorld) {
  ctx.nowMs! += 1000;
  await advance(ctx, 1000);
  await settle();
}

export const setSubagent = async (ctx: TurnWorld, id: string, fields: Record<string, unknown>) => {
  const { subagents } = await turns(ctx);
  const index = subagents.findIndex((agent) => agent.id === id);
  subagents[index] = { ...subagents[index], ...fields };
  await sync(ctx);
};

/** A subagent's own thread, streamed by the same client beside its parent's. */
export function ownThread(ctx: TurnWorld, child: { readonly id: string; readonly title: string }) {
  const world: TurnWorld = { ...ctx, thread: { ...baseThread(), ...child } as never };
  delete world.turns;
  return world;
}

/** What a scenario's stops and members act on. */
export interface StateWorld extends AskingWorld {
  /** The subagent "it" is, in a scenario about one. */
  title?: string;
  /** The threads of a workflow's members. */
  members?: ReadonlyArray<TurnWorld>;
  /** What the MC records when the subagent named here is stopped. */
  stops?: Record<string, () => Promise<void>>;
  /** The MC's answer to the last stop. */
  stopping?: Promise<void>;
}

/** The MC answers each stop as `ctx.stops` says, and refuses any other. */
const answerStops = (ctx: StateWorld) =>
  ctx.fake!.override("stopSubagent", (_threadId, _runId, id) => {
    const refused = () => Promise.reject(new Error("Claude did not confirm the stop"));
    ctx.stopping = (ctx.stops?.[id] ?? refused)();
    return ctx.stopping;
  });

// --- resumed, continued and followed up --------------------------------------------------

/** The run the MC wakes the parent with (delegation.ex `notification`). */
const reportOf = (
  ctx: TurnWorld,
  taskId: string,
  outcome: "completed" | "failed" | "cancelled",
  detail?: string,
) =>
  startNotifiedRun(ctx, `<delegated_task_result taskId="${taskId}"/>`, {
    source: { kind: "delegated_task", taskIds: [taskId] },
    outcome,
    summary: `${CHILD.title} ${{ completed: "finished", failed: "failed", cancelled: "stopped" }[outcome]}`,
    ...(detail === undefined ? {} : { workerThreadId: CHILD.id, workerTitle: CHILD.title, detail }),
  });

const worker = (id: string, fields: Record<string, unknown>) =>
  subagent({ id, title: CHILD.title, child: CHILD.id }, fields);

step("a subagent's notification says it failed", async (ctx: TurnWorld) => {
  await listChildThread(ctx);
  (await turns(ctx)).subagents.push(
    worker("task-1", {
      status: "failed",
      result: "The tests do not compile",
      startedAt: ago(300),
      completedAt: ago(240),
    }),
  );
  await reportOf(ctx, "task-1", "failed", "The tests do not compile");
  expect(await snapshot(ctx)).toContain("✗ Failed  The tests do not compile");
});

step("the parent resumes that subagent", (ctx: TurnWorld) =>
  setSubagent(ctx, "task-1", {
    status: "running",
    result: null,
    progress: "Fixing the imports",
    resumedAt: ago(5),
    completedAt: null,
    workedSpans: [{ from: ago(300), to: ago(240) }],
  }),
);

step("the notification shows the subagent running", async (ctx: TurnWorld) => {
  const row = shownLines(ctx).find((line) => line.includes(CHILD.title));
  expect(row).toContain("Working");
  expect(row).toContain("Fixing the imports");
  expect(await snapshot(ctx)).toContain(row!);
});

step("it no longer says it failed", async (ctx: TurnWorld) => {
  const screen = await snapshot(ctx);
  expect(screen).not.toMatch(/failed/i);
  expect(screen).not.toContain("do not compile");
});

step(
  "a delegated subagent finished and the parent then sent it a long task",
  async (ctx: StateWorld) => {
    ctx.title = CHILD.title;
    await listChildThread(ctx);
    // hal_c2_thread_send gives the same thread a task of its own.
    (await turns(ctx)).subagents.push(
      worker("task-1", {
        status: "completed",
        result: "12 tests added",
        startedAt: ago(600),
        completedAt: ago(525),
        updatedAt: ago(525),
      }),
      worker("task-2", { progress: "Porting the suite", startedAt: ago(40) }),
    );
    await startRun(ctx, 60);
  },
);

step("the user opens the thread's lineage", openPanel);
step("the user opens the workflow's members", openPanel);
step("the user looks at the workflow's members", openPanel);

step(
  "the subagent is listed as running with its timer going, not as done",
  async (ctx: StateWorld) => {
    expect(agentRows(ctx).map((row) => row.title.trim())).toEqual([CHILD.title]);
    expect(await panelRow(ctx, CHILD.title)).toMatchObject({
      state: "working",
      stateLabel: "Working",
      elapsed: "40s",
      activity: "Porting the suite",
    });
    await aSecondPasses(ctx);
    expect((await panelRow(ctx, CHILD.title)).elapsed).toBe("41s");
    expect(await snapshot(ctx)).not.toContain("Completed");
  },
);

step("the user stopped a delegated worker, which reported {string}", (ctx: TurnWorld, result) =>
  listChildThread(ctx).then(() => reportOf(ctx, "task-1", "cancelled", result as string)),
);

step(
  "the worker was continued in the same thread and finished with {string}",
  async (ctx: TurnWorld, result: string) => {
    await reportOf(ctx, "task-2", "completed", result);
    // A third task of the same worker, whose result the MC could not read.
    await reportOf(ctx, "task-3", "completed");
  },
);

/** The worker's notifications, oldest first; each settled turn folds the one that woke it. */
const reports = async (ctx: TurnWorld) =>
  (await unfolded(ctx)).filter((line) => line.includes(CHILD.title));

step("the later notification shows {string}", async (ctx: TurnWorld, result: string) => {
  const [first, later] = await reports(ctx);
  expect(first).toContain("interrupted");
  expect(later).toContain(result);
  expect(later).not.toContain("interrupted");
  expect(await snapshot(ctx)).toContain(later!);
});

step(
  "a notification whose task's result is unavailable shows its own text, not another task's result",
  async (ctx: TurnWorld) => {
    const shown = await reports(ctx);
    expect(shown).toHaveLength(3);
    const last = shown.at(-1)!;
    expect(last).toContain(`${CHILD.title} finished`);
    expect(last).not.toMatch(/12 tests added|interrupted/);
    expect(await snapshot(ctx)).toContain(last);
  },
);

// --- what marks the parent as needing the user --------------------------------------------

step(
  "a delegated subagent of {string} asks a question",
  async (ctx: StateWorld, parentTitle: string) => {
    await childAsks(ctx, parentTitle);
    // The question is there to answer: only the parent's mark is left out.
    expect(hostState(ctx, "composer").childRequest).not.toBeNull();
  },
);

/** The subagent's thread asks, and the MC lists it and its parent (subagent_waits.ex). */
async function childAsks(ctx: StateWorld, parentTitle: string) {
  await turns(ctx);
  ctx.thread = { ...ctx.thread!, title: parentTitle };
  await startRun(ctx, 30);
  await addItem(ctx, "subagent", {
    ...SUBAGENT,
    id: "card",
    status: "waiting",
    waitingOn: "question",
    result: null,
  });
  ctx.child = ownThread(ctx, CHILD);
  await startRun(ctx.child, 20);
  await addItem(ctx.child, "user_input_request", {
    id: "question",
    requestId: "request-1",
    status: "waiting",
    questions: [
      {
        id: "colour",
        header: "Colour",
        question: "Which colour?",
        options: ["Blue", "Green"].map((label) => ({ label, description: label })),
      },
    ],
  });
  await sendFamilyRows(ctx);
}

step(
  "a local subagent of {string} asks for approval to run a command",
  async (ctx: StateWorld, parentTitle: string) => {
    await turns(ctx);
    ctx.thread = { ...ctx.thread!, title: parentTitle };
    await startRun(ctx, 30);
    await addItem(ctx, "subagent", {
      ...SUBAGENT,
      origin: "provider_native",
      childThreadId: null,
      status: "waiting",
      result: null,
    });
    // A provider's own subagent asks on the run it belongs to.
    await addItem(ctx, "approval_request", {
      requestId: "request-1",
      requestKind: "command",
      prompt: "Bash: npm test",
      status: "waiting",
    });
    ctx.child = ownThread(ctx, CHILD);
    await startRun(ctx.child, 20);
    await sendFamilyRows(ctx);
  },
);

/** The thread's row in the list, on screen: the working ones start folded away. */
async function markedAs(ctx: TurnWorld, title: string) {
  await resize(ctx, 130, 30);
  if (!listedRow(ctx, title)) await openWorking(ctx);
  expect(await snapshot(ctx)).toContain(title);
  const { status, statusLabel } = listedRow(ctx, title)!.thread;
  return { status, statusLabel };
}

step("{string} is not marked as needing input", async (ctx: TurnWorld, title: string) => {
  expect(await markedAs(ctx, title)).toMatchObject({ status: "working" });
  // The card in the open thread may say it; the row in the list may not.
  const list = (await snapshot(ctx)).split("\n").map((line) => line.slice(0, 34));
  expect(list.join("\n")).not.toMatch(/needs (input|answer)/i);
});

step("{string} is marked as needing approval", async (ctx: TurnWorld, title: string) => {
  expect(await markedAs(ctx, title)).toEqual({ status: "approval", statusLabel: "Needs approval" });
  expect(await snapshot(ctx)).toContain("Needs approval");
});

step(
  "a subagent asked a question and finished without it being answered",
  async (ctx: StateWorld) => {
    await childAsks(ctx, "Thread one");
    // The run ends; nobody answered, so the MC keeps the request open.
    await settleRun(ctx.child!, "completed", 10);
    await setItem(ctx, "card", { status: "completed", waitingOn: undefined, result: "Chose blue" });
    await sendFamilyRows(ctx);
  },
);

step("the parent does not say {string}", async (ctx: StateWorld, words: string) => {
  expect(openThreadId(ctx)).toBe("t1");
  const screen = await snapshot(ctx);
  expect(screen.toLowerCase()).not.toContain(words.toLowerCase());
  // Nor in the TUI's own words for it.
  expect(screen).not.toMatch(/ asks|\[Answer\]|needs answer/i);
  expect(hostState(ctx, "composer").childRequest).toBeNull();
  expect(listedRow(ctx, "Thread one")?.thread.status).toBe("working");
});

step("the question can still be answered on the subagent's own thread", async (ctx: StateWorld) => {
  await clickText(ctx, CHILD.title);
  await settle();
  expect(openThreadId(ctx)).toBe(CHILD.id);
  expect(await snapshot(ctx)).toContain("Which colour?");
  ctx.respond!.respondUserInput = async () => {
    await setRequest(ctx.child!, "request-1", { status: "resolved", resolvedAt: ago(0) });
  };
  await pressKey(ctx, "Down");
  await pressKey(ctx, "Enter");
  await settle();
  expect(recorded(ctx, "respondUserInput")).toEqual([[CHILD.id, "request-1", { colour: "Green" }]]);
});

// --- stopping one subagent ------------------------------------------------------------------

/** A subagent Claude runs inside its own turn, listed and on the timeline. */
export async function addClaudeSubagent(
  ctx: TurnWorld,
  n: number,
  title: string,
  fields: Record<string, unknown> = {},
) {
  const { subagents } = await turns(ctx);
  const id = `claude-task-${n}`;
  const nativeTaskRef = { driver: "claudeAgent", nativeId: `toolu_${n}`, strength: "strong" };
  const shared = {
    origin: "provider_native",
    driver: "claudeAgent",
    providerInstanceId: "claudeAgent",
    childThreadId: `thread-claude-${n}`,
    status: "running",
    title,
    prompt: title,
    ...fields,
  };
  subagents.push(
    subagent(
      { id, title, child: `thread-claude-${n}` },
      { model: "claude-opus-4-7", ...shared, runId: currentRun(ctx), nativeTaskRef },
    ),
  );
  await addItem(ctx, "subagent", { ...shared, id: `card-${n}`, subagentId: id, result: null });
}

/** The MC records how a subagent ended, on the list and on its card. */
export async function subagentEnds(
  ctx: TurnWorld,
  n: number,
  status: string,
  result: string | null,
) {
  await setItem(ctx, `card-${n}`, { status, result, completedAt: ago(0) });
  await setSubagent(ctx, `claude-task-${n}`, {
    status,
    result,
    completedAt: ago(0),
    updatedAt: ago(0),
  });
}

/** The line of the timeline showing the subagent `title`. */
export const cardOf = (ctx: TurnWorld, title: string) =>
  shownLines(ctx).find((line) => line.startsWith("◈") && line.includes(title));

step("a subagent that HAL-C2 started is running", async (ctx: StateWorld) => {
  ctx.title = CHILD.title;
  ctx.columns = 130;
  await listChildThread(ctx);
  await startRun(ctx, 60);
  (await turns(ctx)).subagents.push(
    worker("task-1", { startedAt: ago(40) }),
    // A Codex subagent of the turn itself, and one that already ended.
    subagent(
      { id: "native", title: "Reader", child: "thread-reader" },
      {
        origin: "provider_native",
        childThreadId: null,
        runId: currentRun(ctx),
        nativeTaskRef: { driver: "codex", nativeId: "reader", strength: "strong" },
      },
    ),
    subagent(
      { id: "ended", title: "Docs", child: "thread-docs" },
      { status: "completed", result: "Docs read", completedAt: ago(10) },
    ),
  );
  await sync(ctx);
});

step("the user stops it from the thread's lineage", (ctx: StateWorld) =>
  stopFromPanel(ctx, ctx.title!),
);

step("its run is interrupted", (ctx: TurnWorld) => {
  // That thread's run, and nothing of the parent's.
  expect(recorded(ctx, "interrupt")).toEqual([[CHILD.id, `run-${CHILD.id}`]]);
  expect(recorded(ctx, "stopSubagent")).toEqual([]);
});

step(
  "the parent hears the interrupted result like any other finished subagent",
  async (ctx: TurnWorld) => {
    await setSubagent(ctx, "task-1", { status: "interrupted", completedAt: ago(0) });
    expect((await panelRow(ctx, CHILD.title)).stateLabel).toBe("Stopped");
    await settleRun(ctx, "completed", 60);
    await reportOf(ctx, "task-1", "cancelled", "Stopped by the user");
    expect(openThreadId(ctx)).toBe("t1");
    const row = shownLines(ctx).findLast((line) => line.includes(CHILD.title))!;
    expect(row).toContain("Stopped by the user");
    expect(await snapshot(ctx)).toContain("Stopped by the user");
  },
);

step("subagents the provider owns and settled subagents offer no stop", async (ctx: TurnWorld) => {
  const before = recorded(ctx, "interrupt").length;
  if (hostState(ctx, "mode") !== "agents") await openPanel(ctx);
  for (const title of ["Reader", "Docs"]) {
    await highlight(ctx, title);
    expect(await snapshot(ctx)).toContain("Enter open · Esc");
    expect(await snapshot(ctx)).not.toContain("c stop");
    // The key does nothing either.
    await pressKey(ctx, "c");
    await settle();
    expect(hostState(ctx, "select").open).toBe(false);
  }
  expect(recorded(ctx, "interrupt")).toHaveLength(before);
  expect(recorded(ctx, "stopSubagent")).toEqual([]);
});

step("a Claude run has two of its own subagents running", async (ctx: StateWorld) => {
  ctx.columns = 130;
  await listChildThread(ctx, [
    { id: "thread-claude-1", title: "Tax tests" },
    { id: "thread-claude-2", title: "Docs" },
  ]);
  const run = await startRun(ctx, 60);
  await addClaudeSubagent(ctx, 1, "Tax tests");
  await addClaudeSubagent(ctx, 2, "Docs");
  // A message the user queued behind the run.
  const queued = await startRun(ctx, 0, "queued");
  const { runs, messages } = await turns(ctx);
  Object.assign(
    runs.find((each) => each.id === queued)!,
    { queuePosition: 1 },
  );
  Object.assign(messages.at(-1)!, { text: "Then update the changelog" });
  await sync(ctx);
  ctx.stops = { "claude-task-1": () => subagentEnds(ctx, 1, "cancelled", null) };
  answerStops(ctx);
  expect((await turns(ctx)).subagents[0]!.runId).toBe(run);
});

step("the user stops one of them from the thread's lineage", (ctx: StateWorld) =>
  stopFromPanel(ctx, "Tax tests"),
);

step("that subagent reads as stopped", async (ctx: TurnWorld) => {
  // The one subagent of the one run, asked once.
  expect(recorded(ctx, "stopSubagent")).toEqual([["t1", "run-1", "claude-task-1"]]);
  expect((await panelRow(ctx, "Tax tests")).stateLabel).toBe("Stopped");
  expect(cardOf(ctx, "Tax tests")).toContain("Stopped");
});

step(
  "the Claude run, the other subagent and the thread's queued work keep going",
  async (ctx: TurnWorld) => {
    expect(recorded(ctx, "interrupt")).toEqual([]);
    expect((await panelRow(ctx, "Docs")).stateLabel).toBe("Working");
    expect(cardOf(ctx, "Docs")).toContain("Working");
    expect(hostState(ctx, "timeline").working).not.toBeNull();
    expect(await snapshot(ctx)).toContain("Then update the changelog");
  },
);

step("a Claude subagent finished without HAL-C2 hearing of it", async (ctx: StateWorld) => {
  ctx.title = "Tax tests";
  ctx.columns = 130;
  await listChildThread(ctx, [
    { id: "thread-claude-1", title: "Tax tests" },
    { id: "thread-claude-2", title: "Docs" },
  ]);
  await startRun(ctx, 60);
  await addClaudeSubagent(ctx, 1, "Tax tests");
  await addClaudeSubagent(ctx, 2, "Docs");
  const child = ownThread(ctx, { id: "thread-claude-1", title: "Tax tests" });
  ctx.child = child;
  await startRun(child, 50);
  // Claude answers the stop with how the task really ended.
  ctx.stops = {
    "claude-task-1": async () => {
      await addItem(child, "assistant_message", { text: "12 tests added" });
      await settleRun(child, "completed", 40);
      await subagentEnds(ctx, 1, "completed", "12 tests added");
    },
  };
  answerStops(ctx);
});

step("its card and thread read as finished with Claude's own outcome", async (ctx: StateWorld) => {
  expect(recorded(ctx, "stopSubagent")).toEqual([["t1", "run-1", "claude-task-1"]]);
  expect(await panelRow(ctx, "Tax tests")).toMatchObject({
    stateLabel: "Completed",
    activity: "12 tests added",
  });
  expect(cardOf(ctx, "Tax tests")).toMatch(/✓ Completed .*12 tests add/);
  expect(await snapshot(ctx)).not.toContain("Stopped");
  await openMember(ctx, "Tax tests", ctx.child!);
  expect(hostState(ctx, "timeline").working).toBeNull();
  expect(await snapshot(ctx)).toContain("12 tests added");
  await clickText(ctx, "Subagent of Thread one");
  await settle();
});

step("a stop Claude does not confirm is not shown as cancelled", async (ctx: StateWorld) => {
  await stopFromPanel(ctx, "Docs");
  expect(recorded(ctx, "stopSubagent").at(-1)).toEqual(["t1", "run-1", "claude-task-2"]);
  expect(hostState(ctx, "status")).toMatchObject({
    text: "Could not stop Docs: Claude did not confirm the stop",
    kind: "error",
  });
  expect((await panelRow(ctx, "Docs")).stateLabel).toBe("Working");
  expect(cardOf(ctx, "Docs")).toContain("Working");
});

// --- workflows --------------------------------------------------------------------------------

const epoch = (secondsAgo: number) => NOW_MS - secondsAgo * 1000;

type Member = Record<string, unknown> & { readonly label: string };
const PHASES = [
  { index: 0, title: "Find" },
  { index: 1, title: "Verify" },
];

/** A workflow Claude runs in the turn, as the subagent that carries its members. */
export async function startWorkflow(
  ctx: TurnWorld,
  members: ReadonlyArray<Member>,
  phases = PHASES,
) {
  // Room for every member's three lines.
  ctx.rows = 50;
  ctx.columns = 130;
  const agents = members.map((member, index) => ({
    index,
    phaseIndex: 0,
    childThreadId: `thread-member-${index}`,
    model: "claude-opus-4-7",
    state: "running",
    queuedAt: epoch(60),
    startedAt: epoch(60),
    ...member,
  }));
  await listChildThread(
    ctx,
    agents.map((agent) => ({ id: agent.childThreadId, title: agent.label })),
  );
  await startRun(ctx, 120);
  await addClaudeSubagent(ctx, 1, "Audit the cart", {
    childThreadId: null,
    workflow: { name: "audit", phases, agents },
  });
}

const workflowOf = async (ctx: TurnWorld) =>
  (await turns(ctx)).subagents[0]!.workflow as { agents: ReadonlyArray<Member> };

/** The MC records what became of the workflow's members. */
export const setMembers = async (
  ctx: TurnWorld,
  change: (member: Member) => Record<string, unknown>,
) => {
  const workflow = await workflowOf(ctx);
  await setSubagent(ctx, "claude-task-1", {
    workflow: {
      ...workflow,
      agents: workflow.agents.map((each) => ({ ...each, ...change(each) })),
    },
  });
};

/** Open a listed worker's thread with Enter, and let the MC stream it. */
export async function openMember(ctx: TurnWorld, title: string, thread: TurnWorld) {
  if (hostState(ctx, "mode") !== "agents") await openPanel(ctx);
  await highlight(ctx, title);
  await pressKey(ctx, "Enter");
  await settle();
  expect(openThreadId(ctx)).toBe(thread.thread!.id);
  await sync(thread);
}

/** A member's thread: the prompt the workflow gave it. */
export async function memberThread(ctx: TurnWorld, index: number, prompt: string) {
  const { agents } = await workflowOf(ctx);
  const thread = ownThread(ctx, { id: `thread-member-${index}`, title: agents[index]!.label });
  await startRun(thread, 60);
  Object.assign((await turns(thread)).messages.at(-1)!, { text: prompt });
  await sync(thread);
  return thread;
}

/** The MC ends a call it never heard of again with its member (claude/thread_runtime.ex). */
async function finishMember(ctx: TurnWorld, member: TurnWorld) {
  const { items } = await turns(member);
  items.forEach((item, index) => {
    if (item.status === "running")
      items[index] = { ...item, status: "interrupted", completedAt: ago(0) };
  });
  await settleRun(member, "completed", 60);
  await setMembers(ctx, ({ label }) =>
    label === member.thread!.title ? { state: "completed", completedAt: epoch(0) } : {},
  );
}

step("Claude runs a workflow with two phases", (ctx: TurnWorld) =>
  startWorkflow(ctx, [
    {
      label: "read cart",
      state: "completed",
      queuedAt: epoch(100),
      startedAt: epoch(100),
      completedAt: epoch(10),
      toolCalls: 4,
      totalTokens: 12_000,
    },
    { label: "read tax", startedAt: epoch(42), queuedAt: epoch(42), toolCalls: 1 },
    { label: "read docs", state: "queued", queuedAt: epoch(90), startedAt: undefined },
    { label: "check totals", state: "queued", phaseIndex: 1, startedAt: undefined },
  ]),
);

step(
  "the workflow shows each phase with its members, their status, counts and elapsed time",
  async (ctx: TurnWorld) => {
    const owner = await panelRow(ctx, "Audit the cart");
    // The phases, and how many of each one's members have ended.
    expect(owner.activity).toBe("Find 1/3 · Verify 0/1");
    // Its members follow it, phase by phase.
    expect(agentRows(ctx).map((row) => row.title.trim())).toEqual([
      "Audit the cart",
      "└ read cart",
      "└ read tax",
      "└ read docs",
      "└ check totals",
    ]);
    const done = await panelRow(ctx, "read cart");
    expect(done).toMatchObject({ stateLabel: "Completed", elapsed: "1m 30s" });
    expect(done.meta.replace("\n", " · ")).toBe(" · Find · 4 tool calls · 12k tokens");
    const busy = await panelRow(ctx, "read tax");
    expect(busy).toMatchObject({ stateLabel: "Working", elapsed: "42s" });
    expect(busy.meta.replace("\n", " · ")).toBe(" · Find · 1 tool call");
    const next = await panelRow(ctx, "check totals");
    expect(next).toMatchObject({ stateLabel: "Queued", meta: " · Verify" });
  },
);

step(
  "a queued member stays pending and its timer starts only when it starts running",
  async (ctx: TurnWorld) => {
    await aSecondPasses(ctx);
    expect((await panelRow(ctx, "read tax")).elapsed).toBe("43s");
    expect(await panelRow(ctx, "read docs")).toMatchObject({ stateLabel: "Queued", elapsed: "" });
    // The MC gives it a slot: its time runs from here, not from when it was queued.
    await setMembers(ctx, ({ label }) =>
      label === "read docs" ? { state: "running", startedAt: ctx.nowMs } : {},
    );
    expect(await panelRow(ctx, "read docs")).toMatchObject({
      stateLabel: "Working",
      elapsed: "0s",
    });
    await aSecondPasses(ctx);
    expect((await panelRow(ctx, "read docs")).elapsed).toBe("1s");
  },
);

step("opening a member shows its original prompt and its final answer", async (ctx: TurnWorld) => {
  const thread = await memberThread(ctx, 0, "Read the cart module and list its taxes");
  await addItem(thread, "assistant_message", { text: "Two taxes: VAT and city" });
  await settleRun(thread, "completed", 50);
  await openMember(ctx, "read cart", thread);
  const screen = await snapshot(ctx);
  expect(screen).toContain("Read the cart module and list its taxes");
  expect(screen).toContain("Two taxes: VAT and city");
});

step("Claude ran a workflow whose members have finished", async (ctx: TurnWorld) => {
  const ended = { state: "completed", completedAt: epoch(10) };
  await startWorkflow(ctx, [
    { ...ended, label: "read cart", effort: "high", speed: "fast" },
    { ...ended, label: "read tax", model: "claude-haiku-4-5", effort: "low", speed: "standard" },
  ]);
  await subagentEnds(ctx, 1, "completed", "Two taxes");
  await settleRun(ctx, "completed", 115);
});

step("each member shows the model, effort and speed it ran with", async (ctx: TurnWorld) => {
  expect(await panelRow(ctx, "read cart")).toMatchObject({
    stateLabel: "Completed",
    activity: "Opus 4.7 · high · fast",
  });
  expect(await panelRow(ctx, "read tax")).toMatchObject({
    stateLabel: "Completed",
    activity: "Haiku 4.5 · low · standard",
  });
});

step("a Claude workflow has more members than it runs at once", (ctx: TurnWorld) =>
  startWorkflow(ctx, [
    { label: "read cart" },
    { label: "read tax" },
    // The MC may already carry a start for one still waiting: it is not one.
    { label: "read docs", state: "queued" },
    { label: "read rates", state: "queued", startedAt: undefined },
  ]),
);

step("the members still waiting show as queued, with no running timer", async (ctx: TurnWorld) => {
  for (const elapsed of ["1m 00s", "1m 01s"]) {
    for (const title of ["read cart", "read tax"])
      expect(await panelRow(ctx, title)).toMatchObject({ stateLabel: "Working", elapsed });
    for (const title of ["read docs", "read rates"])
      expect(await panelRow(ctx, title)).toMatchObject({ stateLabel: "Queued", elapsed: "" });
    await aSecondPasses(ctx);
  }
});

step(
  "a Claude workflow member waited 2 minutes to start and then worked for 1 minute",
  (ctx: TurnWorld) =>
    startWorkflow(ctx, [
      { label: "read cart", queuedAt: epoch(180), startedAt: epoch(60) },
      { label: "read tax" },
    ]),
);

step("the member finishes", (ctx: TurnWorld) =>
  setMembers(ctx, ({ label }) =>
    label === "read cart" ? { state: "completed", completedAt: epoch(0) } : {},
  ),
);

step(
  "the lineage shows it finished 3 minutes after it was queued, when it last reported progress",
  async (ctx: TurnWorld) => {
    await openPanel(ctx);
    // Two minutes waiting and one working; its time stands from then on.
    for (let second = 0; second < 2; second += 1) {
      const row = await panelRow(ctx, "read cart");
      expect(row).toMatchObject({ stateLabel: "Completed", elapsed: "1m 00s" });
      expect(row.meta).toStartWith(" · waited 2m 00s");
      await aSecondPasses(ctx);
    }
    expect((await panelRow(ctx, "read tax")).elapsed).toBe("1m 02s");
  },
);

step(
  "a member that is retried does not keep its first attempt's finish time",
  async (ctx: TurnWorld) => {
    // claude_subagents_steps.exs: a retry is queued and started anew, with no end.
    await setMembers(ctx, ({ label }) =>
      label === "read cart"
        ? {
            state: "running",
            attempt: 2,
            queuedAt: ctx.nowMs,
            startedAt: ctx.nowMs,
            completedAt: undefined,
          }
        : {},
    );
    await aSecondPasses(ctx);
    const row = await panelRow(ctx, "read cart");
    expect(row).toMatchObject({ stateLabel: "Working", elapsed: "1s" });
    expect(row.meta).not.toContain("waited");
  },
);

const runningWorkflow = (ctx: TurnWorld) =>
  startWorkflow(ctx, [{ label: "read cart" }, { label: "read tax" }]);

step("Claude runs a workflow with members still running", async (ctx: StateWorld) => {
  await runningWorkflow(ctx);
  const threads = [
    await memberThread(ctx, 0, "Read the cart module"),
    await memberThread(ctx, 1, "Read the tax module"),
  ];
  ctx.members = threads;
  ctx.stops = {
    "claude-task-1": async () => {
      for (const thread of threads) await settleRun(thread, "cancelled", 60);
      await setMembers(ctx, () => ({ state: "cancelled", completedAt: epoch(0) }));
      await subagentEnds(ctx, 1, "cancelled", null);
    },
  };
  answerStops(ctx);
});

step("the user stops the workflow from the thread's lineage", (ctx: StateWorld) =>
  stopFromPanel(ctx, "Audit the cart"),
);

step("every member and its thread read as stopped", async (ctx: StateWorld) => {
  expect(recorded(ctx, "stopSubagent")).toEqual([["t1", "run-1", "claude-task-1"]]);
  expect(recorded(ctx, "interrupt")).toEqual([]);
  for (const title of ["Audit the cart", "read cart", "read tax"])
    expect((await panelRow(ctx, title)).stateLabel).toBe("Stopped");
  for (const thread of ctx.members!) {
    const { title } = thread.thread!;
    await openMember(ctx, title, thread);
    expect(hostState(ctx, "timeline").working).toBeNull();
    // The thread's own header says it.
    expect(await snapshot(ctx)).toMatch(new RegExp(`│ ${title} +Stopped`));
    await clickText(ctx, "Subagent of Thread one");
    await settle();
  }
});

step(
  "a user who may not operate the thread sees the workflow's timers but no stop",
  async (ctx: TurnWorld) => {
    // The same workflow at work again, seen by a client that may only read.
    await setMembers(ctx, () => ({ state: "running", completedAt: undefined }));
    await setSubagent(ctx, "claude-task-1", { status: "running", completedAt: null });
    ctx.fake!.override("getSessionScopes", async () => ["orchestration:read"]);
    // Close the panel and open it as that client does.
    if (hostState(ctx, "mode") !== "agents") await openPanel(ctx);
    await pressKey(ctx, "Ctrl+X");
    await pressKey(ctx, "a");
    expect(await snapshot(ctx)).not.toContain("Agents · ");
    await openPanel(ctx);
    await highlight(ctx, "Audit the cart");
    const before = (await panelRow(ctx, "read tax")).elapsed;
    await aSecondPasses(ctx);
    expect((await panelRow(ctx, "read tax")).elapsed).not.toBe(before);
    expect(await snapshot(ctx)).not.toContain("c stop");
    const asked = recorded(ctx, "stopSubagent").length;
    await pressKey(ctx, "c");
    await settle();
    expect(hostState(ctx, "select").open).toBe(false);
    expect(recorded(ctx, "stopSubagent")).toHaveLength(asked);
  },
);

step("Claude runs a workflow with a member still running", async (ctx: StateWorld) => {
  await runningWorkflow(ctx);
  ctx.child = await memberThread(ctx, 0, "Read the cart module");
});

step("the member has written part of its answer", async (ctx: StateWorld) => {
  await addItem(ctx.child!, "assistant_message", {
    id: "answer",
    text: "Two taxes",
    streaming: true,
    status: "running",
  });
  await openMember(ctx, "read cart", ctx.child!);
});

const answers = (ctx: TurnWorld) =>
  itemsOf(ctx, "message").map((item) => linesOf(item).join("\n").trim());

step("the member's thread shows the answer so far after its prompt", async (ctx: TurnWorld) => {
  const [prompt, answer] = answers(ctx);
  expect(prompt).toContain("Read the cart module");
  expect(answer).toContain("Two taxes");
  const screen = await snapshot(ctx);
  expect(screen.indexOf("Read the cart module")).toBeLessThan(screen.indexOf("Two taxes"));
});

step("the answer so far grows as the member writes more", async (ctx: StateWorld) => {
  await setItem(ctx.child!, "answer", { text: "Two taxes: VAT and" });
  expect(await snapshot(ctx)).toContain("Two taxes: VAT and");
  expect(answers(ctx)).toHaveLength(2);
});

step(
  "when the member finishes, its final answer takes the place of the answer so far",
  async (ctx: StateWorld) => {
    await setItem(ctx.child!, "answer", {
      text: "The cart has two taxes.",
      streaming: false,
      status: "completed",
    });
    await settleRun(ctx.child!, "completed", 60);
    const screen = await snapshot(ctx);
    expect(screen).toContain("The cart has two taxes.");
    expect(screen).not.toContain("Two taxes: VAT and");
    expect(answers(ctx)).toHaveLength(2);
  },
);

// --- compactions ------------------------------------------------------------------------------

step("a finished turn compacted the context twice", async (ctx: TurnWorld) => {
  await startRun(ctx, 60);
  for (const n of [1, 2]) {
    await addCommand(ctx, n);
    await addItem(ctx, "compaction", { driver: "claudeAgent" });
  }
  await addCommand(ctx, 3);
  await addItem(ctx, "assistant_message", { text: "Tax added." });
  await settleRun(ctx, "completed", 50);
});

step("the turn is collapsed", async (ctx: TurnWorld) => {
  expect(linesOf(lastOf(ctx, "fold"))[0]).toStartWith("▸ ");
  expect(await snapshot(ctx)).not.toContain("bun test cart-");
});

const COMPACTED = "Context compacted";
const markers = (text: string) => text.split(COMPACTED).length - 1;

step("the turn shows one {string} marker", async (ctx: TurnWorld, marker: string) => {
  expect(marker).toBe(COMPACTED);
  expect(markers(await snapshot(ctx))).toBe(1);
});

step("expanding it shows both where they happened", async (ctx: TurnWorld) => {
  await clickText(ctx, linesOf(lastOf(ctx, "fold"))[0]!.slice(2));
  await settle();
  const earlier = shownLines(ctx).find((line) => line.includes("previous tool call"));
  if (earlier) await clickText(ctx, earlier.trim());
  const seen = shownLines(ctx).flatMap((line) => /Context compacted|cart-\d/.exec(line)?.[0] ?? []);
  expect(seen).toEqual(["cart-1", COMPACTED, "cart-2", COMPACTED, "cart-3"]);
  expect(markers(await snapshot(ctx))).toBe(2);
});

step(
  "the user sent a queued message now while the context was compacting",
  async (ctx: TurnWorld) => {
    await startRun(ctx, 30);
    Object.assign((await turns(ctx)).messages.at(-1)!, { text: "/compact" });
    await addItem(ctx, "compaction", {
      id: "compaction",
      driver: "claudeAgent",
      status: "running",
    });
    expect(await snapshot(ctx)).toContain("Compacting for");
    // Send now stops the compaction's run and starts the message's (thread_runtime.ex).
    await addItem(ctx, "run_interrupt_request", { message: "Interrupt requested" });
    await setItem(ctx, "compaction", { status: "cancelled", title: "Context compaction stopped" });
    await addItem(ctx, "run_interrupt_result", { message: "Run interrupted" });
    await settleRun(ctx, "interrupted", 10);
    await startRun(ctx, 5);
  },
);

/** Every line of the timeline, with the settled turns' folds and the groups in them opened. */
async function unfolded(ctx: TurnWorld) {
  const closed = () => shownLines(ctx).find((line) => line.startsWith("▸ "));
  for (let label = closed(); label; label = closed()) {
    const before = shownLines(ctx);
    await clickText(ctx, label);
    // Each click opens one, so this ends.
    expect(shownLines(ctx)).not.toEqual(before);
  }
  return shownLines(ctx);
}

step("the timeline marks {string} once", async (ctx: TurnWorld, marker: string) => {
  // Folded and opened alike.
  expect((await snapshot(ctx)).split(marker)).toHaveLength(2);
  expect((await unfolded(ctx)).filter((line) => line.includes(marker))).toHaveLength(1);
});

step("no {string} row is shown for the compaction", async (ctx: TurnWorld, words: string) => {
  const lines = await unfolded(ctx);
  expect(lines.filter((line) => line.includes(words) || /interrupt/i.test(line))).toEqual([]);
  expect(await snapshot(ctx)).not.toContain(words);
});

// --- subagents a finished turn leaves working -------------------------------------------------

/** A subagent of the turn that goes on after it, listed and on its card. */
async function leaveWorking(ctx: TurnWorld, names: ReadonlyArray<string>, startedSecondsAgo = 40) {
  const { subagents } = await turns(ctx);
  const ids = names.map((title, index) => ({ id: `thread-left-${index}`, title }));
  await listChildThread(ctx, ids);
  await startRun(ctx, 120);
  for (const [index, { id, title }] of ids.entries()) {
    subagents.push(
      subagent(
        { id: `left-${index}`, title, child: id },
        { startedAt: ago(startedSecondsAgo), updatedAt: ago(20 - index) },
      ),
    );
    await addItem(ctx, "subagent", {
      ...SUBAGENT,
      id: `card-${index}`,
      subagentId: `left-${index}`,
      childThreadId: id,
      title,
      prompt: title,
      status: "running",
      result: null,
    });
  }
  await addItem(ctx, "assistant_message", { text: "They are on it." });
  await settleRun(ctx, "completed", 90);
  // The turn's end leaves its subagents working.
  for (const index of ids.keys())
    await setItem(ctx, `card-${index}`, { status: "running", completedAt: null });
}

const leftIndex = async (ctx: TurnWorld, title: string) =>
  (await turns(ctx)).subagents.findIndex((agent) => agent.title === title);

/** The MC records what a left subagent says, or that it ended. */
async function setLeft(ctx: TurnWorld, title: string, fields: Record<string, unknown>) {
  const index = await leftIndex(ctx, title);
  await setSubagent(ctx, `left-${index}`, { updatedAt: ago(0), ...fields });
  await setItem(ctx, `card-${index}`, fields);
}

const backgroundLine = async (ctx: TurnWorld) => {
  const [first, ...rest] = lastOf(ctx, "background").lines;
  expect(rest).toEqual([]);
  const text = plain(first!.text);
  expect(await snapshot(ctx)).toContain(text);
  return text;
};

step(
  "the turn finished and left the subagents {string}, {string} and {string} working",
  (ctx: TurnWorld, ...names: string[]) => leaveWorking(ctx, names),
);

step(
  "the subagent {string} reports {string}",
  async (ctx: TurnWorld, title: string, progress: string) => {
    // Another said something before it.
    const other = (await turns(ctx)).subagents.find((agent) => agent.title !== title)!;
    await setLeft(ctx, other.title as string, { progress: "writing tests", updatedAt: ago(3) });
    await setLeft(ctx, title, { progress });
  },
);

step("the background work line reads {string}", async (ctx: TurnWorld, title: string) => {
  expect(await backgroundLine(ctx)).toStartWith(`◌ ${title} · `);
});

step("it describes {string}", async (ctx: TurnWorld, about: string) => {
  expect(await backgroundLine(ctx)).toEndWith(` · ${about}`);
});

step(
  "the turn finished and left the subagent {string} working for 40 seconds",
  async (ctx: TurnWorld, title: string) => {
    await leaveWorking(ctx, [title], 40);
    await setLeft(ctx, title, { progress: "Running bun test cart" });
  },
);

step(
  "the background work line says what {string} is doing and that it has run 40s",
  async (ctx: TurnWorld, title: string) => {
    expect(await backgroundLine(ctx)).toBe(`◌ Waiting on ${title} · 40s · Running bun test cart`);
    // Its time goes on, a second at a time.
    await aSecondPasses(ctx);
    expect(await backgroundLine(ctx)).toBe(`◌ Waiting on ${title} · 41s · Running bun test cart`);
  },
);

step("the user opens it from the line", async (ctx: TurnWorld) => {
  await clickText(ctx, "Waiting on");
  await settle();
});

step("the thread of {string} opens", async (ctx: TurnWorld, title: string) => {
  expect(openThreadId(ctx)).toBe("thread-left-0");
  expect(hostState(ctx, "page").title).toBe(title);
});

step("the user stops it from the line", async (ctx: TurnWorld) => {
  await clickText(ctx, "Subagent of Thread one");
  await settle();
  expect(openThreadId(ctx)).toBe("t1");
  await clickText(ctx, "■ Stop");
  await settle();
  await confirmStop(ctx, "Tax tests");
});

step("a user who may only read the thread stops it from the line", async (ctx: TurnWorld) => {
  // This client never opened the agents panel, which reads what it may do.
  ctx.fake!.override("getSessionScopes", async () => ["orchestration:read"]);
  await clickText(ctx, "■ Stop");
  await settle();
});

step("they are told so and {string} keeps working", async (ctx: TurnWorld, title: string) => {
  expect(hostState(ctx, "select").open).toBe(false);
  // The status line cuts it at this width.
  expect(await snapshot(ctx)).toContain("This client may only read the");
  expect(recorded(ctx, "interrupt")).toEqual([]);
  expect(await backgroundLine(ctx)).toContain(title);
});

step("the line goes away once {string} stops", async (ctx: TurnWorld, title: string) => {
  // Its own run alone, and the line stays while it still works.
  expect(recorded(ctx, "interrupt")).toEqual([["thread-left-0", "run-thread-left-0"]]);
  expect(await backgroundLine(ctx)).toContain(title);
  await setLeft(ctx, title, { status: "interrupted", completedAt: ago(0) });
  expect(itemsOf(ctx, "background")).toEqual([]);
  expect(await snapshot(ctx)).not.toContain("Waiting on");
});

step("the agent started the subagent {string} in a turn", async (ctx: TurnWorld, title: string) => {
  await startRun(ctx, 60);
  await addCommand(ctx, 1);
  await addItem(ctx, "subagent", {
    ...SUBAGENT,
    id: "card",
    title,
    status: "running",
    result: null,
  });
});

step(
  "the turn settles and folds while {string} is still working",
  async (ctx: TurnWorld, _title: string) => {
    await addItem(ctx, "assistant_message", { text: "Tax tests are on their way." });
    await settleRun(ctx, "completed", 50);
    await setItem(ctx, "card", { status: "running", completedAt: null });
    expect(linesOf(lastOf(ctx, "fold"))[0]).toStartWith("▸ ");
  },
);

step(
  "the card of {string} is shown outside the folded turn",
  async (ctx: TurnWorld, title: string) => {
    expect(cardOf(ctx, title)).toContain("Working");
    const screen = await snapshot(ctx);
    expect(screen).toContain(cardOf(ctx, title)!);
    // The rest of the turn's work is folded.
    expect(screen).not.toContain("bun test cart-1");
  },
);

step("{string} finishes", async (ctx: StateWorld, title: string) => {
  const member = ctx.members?.find(({ thread }) => thread!.title === title);
  if (member) return finishMember(ctx, member);
  await setItem(ctx, "card", {
    status: "completed",
    result: "12 tests added",
    completedAt: DateTime.makeUnsafe(new Date(NOW_MS)),
  });
});

step("its card folds with the turn", async (ctx: TurnWorld) => {
  expect(cardOf(ctx, CHILD.title)).toBeUndefined();
  expect(await snapshot(ctx)).not.toContain("12 tests added");
  // It is in the fold, as the rest of the turn's work.
  await clickText(ctx, linesOf(lastOf(ctx, "fold"))[0]!.slice(2));
  expect(await subagentRow(ctx)).toContain("12 tests added");
});
