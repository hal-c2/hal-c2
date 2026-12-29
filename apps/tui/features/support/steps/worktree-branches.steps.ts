// threads/worktree-setup.feature and source-control/refs-and-branches.feature on the
// terminal client: a new worktree thread keeps its worktree and branch while its first turn
// runs, a follow-up sent during the setup waits in the queue, and every thread in a worktree
// follows a branch checked out there. The MC proves the setup, the queue and the watcher
// (apps/server-ex/test/steps); the fakes here play back what it sends, and the steps check what
// the client shows of it.
import { expect } from "bun:test";
import * as NodePath from "node:path";
import type {
  OrchestrationThread,
  OrchestrationV2ThreadLaunchInput,
  VcsStatusResult,
} from "@hal-c2/contracts";

import { projectKey } from "../../../src/host/sidebarState.ts";
import { step } from "../../steps.ts";
import { cloning, ref } from "../cloneWorld.ts";
import { env } from "../environment.ts";
import { project, projectTwo, shell, thread as baseThread } from "../fakeClient.ts";
import { gitState as git, vcsStatus } from "../gitWorld.ts";
import { launchClient } from "../launchClient.ts";
import { itemsOf, linesOf, settleRun, startRun, addItem, sync, turns } from "../turnWorld.ts";
import type { TurnWorld } from "../turnWorld.ts";
import { listedRow, selectThread, sidebar } from "../threadUi.ts";
import { settle } from "../threadWorld.ts";
import { boot, pressKey, snapshot, useClient, type World } from "../world.ts";
import { typeIntoPrompt } from "./composer.steps.ts";

const state = (ctx: World, key: string) => ctx.host!.state.get(key) as any;
const contextOf = (ctx: World) =>
  (state(ctx, "composer") as { context: { workspace: string; branch: string } | null }).context;

// --- What the MC sends: one thread row and detail per thread, one checkout per folder --------

interface Row {
  id: string;
  title: string;
  branch: string;
  worktreePath: string | null;
}

const rowOf = ({ id, title, branch, worktreePath }: Row) => ({
  id,
  projectId: "p1",
  title,
  branch,
  worktreePath,
  updatedAt: "2026-07-13T00:00:00.000Z",
  session: { status: "idle" },
  latestTurn: null,
});

const detailOf = (row: Row) =>
  ({ ...baseThread(), ...row, projectId: "p1" }) as unknown as OrchestrationThread;

type Subscriber = { cwd: string; onStatus: (status: VcsStatusResult) => void };

/**
 * The MC's side of a checkout: its status per real folder (a symlinked path reads the same
 * checkout) and the subscribers watching it. A report read before the last switch is dropped,
 * as `HalC2.Vcs.Watch.publish` does with a stamp older than the switch.
 */
class Checkouts {
  readonly status = new Map<string, VcsStatusResult>();
  readonly links = new Map<string, string>();
  readonly subscribed: string[] = [];
  readonly subscribers = new Set<Subscriber>();
  clock = 0;
  switchedAt = 0;
  /** Reports the MC dropped for being older than the last switch; none of them reach a client. */
  dropped = 0;

  real(cwd: string) {
    return this.links.get(cwd) ?? cwd;
  }

  subscribe(cwd: string, onStatus: (status: VcsStatusResult) => void) {
    const subscriber = { cwd, onStatus };
    this.subscribed.push(cwd);
    this.subscribers.add(subscriber);
    const current = this.status.get(this.real(cwd));
    if (current) onStatus(current);
    return () => {
      this.subscribers.delete(subscriber);
    };
  }

  /** A report of `status`, read at `readAt`; kept unless a switch came after it. */
  publish(folder: string, status: VcsStatusResult, readAt: number) {
    if (readAt < this.switchedAt) {
      this.dropped += 1;
      return;
    }
    this.status.set(folder, status);
    for (const subscriber of this.subscribers) {
      if (this.real(subscriber.cwd) === folder) subscriber.onStatus(status);
    }
  }

