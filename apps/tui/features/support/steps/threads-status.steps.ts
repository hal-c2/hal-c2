// threads/unread-and-status.feature: what a thread says it is doing, for how long, and whether
// the user has seen it. The rows are the MC's (HalC2.Projection.Shell) read through the client's
// own adapter, and the open thread is the MC's projection of it (turnWorld.ts). What the user has
// seen is `lastVisitedAt` on the row, which every device writes with `thread.visit`.
import { expect } from "bun:test";
import type { OrchestrationV2ShellSnapshot } from "@hal-c2/contracts";

import { presentTuiShell } from "../../../src/orchestrationV2Adapter.ts";
import { threadKey, type TuiSidebarState } from "../../../src/host/sidebarState.ts";
import { resolveThreadStatus } from "../../../src/theme.ts";
import { step } from "../../steps.ts";
import { addThread, change, env, flush, threadNamed, ui, type EnvThread } from "../environment.ts";
import { shell, thread as baseThread } from "../fakeClient.ts";
import {
  chooseMenuItem,
  contextMenu,
  listedRow,
  openMenu,
  openWorking,
  rename,
  selectThread,
} from "../threadUi.ts";
import { hostState, plain, recorded } from "../threadWorld.ts";
import {
  linesOf,
  lastOf,
  NOW_MS,
  projection,
  settleRun,
  startRun,
  sync,
  time,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { advance, clickObject, settle, snapshot, type World } from "../world.ts";
import { expectRowReads } from "./threads.steps.ts";
import { ago, mcRow } from "./threads-lifecycle.steps.ts";
import { workingRow } from "./timeline-streaming.steps.ts";

type Fields = Partial<Record<string, unknown>>;

export interface StatusWorld extends TurnWorld {
  /** The thread the scenario is about. */
  about?: string;
}

/** The thread the user looks at while the others work. */
const VIEWED = "Notes";
const BUILD = "Build search";
const MINUTE = 60;

const sinceIso = (ctx: World, seconds: number) =>
  new Date(ctx.nowMs! - seconds * 1000).toISOString();

/** Send the MC's rows of these threads, each with what the snapshot makes of the others. */
export function sendRows(
  ctx: World,
  rows: ReadonlyArray<readonly [title: string, fields: Fields]>,
): void {
  change(ctx, () => {
    const threads = rows.map(([title, fields]) =>
      mcRow(ctx, title, {
        lineage: { rootThreadId: "", parentThreadId: null, relationshipToParent: null },
        ...fields,
      }),
    );
    const shown = presentTuiShell({
      snapshotSequence: 1,
      projects: [],
      threads,
      archivedThreads: [],
    } as unknown as OrchestrationV2ShellSnapshot).threads;
    rows.forEach(([title], index) => {
      const thread = threadNamed(ctx, title);
      const environmentThreads = env(ctx).threads;
      environmentThreads[environmentThreads.indexOf(thread)] = {
        ...(shown[index] as unknown as EnvThread),
        createdAt: thread.createdAt,
      };
    });
  });
}

/** The thread is listed; the feature's own Background may have it already. */
function list(ctx: World, title: string) {
  if (!env(ctx).threads.some((thread) => thread.title === title)) addThread(ctx, title);
}

/**
 * The user has another thread open before these are listed: the client opens the newest thread
 * when it starts, which is a visit.
 */
export async function lookElsewhere(ctx: World, ...titles: string[]) {
  change(ctx, () => list(ctx, VIEWED));
  await ui(ctx);
  await flush(ctx);
  await selectThread(ctx, VIEWED);
  await showOpenThread(ctx, VIEWED);
  for (const title of titles) list(ctx, title);
}

/** The MC answers the client's read of the thread it opened. */
async function showOpenThread(ctx: World, title: string) {
  const { id } = threadNamed(ctx, title);
  ctx.fake!.emitThread({ ...baseThread(), id, title } as never);
  await settle(ctx);
}

/** Let time pass as the clock and the client's own timer do. */
async function pass(ctx: World, seconds: number) {
  ctx.nowMs! += seconds * 1000;
  const { refreshInMs } = hostState(ctx, "clock");
  expect(refreshInMs).toBeGreaterThan(0);
  await advance(ctx, Math.max(refreshInMs, seconds * 1000));
  await settle(ctx);
}

export const idleRun = (ctx: World, endedSecondsAgo: number): Fields => ({
  latestRunRequestedAt: ago(ctx, endedSecondsAgo + 5 * MINUTE),
  latestRunStartedAt: ago(ctx, endedSecondsAgo + 5 * MINUTE),
  latestRunCompletedAt: ago(ctx, endedSecondsAgo),
  activeRunId: null,
  activityRunStatus: null,
  status: "completed",
  updatedAt: ago(ctx, endedSecondsAgo),
});

// --- How long it has been working ---------------------------------------------------------------

step(
  "an agent started working in {string} {int} seconds ago",
  (ctx: StatusWorld, title: string, seconds: number) => {
    list(ctx, title);
    sendRows(ctx, [
      [title, { latestRunStartedAt: ago(ctx, seconds), activityRunStartedAt: ago(ctx, seconds) }],
    ]);
    ctx.about = title;
  },
);

step("a second later it reads {string}", async (ctx: StatusWorld, label: string) => {
  // Its own timer: no row comes from the MC.
  expect(hostState(ctx, "clock").refreshInMs).toBeLessThanOrEqual(1000);
  await pass(ctx, 1);
  await expectRowReads(ctx, ctx.about!, label);
});

/** The open thread's row, as HalC2.Projection.Shell makes it from the same runs. */
export async function syncRow(ctx: StatusWorld, fields: Fields = {}) {
  const fixture = await turns(ctx);
  const runs = fixture.runs.filter((run) => run.status !== "queued");
  const run = runs.at(-1)!;
  const active = run.completedAt === null;
  const typed = fixture.messages.filter((message) => message.createdBy === "user");
  const row = {
    ...projection(ctx).thread,
    pullRequests: [],
    latestRunId: run.id,
    latestRunRequestedAt: run.requestedAt,
    latestRunStartedAt: run.startedAt,
    latestRunCompletedAt: run.completedAt,
    activeRunId: active ? run.id : null,
    activityRunStatus: active ? run.status : null,
    activityRunStartedAt: active ? run.startedAt : null,
    status: run.status,
    pendingRuntimeRequest: null,
    latestUserMessageAt: fixture.messages.at(-1)!.createdAt,
    latestUserAuthoredMessageAt: typed.at(-1)!.createdAt,
    hasActionableProposedPlan: false,
    ...fields,
  };
  const { threads } = presentTuiShell({
    snapshotSequence: 1,
    projects: [],
    threads: [row],
    archivedThreads: [],
  } as unknown as OrchestrationV2ShellSnapshot);
  ctx.fake!.emitShell(shell(threads as never));
  await settle(ctx);
}

/** What the open thread and its row both say it has been working for. */
async function expectWorkingFor(ctx: StatusWorld, time: string) {
  expect(await workingRow(ctx)).toBe(`● Working for ${time}`);
  await expectRowReads(ctx, ctx.thread!.title, `Working ${time}`);
}

step("a thread has been running for 30 minutes", async (ctx: StatusWorld) => {
  await startRun(ctx, 30 * MINUTE);
  await syncRow(ctx);
  await expectWorkingFor(ctx, "30m");
});

step("a background command finishes and wakes the agent", async (ctx: StatusWorld) => {
  // The turn ended to wait on the command, and its end starts another run
  // (claude/thread_runtime.ex wake).
  await settleRun(ctx, "completed", 28 * MINUTE);
  await syncRow(ctx, { pendingBackgroundTasks: [{ taskId: "shell-1", awaited: true }] });
  await expectRowReads(ctx, ctx.thread!.title, "Waiting 2m");
  await startRun(ctx, 5);
  Object.assign((await turns(ctx)).messages.at(-1)!, {
    text: "Background task completed.",
    createdBy: "agent",
    creationSource: "provider",
    notification: {
      source: { kind: "background_task" },
      outcome: "completed",
      summary: "Background command finished",
    },
  });
  await sync(ctx);
  await syncRow(ctx);
});

step("the Working timer keeps counting from the original start", async (ctx: StatusWorld) => {
  await expectWorkingFor(ctx, "30m");
});

step(
  "a thread has been working for 2 minutes and the agent queued a continuation behind it",
  async (ctx: StatusWorld) => {
    await startRun(ctx, 2 * MINUTE);
    await startRun(ctx, 60, "queued");
    Object.assign((await turns(ctx)).messages.at(-1)!, {
      text: "Go on with the second half.",
      createdBy: "agent",
      creationSource: "mcp",
    });
    await sync(ctx);
    await syncRow(ctx);
    await expectWorkingFor(ctx, "2m");
  },
);

step("the continuation starts on its own", async (ctx: StatusWorld) => {
  const [first, next] = (await turns(ctx)).runs;
  Object.assign(first!, { status: "completed", completedAt: time(NOW_MS - 2_000) });
  Object.assign(next!, { status: "running", startedAt: time(NOW_MS - 1_000) });
  await sync(ctx);
  await syncRow(ctx);
});

step("the Working timer keeps counting from when the work started", (ctx: StatusWorld) =>
  expectWorkingFor(ctx, "2m"),
);

step(
  "a message the user sends to an idle thread starts a fresh timer",
  async (ctx: StatusWorld) => {
    await settleRun(ctx, "completed", 58);
    await syncRow(ctx);
    expect(hostState(ctx, "timeline").working).toBeNull();
    await startRun(ctx, 3);
    await syncRow(ctx);
    await expectWorkingFor(ctx, "3s");
  },
);

// --- A subagent that waits on the user ------------------------------------------------------------

const CHILD = "Write the index";
const GRANDCHILD = "Check the index";

const REQUESTS: Record<string, { ask: Fields; row: string; button: string }> = {
  "is waiting for an approval": {
    ask: { kind: "command" },
    row: "A subagent needs approval",
    button: "[Review]",
  },
  "is waiting for a secret": {
    ask: { kind: "user_input", secret: true },
    row: "A subagent needs an answer",
    button: "[Answer]",
  },
};

interface ChildWorld extends StatusWorld {
  waits?: string;
}

/** The delegated family at work; `asking` is the subagent that asks the user something. */
function sendFamily(ctx: ChildWorld, asking: string | null, build: Fields = {}) {
  const request = {
    pendingRuntimeRequest: {
      id: "request-1",
      ...REQUESTS[ctx.waits!]!.ask,
      createdAt: ago(ctx, 1),
    },
  };
  const child = (title: string, parent: string): Fields => ({
    lineage: {
      rootThreadId: threadNamed(ctx, BUILD).id,
      parentThreadId: threadNamed(ctx, parent).id,
      relationshipToParent: "subagent",
    },
    ...(asking === title ? request : {}),
  });
  sendRows(ctx, [
    [BUILD, build],
    [CHILD, child(CHILD, BUILD)],
    [GRANDCHILD, child(GRANDCHILD, CHILD)],
  ]);
}

step(
  /^"Build search" delegated a task whose subagent, or its own subagent, (is waiting for .+)$/,
  async (ctx: ChildWorld, waits: string) => {
    ctx.waits = waits;
    await lookElsewhere(ctx, BUILD, CHILD, GRANDCHILD);
    sendFamily(ctx, null);
    await flush(ctx);
    await openWorking(ctx);
    await expectRowReads(ctx, BUILD, "Working 59s");
    sendFamily(ctx, GRANDCHILD);
    await flush(ctx);
  },
);

step(
  "the row for {string} reads {string} instead of {string}",
  async (ctx: ChildWorld, title: string, word: string, instead: string) => {
    for (const asking of [GRANDCHILD, CHILD]) {
      sendFamily(ctx, asking);
      await flush(ctx);
      await expectRowReads(ctx, title, word);
      expect(listedRow(ctx, title)!.thread.statusLabel).not.toContain(instead);
      // Only the thread that delegated has a row to say it on.
      expect(listedRow(ctx, CHILD)).toBeUndefined();
      expect(listedRow(ctx, GRANDCHILD)).toBeUndefined();
    }
  },
);

step(
  "the user is alerted {string} for {string}",
  async (ctx: ChildWorld, title: string, thread: string) => {
    expect(hostState(ctx, "notifications").items).toEqual([
      expect.objectContaining({ title, description: thread }),
    ]);
    expect(await snapshot(ctx)).toContain(title);
  },
);

step(
  "the composer of {string} offers to open the subagent's request",
  async (ctx: ChildWorld, title: string) => {
    const { row, button } = REQUESTS[ctx.waits!]!;
    await selectThread(ctx, title);
    await showOpenThread(ctx, title);
    const screen = await snapshot(ctx);
    expect(screen).toContain(row);
    expect(screen).toContain(button);
    await clickObject(ctx, "composerChildRequestOpen");
    await settle(ctx);
    expect(hostState(ctx, "page")).toMatchObject({
      kind: "thread",
      key: threadKey(threadNamed(ctx, CHILD).id),
    });
    // The subagent's own thread is where it is answered; it offers no way to itself.
    await showOpenThread(ctx, CHILD);
    expect(hostState(ctx, "composer").childRequest).toBeNull();
  },
);

step(
  "{string} cannot be snoozed, and wakes if it was snoozed",
  async (ctx: ChildWorld, title: string) => {
    const snoozeOf = () =>
      contextMenu(ctx)!.rows.find((row) => row.kind === "item" && row.id === "snooze");
    await openMenu(ctx, title);
    expect(snoozeOf()).toMatchObject({ disabled: true });
    ctx.host!.dispatch("overlay.cancel", null);
    // A snooze from before it was asked: the thread is on the shelf until the request comes.
    const snoozed = {
      snoozedUntil: ago(ctx, -60 * MINUTE),
      snoozedAt: ago(ctx, 10 * MINUTE),
    };
    sendFamily(ctx, null, { ...idleRun(ctx, 20 * MINUTE), ...snoozed });
    await flush(ctx);
    expect(await section(ctx, title)).toBe("snoozed");
    sendFamily(ctx, CHILD, { ...idleRun(ctx, 20 * MINUTE), ...snoozed });
    await flush(ctx);
    expect(await section(ctx, title)).toBe("active");
  },
);

/** The part of the list a thread is in; a folded shelf lists nothing, so it is unfolded. */
async function section(ctx: World, title: string): Promise<string | undefined> {
  const header = (hostState(ctx, "sidebar") as TuiSidebarState).rows.find(
    (row) => row.kind === "section" && row.section === "snoozed",
  );
  if (header?.kind === "section" && !header.expanded) {
    ctx.host!.dispatch("sidebar.section.toggle", { section: "snoozed" });
    await flush(ctx);
  }
  const list = hostState(ctx, "sidebar") as TuiSidebarState;
  return (["active", "working", "snoozed", "settled"] as const).find((name) =>
    list[name].some((thread) => thread.title === title),
  );
}

// --- Work left running ------------------------------------------------------------------------------

step(
  "an agent ended its turn leaving only a background shell running",
  async (ctx: StatusWorld) => {
    env(ctx).visitedTracking = true;
    await lookElsewhere(ctx, BUILD);
    sendRows(ctx, [
      [
        BUILD,
        {
          ...idleRun(ctx, MINUTE),
          lastVisitedAt: ago(ctx, 2 * MINUTE),
          // It holds nothing (BackgroundWork.holding), so it is only listed as running.
          pendingBackgroundTasks: [],
          runningBackgroundTasks: [
            { taskId: "shell-1", taskType: "local_bash", description: "bun run dev" },
          ],
        },
      ],
    ]);
    await flush(ctx);
  },
);

step("the user is in another thread", (ctx: StatusWorld) => {
  expect(hostState(ctx, "page")).toMatchObject({ key: threadKey(threadNamed(ctx, VIEWED).id) });
});

step("its row reads Done and unread, not Waiting", async (ctx: StatusWorld) => {
  await expectRowReads(ctx, BUILD, "Done");
  expect(listedRow(ctx, BUILD)!.thread).toMatchObject({ statusLabel: "Done", unread: true });
});

const DEV_SERVER = "bun run dev";

/** The agent's session lists what still runs once its turn is over. */
export async function leaveRunning(ctx: StatusWorld, tasks: ReadonlyArray<Fields>) {
  const fixture = await turns(ctx);
  fixture.thread = { ...fixture.thread, activeProviderThreadId: "provider-thread-1" };
  fixture.providerThreads = [
    {
      id: "provider-thread-1",
      driver: "claude",
      providerInstanceId: "claude",
      providerSessionId: null,
      nativeThreadRef: null,
      status: "idle",
      pendingBackgroundTasks: tasks,
      createdAt: time(NOW_MS - 3_600_000),
      updatedAt: time(NOW_MS),
    },
  ];
  await sync(ctx);
}

// --- A goal that stopped ---------------------------------------------------------------------------

const headerWord = (ctx: StatusWorld) =>
  plain(hostState(ctx, "timeline").header.right.text).split(" · ")[0];

step(
  /^no run is active and the thread's goal is (\w+)$/,
  async (ctx: StatusWorld, status: string) => {
    await startRun(ctx, 60);
    await settleRun(ctx, "completed", 20);
    const goal = async (now: string, row: Fields) => {
      await leaveRunning(ctx, []);
      const [provider] = ctx.turns!.providerThreads as unknown as [Fields];
      provider!.goal = { objective: "Ship the fix", status: now };
      await sync(ctx);
      await syncRow(ctx, row);
    };
    // The MC's row says nothing of a goal that goes on.
    await goal("active", {});
    expect(listedRow(ctx, ctx.thread!.title)!.thread.statusLabel).toBeNull();
    expect(headerWord(ctx)).toBe("Idle");
    await goal(status, { goalStatus: status });
  },
);

step("the thread's last run failed and its goal is blocked", async (ctx: StatusWorld) => {
  await startRun(ctx, 60);
  await settleRun(ctx, "failed", 20);
  await syncRow(ctx, { goalStatus: "blocked", lastVisitedAt: null });
});

step("the user has seen the failure", async (ctx: StatusWorld) => {
  // Only the row says so: nothing about the thread itself changes.
  await syncRow(ctx, { goalStatus: "blocked", lastVisitedAt: ago(ctx, 0) });
});

step("the user looks at the thread's row and the thread itself", (ctx: StatusWorld) => {
  expect(listedRow(ctx, ctx.thread!.title)).toBeDefined();
  expect(hostState(ctx, "page")).toMatchObject({ key: threadKey(ctx.thread!.id) });
});

step("both read {string}", async (ctx: StatusWorld, word: string) => {
  await expectRowReads(ctx, ctx.thread!.title, word);
  expect(headerWord(ctx)).toBe(word);
});

step("nothing about it moves", async (ctx: StatusWorld) => {
  // No timer runs for it, and the next seconds draw what is there now.
  expect(hostState(ctx, "timeline").working).toBeNull();
  expect(listedRow(ctx, ctx.thread!.title)!.thread).not.toHaveProperty("changesInMs");
  const drawn = await snapshot(ctx);
  ctx.nowMs! += 3_000;
  await advance(ctx, 3_000);
  expect(await snapshot(ctx)).toBe(drawn);
});

const backgroundLines = (ctx: StatusWorld) => linesOf(lastOf(ctx, "background"));

step("an agent ended its turn leaving a dev server running", async (ctx: StatusWorld) => {
  await startRun(ctx, 60);
  await settleRun(ctx, "completed", 20);
  await leaveRunning(ctx, [{ taskId: "shell-1", taskType: "local_bash", description: DEV_SERVER }]);
});

step(/^the status strip reads "Running: <command>" with a still dot$/, async (ctx: StatusWorld) => {
  expect(backgroundLines(ctx)).toEqual([`● Running: ${DEV_SERVER}`]);
  expect(await snapshot(ctx)).toContain(`● Running: ${DEV_SERVER}`);
  // Nothing about it is redrawn: no timer runs for it.
  expect(hostState(ctx, "timeline").working).toBeNull();
});

// "◌" is what the terminal draws where the desktop pulses: it never repaints on its own.
step(
  "only subagents and work the agent waits on read {string} with a pulse",
  async (ctx: StatusWorld, words: string) => {
    const server = { taskId: "shell-1", taskType: "local_bash", description: DEV_SERVER };
    await leaveRunning(ctx, [
      server,
      { taskId: "agent-1", taskType: "subagent", description: "Review the diff" },
    ]);
    expect(backgroundLines(ctx)).toEqual([
      `◌ ${words} background task · Review the diff`,
      `● Running: ${DEV_SERVER}`,
    ]);
    await leaveRunning(ctx, [
      server,
      { taskId: "agent-1", taskType: "subagent", description: "Review the diff" },
      { taskId: "shell-2", taskType: "local_bash", description: "bun test", awaited: true },
    ]);
    expect(backgroundLines(ctx)).toEqual([
      `◌ ${words} 2 background tasks · Review the diff, bun test`,
      `● Running: ${DEV_SERVER}`,
    ]);
    await leaveRunning(ctx, [server]);
  },
);

step("Stop is still offered", async (ctx: StatusWorld) => {
  const { right } = lastOf(ctx, "background").lines[0]!;
  expect(plain(right!.text)).toBe("■ Stop");
  expect(await snapshot(ctx)).toContain("■ Stop");
  ctx.host!.dispatch(right!.action, null);
  await settle(ctx);
  expect(recorded(ctx, "interrupt")).toEqual([[ctx.thread!.id]]);
});

// --- Woke, Done and Failed until they are seen ----------------------------------------------------

const PILL = "Tune the ranking";

/** A finished thread the user last saw before its snooze, which ended `wokeAgo` seconds ago. */
const wokenRow = (ctx: World, wokeAgo: number): Fields => ({
  ...idleRun(ctx, 120 * MINUTE),
  snoozedAt: ago(ctx, 90 * MINUTE),
  snoozedUntil: ago(ctx, wokeAgo),
  lastVisitedAt: ago(ctx, 91 * MINUTE),
});

step("a thread shows Woke", async (ctx: StatusWorld) => {
  env(ctx).visitedTracking = true;
  await lookElsewhere(ctx, PILL, BUILD);
  sendRows(ctx, [
    [PILL, wokenRow(ctx, 5 * MINUTE)],
    // It wakes in half a minute, while the user has it open.
    [BUILD, wokenRow(ctx, -30)],
  ]);
  await flush(ctx);
  // The shelf lists the open thread, and the snooze ends under it.
  ctx.host!.dispatch("thread.open", { key: threadKey(threadNamed(ctx, BUILD).id) });
  await showOpenThread(ctx, BUILD);
  expect(hostState(ctx, "timeline").woke).toBeNull();
  await pass(ctx, 31);
  await expectRowReads(ctx, PILL, "Woke");
  await expectRowReads(ctx, BUILD, "Woke");
});

step("the user dismisses it from the pill or the chat banner", async (ctx: StatusWorld) => {
  await openMenu(ctx, PILL);
  await chooseMenuItem(ctx, "Dismiss woke");
  await settle(ctx);
  expect(await snapshot(ctx)).toContain("Back from its snooze.");
  await clickObject(ctx, "wokeDismiss");
  await settle(ctx);
});

step("it is dismissed on the user's other devices too", async (ctx: StatusWorld) => {
  const now = new Date(ctx.nowMs!).toISOString();
  for (const title of [PILL, BUILD]) {
    expect(listedRow(ctx, title)!.thread.statusLabel).toBeNull();
    // The MC keeps it, and its row is all another device reads the state from.
    const row = threadNamed(ctx, title);
    expect(row.lastVisitedAt).toBe(row.snoozedUntil!);
    expect(resolveThreadStatus(row as never, now).key).not.toBe("woke");
  }
  expect(hostState(ctx, "timeline").woke).toBeNull();
  // And the other way round: one dismissed elsewhere clears here.
  sendRows(ctx, [[PILL, wokenRow(ctx, MINUTE)]]);
  await flush(ctx);
  await expectRowReads(ctx, PILL, "Woke");
  sendRows(ctx, [[PILL, { ...wokenRow(ctx, MINUTE), lastVisitedAt: ago(ctx, MINUTE) }]]);
  await flush(ctx);
  expect(listedRow(ctx, PILL)!.thread.statusLabel).toBeNull();
});

step(
  "{string} was snoozed, woke, and the user dismissed Woke",
  async (ctx: StatusWorld, title: string) => {
    env(ctx).visitedTracking = true;
    await lookElsewhere(ctx, title);
    sendRows(ctx, [[title, wokenRow(ctx, 5 * MINUTE)]]);
    await flush(ctx);
    await openMenu(ctx, title);
    await chooseMenuItem(ctx, "Dismiss woke");
    await settle(ctx);
    expect(listedRow(ctx, title)!.thread.statusLabel).toBeNull();
    ctx.about = title;
  },
);

step("the user marks {string} unread", async (ctx: StatusWorld, name: string) => {
  // A scenario can name the open thread by its id; the list has it by its title.
  const open = ctx.thread && (ctx.thread.id as string) === name ? ctx.thread : null;
  await openMenu(ctx, open?.title ?? name);
  await chooseMenuItem(ctx, "Mark unread");
  await settle(ctx);
  const id = open?.id ?? threadNamed(ctx, name).id;
  expect(recorded(ctx, "markThreadUnread")).toEqual([[id]]);
});

step(
  "it does not show Woke again until it is snoozed and wakes once more",
  async (ctx: StatusWorld) => {
    const title = ctx.about!;
    ctx.nowMs! += 60 * MINUTE * 1000;
    ctx.host!.dispatch("clock.tick", null);
    await settle(ctx);
    await expectRowReads(ctx, title, "Done");
    change(ctx, () => {
      Object.assign(threadNamed(ctx, title), {
        snoozedAt: sinceIso(ctx, MINUTE),
        snoozedUntil: sinceIso(ctx, -30),
      });
    });
    await flush(ctx);
    expect(await section(ctx, title)).toBe("snoozed");
    await pass(ctx, 31);
    await expectRowReads(ctx, title, "Woke");
  },
);

const projectStatus = (ctx: World) =>
  (hostState(ctx, "sidebar") as TuiSidebarState).projects[0]!.statusLabel;

const failedRun = (ctx: World, run: string, endedSecondsAgo: number): Fields => ({
  ...idleRun(ctx, endedSecondsAgo),
  latestRunId: run,
  status: "failed",
  lastError: "The provider process exited.",
});

// The terminal's list is flat: a folder's badge is its project's, which the shell is given.
step(
  "a background thread fails and shows a Failed badge in the sidebar and on its collapsed project folder",
  async (ctx: StatusWorld) => {
    env(ctx).visitedTracking = true;
    await lookElsewhere(ctx, BUILD);
    sendRows(ctx, [[BUILD, { lastVisitedAt: ago(ctx, 30 * MINUTE) }]]);
    await openWorking(ctx);
    await expectRowReads(ctx, BUILD, "Working 59s");
    sendRows(ctx, [
      [BUILD, { ...failedRun(ctx, "run-1", 5), lastVisitedAt: ago(ctx, 30 * MINUTE) }],
    ]);
    await flush(ctx);
    await expectRowReads(ctx, BUILD, "Failed");
    expect(projectStatus(ctx)).toBe("Failed");
  },
);

step("the user opens the failed thread", async (ctx: StatusWorld) => {
  await selectThread(ctx, BUILD);
  await showOpenThread(ctx, BUILD);
});

step(
  "the Failed badge clears and stays cleared across renames or branch changes",
  async (ctx: StatusWorld) => {
    const cleared = (title: string) => {
      expect(listedRow(ctx, title)!.thread.statusLabel).toBeNull();
      expect(projectStatus(ctx)).toBeNull();
    };
    cleared(BUILD);
    await selectThread(ctx, VIEWED);
    await showOpenThread(ctx, VIEWED);
    const later = "Build the search";
    ctx.nowMs! += 60_000;
    await rename(ctx, BUILD, later);
    change(ctx, () => {
      threadNamed(ctx, later).updatedAt = sinceIso(ctx, 0);
    });
    await flush(ctx);
    cleared(later);
    change(ctx, () => {
      Object.assign(threadNamed(ctx, later), {
        branch: "feature/search",
        updatedAt: sinceIso(ctx, 0),
      });
    });
    await flush(ctx);
    cleared(later);
    ctx.about = later;
  },
);

step(
  "if a later run on that thread fails, the Failed badge appears again",
  async (ctx: StatusWorld) => {
    const title = ctx.about!;
    const seen = ago(ctx, MINUTE);
    ctx.nowMs! += 10 * MINUTE * 1000;
    sendRows(ctx, [[title, { ...failedRun(ctx, "run-2", 5), lastVisitedAt: seen }]]);
    await flush(ctx);
    await expectRowReads(ctx, title, "Failed");
    expect(projectStatus(ctx)).toBe("Failed");
  },
);
