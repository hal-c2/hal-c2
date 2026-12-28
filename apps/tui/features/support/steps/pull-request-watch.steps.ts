// source-control/pull-request-threads.feature, the watch that holds a finished thread
// (upstream #33214). The fake MC answers with the shell rows HalC2.Projection.Shell
// sends: a watched pull request whose checks have not finished (or whose pushed head
// has not been read) is a `pull_request_watch` task in `pendingBackgroundTasks`
// once the agent's run ended (BackgroundWork.check_waits), and news wakes the thread
// with a notification run (PullRequests.Wakes). The rows reach the client through
// its own adapter.
import { expect } from "bun:test";

import type { OrchestrationV2ShellSnapshot } from "@hal-c2/contracts";
import * as DateTime from "effect/DateTime";

import { presentTuiShell } from "../../../src/orchestrationV2Adapter.ts";
import { step } from "../../steps.ts";
import { listedRow, openWorking, selectThread, sidebar } from "../threadUi.ts";
import { settle, type ThreadWorld } from "../threadWorld.ts";
import { addItem, startRun, sync, turns, type TurnWorld } from "../turnWorld.ts";
import { boot, snapshot, useClient, type World } from "../world.ts";

const at = DateTime.makeUnsafe(new Date("2026-09-23T09:00:00.000Z"));
/** The user looks 26 hours after the runs ended: checks can wait on a person for days. */
const LOOKED_AT_MS = Date.parse("2026-09-24T11:00:00.000Z");

/** The thread the user looks at meanwhile, so the watched ones can alert. */
const VIEWED = "Notes";

interface Watched {
  readonly id: string;
  readonly title: string;
  readonly number: number;
  run: "running" | "completed";
  /** The MC's watch still holds the thread once its run ended. */
  holds: boolean;
  turn: number;
  checksState: "pending" | "passing";
  /** What else the MC's row says of it. */
  also?: Record<string, unknown>;
  pullRequest?: { state?: string; notify?: string[] };
}

interface WatchWorld extends World {
  watched?: Watched[];
}

const link = (thread: Watched) => ({
  host: "github.com",
  repository: "acme/shop",
  number: thread.number,
  url: `https://github.com/acme/shop/pull/${thread.number}`,
  source: "agent",
  linkedAt: at,
  stack: null,
  ...(thread.pullRequest?.notify ? { notify: thread.pullRequest.notify } : {}),
  snapshot: {
    state: thread.pullRequest?.state ?? "open",
    title: thread.title,
    headBranch: "fix",
    headSha: "head-0",
    baseBranch: "main",
    isDraft: false,
    updatedAt: at,
    syncedAt: at,
    checksState: thread.checksState,
  },
});

function row(thread: Partial<Watched> & Pick<Watched, "id" | "title">) {
  const running = thread.run === "running";
  const waiting = thread.run === "completed" && thread.holds === true;
  return {
    id: thread.id,
    projectId: "p1",
    title: thread.title,
    providerInstanceId: "codex",
    modelSelection: { instanceId: "codex", model: "gpt-5" },
    runtimeMode: "full-access",
    interactionMode: "default",
    branch: null,
    worktreePath: null,
    activeProviderThreadId: null,
    lineage: { rootThreadId: thread.id, parentThreadId: null, relationshipToParent: null },
    forkedFrom: null,
    createdBy: "user",
    creationSource: "web",
    pullRequests: thread.number === undefined ? [] : [link(thread as Watched)],
    latestRunId: thread.turn === undefined ? null : `${thread.id}:run-${thread.turn}`,
    latestRunRequestedAt: at,
    latestRunStartedAt: at,
    latestRunCompletedAt: running ? null : at,
    activeRunId: running ? `${thread.id}:run-${thread.turn}` : null,
    status: thread.run ?? "idle",
    activityRunStatus: thread.run ?? null,
    pendingRuntimeRequest: null,
    pendingBackgroundTasks: waiting
      ? [
          {
            taskId: `pull-request-watch:github.com/acme/shop#${thread.number}`,
            taskType: "pull_request_watch",
            description: `Watching pull request #${thread.number}`,
          },
        ]
      : [],
    latestUserMessageAt: at,
    hasActionableProposedPlan: false,
    createdAt: at,
    updatedAt: at,
    archivedAt: null,
    settledOverride: null,
    settledAt: null,
    deletedAt: null,
    ...thread.also,
  };
}