  switchTo(folder: string, branch: string) {
    this.clock += 1;
    this.switchedAt = this.clock;
    this.publish(folder, vcsStatus({ refName: branch }), this.clock);
  }
}

interface BranchWorld extends TurnWorld {
  checkouts?: Checkouts;
  listed?: Row[];
  /** The report of the old branch read just before the switch. */
  stale?: { folder: string; status: VcsStatusResult; readAt: number };
}

/** Boot on the first row's thread, with every row in the list and the checkouts the MC has. */
async function open(ctx: BranchWorld, rows: Row[], checkouts: Checkouts) {
  ctx.listed = rows;
  ctx.checkouts = checkouts;
  const [first] = rows;
  const detail = detailOf(first!);
  ctx.thread = detail;
  useClient(ctx, {
    detail,
    shellSnapshot: shell(rows.map(rowOf) as never, [project] as never),
  });
  ctx.fake!.override("subscribeVcsStatus", (cwd, onStatus) => checkouts.subscribe(cwd, onStatus));
  await boot(ctx);
  ctx.fake!.connect();
  // The other threads were opened before: the client keeps what it last had of them.
  for (const row of rows.slice(1)) ctx.fake!.emitThread(detailOf(row));
  ctx.fake!.emitThread(detail);
  await settle();
  await snapshot(ctx);
}

/** The MC changes a thread's row and detail, and the client's open thread follows. */
async function publishRows(ctx: BranchWorld, change: (row: Row) => Row) {
  ctx.listed = ctx.listed!.map(change);
  ctx.fake!.emitShell(shell(ctx.listed.map(rowOf) as never, [project] as never));
  // Only the open thread's detail is streamed; the others reach the client when it opens them.
  ctx.thread = {
    ...ctx.thread!,
    ...detailOf(ctx.listed.find((row) => row.id === ctx.thread!.id)!),
  };
  ctx.fake!.emitThread(ctx.thread!);
  await settle();
  await snapshot(ctx);
}

// --- Preparing a new thread's worktree ----------------------------------------------------

const SHOP_WORKTREE = "/work/shop/.worktrees/cart-totals";
const TEMP_BRANCH = "hal-c2/9f3a1c7e";

step("the project {string} has a setup script", (_ctx: World, _name: string) => {
  // The script is the MC's: the client sees only the thread it prepares the worktree for.
});

step(
  "the user started the thread {string} in a new worktree from {string}",
  async (ctx: BranchWorld, title: string, _base: string) => {
    const checkouts = new Checkouts();
    checkouts.status.set(SHOP_WORKTREE, vcsStatus({ refName: TEMP_BRANCH }));
    await open(
      ctx,
      [{ id: "t1", title, branch: TEMP_BRANCH, worktreePath: SHOP_WORKTREE }],
      checkouts,
    );
    // The first message is on a run the MC has not started: it is still making the worktree.
    await startRun(ctx, 0, "preparing");
    const fixture = await turns(ctx);
    fixture.runs[0]!.startedAt = null;
    await sync(ctx);
  },
);

step(
  "a new worktree thread whose setup script runs alongside the agent",
  async (ctx: BranchWorld) => {
    // Nothing waits for the script: the agent's turn is the first run, still to begin.
    expect(ctx.turns!.runs.map((run) => run.status)).toEqual(["preparing"]);
  },
);

step("the agent starts its first turn", async (ctx: BranchWorld) => {
  const run = ctx.turns!.runs[0]!;
  run.status = "running";
  run.startedAt = run.requestedAt;
  await sync(ctx);
});

/** Where the client says the thread is: worktree, branch, the list row and the checkout it watches. */
async function expectOnWorktree(ctx: BranchWorld) {
  const screen = await snapshot(ctx);
  expect(contextOf(ctx)).toMatchObject({
    workspace: "Worktree checkout",
    branch: `branch ${TEMP_BRANCH}`,
  });
  expect(screen).toContain(`branch ${TEMP_BRANCH}`);
  expect(listedRow(ctx, "Cart totals")!.thread.branch).toBe(TEMP_BRANCH);
  expect(screen).toContain(TEMP_BRANCH.slice(0, 10));
  expect(ctx.thread).toMatchObject({ worktreePath: SHOP_WORKTREE, branch: TEMP_BRANCH });
  expect(git(ctx).branch).toBe(TEMP_BRANCH);
  // Its checkout is the worktree's, not the project folder's.
  expect(ctx.checkouts!.subscribed.at(-1)).toBe(SHOP_WORKTREE);
}

step("the thread stays on its worktree and branch", async (ctx: BranchWorld) => {
  expect(ctx.turns!.runs.map((run) => run.status)).toEqual(["running"]);
  await expectOnWorktree(ctx);
});

step("the first turn completes", async (ctx: BranchWorld) => {
  await addItem(ctx, "assistant_message", { id: "answer-1", text: "Added the tax to the cart." });
  await settleRun(ctx, "completed", 5);
  expect(ctx.turns!.runs.map((run) => run.status)).toEqual(["completed"]);
  const rows = itemsOf(ctx, "message").flatMap(linesOf);
  expect(rows).toContain("Added the tax to the cart.");
  expect(await snapshot(ctx)).toContain("Added the tax to the cart.");
  // Finishing did not move the thread off its worktree.
  await expectOnWorktree(ctx);
});

// --- A message sent during the setup -------------------------------------------------------

const FOLLOW_UP = "Also show the tax";

step(
  "a new worktree thread is still checking out its worktree or running a setup script it must wait for",
  async (ctx: BranchWorld) => {
    expect(ctx.turns!.runs.map((run) => run.status)).toEqual(["preparing"]);
    expect(ctx.turns!.runs[0]!.startedAt).toBeNull();
  },
);

step("the user sends a follow-up", async (ctx: BranchWorld) => {
  await typeIntoPrompt(ctx, FOLLOW_UP);
  await pressKey(ctx, "Enter");
  await settle();
  const sent = ctx.fake!.calls.filter((call) => call.method === "sendReply");
  expect(sent).toHaveLength(1);
  expect(sent[0]!.args[1]).toBe(FOLLOW_UP);
  // The MC queues it as a run of its own, behind the first.
  await startRun(ctx, 0, "queued");
  const fixture = await turns(ctx);
  const [, queued] = fixture.runs;
  queued!.queuePosition = 1;
  fixture.messages.find((message) => message.id === queued!.userMessageId)!.text = FOLLOW_UP;
  await sync(ctx);
});

/** The timeline's message rows holding `text`. */
const rowsWith = (ctx: World, text: string) =>
  itemsOf(ctx as TurnWorld, "message").filter((item) => linesOf(item).includes(text));

step("the follow-up is queued", async (ctx: BranchWorld) => {
  expect(ctx.turns!.runs.map((run) => run.status)).toEqual(["preparing", "queued"]);
  const [followUp] = rowsWith(ctx, FOLLOW_UP);
  expect(followUp, "the follow-up is not in the conversation").toBeDefined();
  expect(linesOf(followUp!)).toContain("⏸ queued");
  const screen = await snapshot(ctx);
  expect(screen).toContain("⏸ queued");
  // The first message is not the one waiting.
  const first = rowsWith(ctx, "Add tax to the cart");
  expect(first.flatMap(linesOf)).not.toContain("⏸ queued");
});