async function push(ctx: WatchWorld): Promise<void> {
  ctx.fake!.emitShell(
    presentTuiShell({
      schemaVersion: 2,
      snapshotSequence: 1,
      projects: [
        {
          id: "p1",
          title: "shop",
          workspaceRoot: "/workspace/shop",
          repositoryIdentity: null,
          defaultModelSelection: null,
          scripts: [],
          createdAt: "2026-09-23T08:00:00.000Z",
          updatedAt: "2026-09-23T08:00:00.000Z",
        },
      ],
      threads: [row({ id: "notes", title: VIEWED }), ...ctx.watched!.map(row)],
      archivedThreads: [],
    } as unknown as OrchestrationV2ShellSnapshot),
  );
  await settle();
  // The Working section is closed until the user opens it.
  await openWorking(ctx);
}

async function watch(ctx: WatchWorld, watched: Watched[]): Promise<void> {
  ctx.watched = watched;
  ctx.nowMs = LOOKED_AT_MS;
  useClient(ctx);
  await boot(ctx);
  ctx.fake!.connect();
  await push(ctx);
  await selectThread(ctx, VIEWED);
}

const completions = (ctx: World) =>
  (
    ctx.host!.state.get("notifications") as { items: { title: string; description: string }[] }
  ).items
    .filter((alert) => alert.title === "Thread completed")
    .map((alert) => alert.description)
    .toSorted();

/** Waiting in the Working section, not yet back with the other threads. */
function expectWaiting(ctx: World, title: string): void {
  const listed = listedRow(ctx, title);
  expect(listed?.thread.section).toBe("working");
  expect(listed?.thread.statusLabel).toBe("Waiting 1d 2h");
}

step(
  "the agent has finished and only its pull request watch is keeping the thread working",
  async (ctx: WatchWorld) => {
    await watch(ctx, [
      {
        id: "t1",
        title: "Cart totals",
        number: 42,
        run: "completed",
        holds: true,
        turn: 1,
        checksState: "pending",
      },
      {
        id: "t2",
        title: "Tax fix",
        number: 43,
        run: "completed",
        holds: true,
        turn: 1,
        checksState: "pending",
      },
    ]);
    expectWaiting(ctx, "Cart totals");
    expectWaiting(ctx, "Tax fix");
    // The turn has ended, but the thread has not: no completion alert yet.
    expect(completions(ctx)).toEqual([]);
  },
);

step("the last check finishes or needs human approval", async (ctx: WatchWorld) => {
  // Either way the MC's checks are no longer awaited, so the task goes.
  for (const thread of ctx.watched!) {
    Object.assign(thread, { holds: false, checksState: "passing" });
  }
  await push(ctx);
});

step("the thread returns to the inbox with a completion alert", async (ctx: WatchWorld) => {
  for (const { title } of ctx.watched!) {
    expect(listedRow(ctx, title)?.thread.section).toBe("active");
    expect(listedRow(ctx, title)?.thread.statusLabel ?? "").not.toContain("Waiting");
  }
  expect(completions(ctx)).toEqual(["Cart totals", "Tax fix"]);
  const screen = await snapshot(ctx);
  expect(screen).toContain("Thread completed");
  // The same rows again (a reconnect, another thread's change) repeat no alert.
  const seen = completions(ctx).length;
  await push(ctx);
  expect(completions(ctx)).toHaveLength(seen);
});

step("the watch can still wake the agent for comments or conflicts", async (ctx: TurnWorld) => {
  const world = ctx as TurnWorld & WatchWorld;
  const news = ["acme/shop#42: new comment", "acme/shop#43: merge conflict"];
  for (const [index, thread] of world.watched!.entries()) {
    // pull_requests/wakes.ex wake: a message with a notification starts a run.
    Object.assign(thread, { run: "running", turn: 2 });
    await push(world);
    expect(listedRow(world, thread.title)?.thread.section).toBe("working");
    await selectThread(world, thread.title);
    ctx.thread = {
      id: thread.id,
      projectId: "p1",
      title: thread.title,
      modelSelection: { instanceId: "codex", model: "gpt-5" },
      runtimeMode: "full-access",
      interactionMode: "default",
      branch: null,
      worktreePath: null,
    } as NonNullable<ThreadWorld["thread"]>;
    delete ctx.turns;
    await turns(ctx);
    const run = await startRun(ctx);
    const notification = {
      source: { kind: "pull_request", pullRequests: [`github.com/acme/shop#${thread.number}`] },
      outcome: "updated",
      summary: news[index]!,
    };
    Object.assign((await turns(ctx)).messages.at(-1)!, {
      text: "Your pull request needs you.",
      createdBy: "system",
      creationSource: "server",
      notification,
    });
    await addItem(ctx, "notification", { id: `turn-item:user:message:${run}`, ...notification });
    await sync(ctx);
    expect(await snapshot(world)).toContain(news[index]!);
    await selectThread(world, VIEWED);
    thread.run = "completed";
    await push(world);
  }
});