step("it starts by itself after the first turn finishes", async (ctx: BranchWorld) => {
  // The first turn runs and ends; the MC then starts the queued run without the user.
  const fixture = await turns(ctx);
  const [first, second] = fixture.runs;
  first!.status = "running";
  first!.startedAt = first!.requestedAt;
  await sync(ctx);
  expect(linesOf(rowsWith(ctx, FOLLOW_UP)[0]!)).toContain("⏸ queued");
  first!.status = "completed";
  first!.completedAt = first!.requestedAt;
  await sync(ctx);
  expect(linesOf(rowsWith(ctx, FOLLOW_UP)[0]!)).toContain("⏸ queued");
  second!.status = "running";
  second!.startedAt = second!.requestedAt;
  delete second!.queuePosition;
  await sync(ctx);
  expect(rowsWith(ctx, FOLLOW_UP)).toHaveLength(1);
  expect(linesOf(rowsWith(ctx, FOLLOW_UP)[0]!)).not.toContain("⏸ queued");
  expect(await snapshot(ctx)).not.toContain("⏸ queued");
  // Sent once: the client did not send it again when the turn began.
  expect(ctx.fake!.calls.filter((call) => call.method === "sendReply")).toHaveLength(1);
  await settleRun(ctx, "completed", 5);
  expect(ctx.turns!.runs.map((run) => run.status)).toEqual(["completed", "completed"]);
});

// --- A branch checked out in a shared worktree ---------------------------------------------

const TAX_WORKTREE = "/work/shop/.worktrees/tax";
const LINK = "/work/links/tax";

step(
  "the threads {string} and {string} share a worktree on {string}",
  async (ctx: BranchWorld, first: string, second: string, branch: string) => {
    const checkouts = new Checkouts();
    checkouts.status.set(TAX_WORKTREE, vcsStatus({ refName: branch }));
    await open(
      ctx,
      [
        { id: "t1", title: first, branch, worktreePath: TAX_WORKTREE },
        { id: "t2", title: second, branch, worktreePath: TAX_WORKTREE },
      ],
      checkouts,
    );
    expect(git(ctx).branch).toBe(branch);
  },
);

step(
  "the agent in {string} runs {string} in that worktree",
  async (ctx: BranchWorld, _title: string, command: string) => {
    const checkouts = ctx.checkouts!;
    // A status read on the old branch just before the switch, reported only after it.
    ctx.stale = {
      folder: TAX_WORKTREE,
      status: checkouts.status.get(TAX_WORKTREE)!,
      readAt: checkouts.clock,
    };
    const branch = command.replace(/^git switch (-q )?(-c )?/, "");
    checkouts.switchTo(TAX_WORKTREE, branch);
    await publishRows(ctx, (row) => (row.worktreePath === null ? row : { ...row, branch }));
  },
);

/** What each thread shows once opened: its row, its branch line and the checkout it watches. */
async function expectBranch(ctx: BranchWorld, title: string, branch: string) {
  await selectThread(ctx, title);
  await settle();
  const screen = await snapshot(ctx);
  expect(listedRow(ctx, title)!.thread.branch).toBe(branch);
  expect(git(ctx).branch).toBe(branch);
  expect(contextOf(ctx)?.branch).toBe(`branch ${branch}`);
  expect(screen).toContain(`branch ${branch}`);
}

step(
  "the thread list and the details of both threads show {string}",
  async (ctx: BranchWorld, branch: string) => {
    const [tax, review] = ctx.listed!;
    // The list shows the branch under both titles.
    for (const row of ctx.listed!) expect(listedRow(ctx, row.title)!.thread.branch).toBe(branch);
    const list = sidebar(ctx).rows.flatMap((row) => (row.kind === "thread" ? [row.thread] : []));
    expect(list.map((entry) => entry.branch)).toEqual([branch, branch]);
    expect((await snapshot(ctx)).split(branch).length - 1).toBeGreaterThanOrEqual(3);
    await expectBranch(ctx, tax!.title, branch);
    // The other thread opens from what the client kept of it, still on the old branch; the
    // checkout it watches says where it is now, and what the MC streams on opening agrees.
    await expectBranch(ctx, review!.title, branch);
    ctx.fake!.emitThread(detailOf(ctx.listed!.find((row) => row.id === "t2")!));
    ctx.thread = detailOf(ctx.listed!.find((row) => row.id === "t2")!);
    await settle();
    await expectBranch(ctx, review!.title, branch);
  },
);

step(
  "a slower status report of {string} does not bring the old branch back",
  async (ctx: BranchWorld, old: string) => {
    const { stale, checkouts } = { stale: ctx.stale!, checkouts: ctx.checkouts! };
    expect(stale.status.refName).toBe(old);
    const now = checkouts.status.get(stale.folder)!.refName;
    // The status stream carries no read stamp, so ordering is the MC's job: it drops the late
    // report (`HalC2.Vcs.Watch.publish`, tested in server-ex) and the TUI never gets an event.
    // The TUI has no guard of its own to test; what it owns is that nothing changes on screen.
    const dropsBefore = checkouts.dropped;
    checkouts.publish(stale.folder, stale.status, stale.readAt);
    expect(checkouts.dropped).toBe(dropsBefore + 1);
    await settle();
    await snapshot(ctx);
    expect(checkouts.status.get(stale.folder)!.refName).toBe(now);
    expect(git(ctx).branch).toBe(now);
    expect(contextOf(ctx)?.branch).toBe(`branch ${now}`);
    for (const row of ctx.listed!) expect(listedRow(ctx, row.title)!.thread.branch).toBe(now);
    expect(await snapshot(ctx)).not.toContain(`branch ${old}`);
  },
);

step(
  "a worktree reached through a symlinked path follows the switch too",
  async (ctx: BranchWorld) => {
    const checkouts = ctx.checkouts!;
    checkouts.links.set(LINK, TAX_WORKTREE);
    // The second thread is bound to the worktree through the link.
    await selectThread(ctx, ctx.listed![1]!.title);
    ctx.listed = ctx.listed!.map((row) => (row.id === "t2" ? { ...row, worktreePath: LINK } : row));
    ctx.thread = detailOf(ctx.listed.find((row) => row.id === "t2")!);
    ctx.fake!.emitShell(shell(ctx.listed.map(rowOf) as never, [project] as never));
    ctx.fake!.emitThread(ctx.thread);
    await settle();
    expect(checkouts.subscribed.at(-1)).toBe(LINK);
    // The agent in the first thread switches again, under the worktree's own path.
    checkouts.switchTo(TAX_WORKTREE, "union-2");
    ctx.listed = ctx.listed.map((row) => ({ ...row, branch: "union-2" }));
    ctx.fake!.emitShell(shell(ctx.listed.map(rowOf) as never, [project] as never));
    ctx.thread = detailOf(ctx.listed.find((row) => row.id === "t2")!);
    ctx.fake!.emitThread(ctx.thread);
    await settle();
    await snapshot(ctx);
    // The thread keeps the link as its worktree: it is not rewritten to the real folder.
    expect(ctx.thread).toMatchObject({ worktreePath: LINK });
    expect(git(ctx).branch).toBe("union-2");
    expect(contextOf(ctx)?.branch).toBe("branch union-2");
    expect(NodePath.basename(LINK)).toBe("tax");
    for (const row of ctx.listed) expect(listedRow(ctx, row.title)!.thread.branch).toBe("union-2");
    // The first thread, on the worktree's own path, follows as well.
    await expectBranch(ctx, ctx.listed[0]!.title, "union-2");
  },
);

// --- A draft opened while its project is still being cloned -------------------------------

interface CloneWorld extends BranchWorld {
  clone?: ReturnType<typeof cloning>;
  launches?: OrchestrationV2ThreadLaunchInput[];
}