step("the agent pushes a fix while an earlier check read is in flight", async (ctx: WatchWorld) => {
  await watch(ctx, [
    {
      id: "t1",
      title: "Cart totals",
      number: 42,
      run: "running",
      holds: true,
      turn: 1,
      checksState: "pending",
    },
  ]);
  expect(listedRow(ctx, "Cart totals")?.thread.section).toBe("working");
});

step("the old result arrives as the agent finishes", async (ctx: WatchWorld) => {
  // The read of the head before the push says passing; the MC's row holds all the
  // same, because the pushed head has not been read back.
  ctx.watched![0]!.checksState = "passing";
  await push(ctx);
  ctx.watched![0]!.run = "completed";
  await push(ctx);
});

step("the thread keeps waiting for checks on the new head", async (ctx: WatchWorld) => {
  expectWaiting(ctx, "Cart totals");
  expect(completions(ctx)).toEqual([]);
  expect(sidebar(ctx).rows.some((r) => r.kind === "section" && r.section === "working")).toBe(true);
  // Once the new head's checks are read the MC drops the task, and only then.
  ctx.watched![0]!.holds = false;
  await push(ctx);
  expect(listedRow(ctx, "Cart totals")?.thread.section).toBe("active");
  expect(completions(ctx)).toEqual(["Cart totals"]);
});

/** How each wait ends, by the thread it ends on: the MC drops the task (`check_waits`). */
const ENDINGS: Record<string, Partial<Watched>> = {
  "Checks finish": { checksState: "passing" },
  "Watch ends": { pullRequest: { notify: [] } },
  "Pull request merges": { pullRequest: { state: "merged" } },
  "Pull request closes": { pullRequest: { state: "closed" } },
  "Agent asks": {
    also: {
      status: "waiting",
      activityRunStatus: "waiting",
      pendingRuntimeRequest: { id: "request-1", kind: "user_input", createdAt: at },
    },
  },
  "Run fails": { also: { status: "failed", activityRunStatus: "failed" } },
};

step(
  "a thread whose agent ended its turn while watching a pull request",
  async (ctx: WatchWorld) => {
    await watch(
      ctx,
      Object.keys(ENDINGS).map((title, index) => ({
        id: `t${index}`,
        title,
        number: 42 + index,
        run: "running",
        holds: true,
        turn: 1,
        checksState: "pending",
      })),
    );
    for (const thread of ctx.watched!) thread.run = "completed";
    await push(ctx);
  },
);

step("checks are still running and nothing has woken it yet", (ctx: WatchWorld) => push(ctx));

step(
  "the thread stays in Working with a {string} status and does not settle by itself",
  async (ctx: WatchWorld, status: string) => {
    expect(status).toBe("Waiting");
    for (const { title } of ctx.watched!) expectWaiting(ctx, title);
    expect(await snapshot(ctx)).toContain("Waiting 1d 2h");
    // A day later nothing was put away from here, and nothing said to be done.
    expect(ctx.fake!.calls.filter(({ method }) => /settle/iu.test(method))).toEqual([]);
    expect(completions(ctx)).toEqual([]);
  },
);

step(
  "it returns to the inbox when the checks finish, the watch ends, the pull request merges or closes, the agent asks a question, or the run fails",
  async (ctx: WatchWorld) => {
    for (const thread of ctx.watched!) {
      Object.assign(thread, ENDINGS[thread.title], { holds: false });
      await push(ctx);
      const { section, statusLabel } = listedRow(ctx, thread.title)!.thread;
      expect([thread.title, section]).toEqual([thread.title, "active"]);
      expect(statusLabel ?? "").not.toContain("Waiting 1d");
      // The others wait on.
      const next = ctx.watched![ctx.watched!.indexOf(thread) + 1];
      if (next) expectWaiting(ctx, next.title);
    }
  },
);