step(
  "the user starts a new worktree draft while a repository is cloning",
  async (ctx: CloneWorld) => {
    ctx.launches = [];
    ctx.fake!.override(
      "createThread",
      launchClient((launch) => ctx.launches!.push(launch)).createThread,
    );
    ctx.clone = cloning(ctx.fake!, projectTwo.id, projectTwo.workspaceRoot);
    // The MC lists the project as soon as its clone starts.
    ctx.fake!.emitShell(shell(ctx.listed!.map(rowOf) as never, [project, projectTwo] as never));
    await settle();
    ctx.host!.dispatch("thread.new", { projectKey: projectKey(projectTwo.id) });
    await settle();
    ctx.host!.dispatch("newThread.workspaceMode", { mode: "new-worktree" });
    await settle();
    expect(state(ctx, "newThread")).toMatchObject({
      projectName: projectTwo.title,
      workspaceMode: "new-worktree",
      branch: null,
    });
    expect(await snapshot(ctx)).toContain("still being cloned");
  },
);

step(
  "the clone finishes with staging as its default branch and the user sends",
  async (ctx: CloneWorld) => {
    ctx.clone!.end("done", [ref("main"), ref("staging", { current: true, isDefault: true })]);
    await settle();
    await typeIntoPrompt(ctx, "Build the landing page");
    await pressKey(ctx, "Enter");
    await ctx.host!.settled();
    await settle();
  },
);

step(
  "the worktree starts from staging without asking for a base again",
  async (ctx: CloneWorld) => {
    expect(ctx.launches).toHaveLength(1);
    expect(ctx.launches![0]).toMatchObject({
      projectId: projectTwo.id,
      workspaceStrategy: { type: "worktree", baseRef: "staging" },
    });
    // One send was enough: no picker opened and the draft is gone.
    expect(state(ctx, "select").open).toBe(false);
    expect(state(ctx, "newThread")).toBeNull();
  },
);

// --- Worktree threads started together ------------------------------------------------------

const LAUNCHED = ["Search box", "Search index", "Search page"];
const launchedIn = (at: number) => `/work/shop/.worktrees/launch-${at + 1}`;
/** The temporary names as the list cuts them. */
const TEMP_DRAWN = "⎇ hal…1c7";

step("three new worktrees in one repository start together", async (ctx: BranchWorld) => {
  const checkouts = new Checkouts();
  const rows = LAUNCHED.map((title, at) => ({
    id: `t${at + 1}`,
    title,
    branch: `hal-c2/9f3a1c7${at}`,
    worktreePath: launchedIn(at),
  }));
  for (const { branch, worktreePath } of rows) {
    checkouts.status.set(worktreePath, vcsStatus({ refName: branch }));
  }
  await open(ctx, rows, checkouts);
  // The threads here are this step's, not the ones the feature's background lists.
  env(ctx).connected = true;
  for (const { title, branch } of rows) await expectBranch(ctx, title, branch);
  expect(await snapshot(ctx)).toContain(TEMP_DRAWN);
});

step(
  "all three generate the available name {string}",
  async (ctx: BranchWorld, _generated: string) => {
    // The MC lets one keep the name and numbers the others; the last to start was first here.
    const named = new Map([
      ["t3", "feat/search"],
      ["t1", "feat/search-1"],
      ["t2", "feat/search-2"],
    ]);
    for (const row of ctx.listed!) ctx.checkouts!.switchTo(row.worktreePath!, named.get(row.id)!);
    await publishRows(ctx, (row) => ({ ...row, branch: named.get(row.id)! }));
  },
);

step(
  "the branches become {string}, {string} and {string} in some order",
  async (ctx: BranchWorld, ...names: string[]) => {
    const drawn = sidebar(ctx).rows.flatMap((row) => (row.kind === "thread" ? [row.thread] : []));
    expect(drawn.map(({ branch }) => branch).toSorted()).toEqual(names.toSorted());
    const screen = await snapshot(ctx);
    // The list cuts a long name in its middle, so what tells the three apart stays on screen.
    for (const end of ["…arch", "…ch-1", "…ch-2"]) expect(screen).toContain(`⎇ fea${end}`);
    expect(screen).not.toContain(TEMP_DRAWN);
    // Each thread, opened, stands on the name its own worktree got.
    for (const { title, branch } of ctx.listed!) await expectBranch(ctx, title, branch);
  },
);
