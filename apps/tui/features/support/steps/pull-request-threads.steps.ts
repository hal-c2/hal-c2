// source-control/pull-request-threads.feature and the threads of pull-request-list.feature: what
// ties a pull request to a thread. The watch is the MC's (links, checks and wakes are proved by
// its own steps); the user starts and ends it from the pull request's actions, which send
// `thread.pull-request-link.notify`, and the fake answers with the link the MC then holds.
import { expect } from "bun:test";
import type { PullRequestLinkedThreadsResult, ThreadPullRequestLink } from "@hal-c2/contracts";

import type { TuiSelectState } from "../../../src/host/composerState.ts";
import { step } from "../../steps.ts";
import { addThread, change, threadNamed, ui } from "../environment.ts";
import { thread } from "../fakeClient.ts";
import { ready, settle, statusText, vcsStatus } from "../gitWorld.ts";
import { clickText, selectThread, sidebar } from "../threadUi.ts";
import { hostState, type ThreadWorld } from "../threadWorld.ts";
import {
  addItem,
  setThread,
  settleRun,
  startRun,
  sync,
  time,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { advance, findObject, pressKey, typeText, type World } from "../world.ts";
import { openPullRequest } from "./pull-request-actions.steps.ts";
import { command, pick } from "./slice-repository.steps.ts";

const URL_42 = "https://github.com/acme/shop/pull/42";
const select = (ctx: World) => ctx.host!.state.get("select") as TuiSelectState;
const labels = (ctx: World) => select(ctx).options.map((option) => option.label);
const callsTo = (ctx: World, method: string) =>
  ctx.fake!.calls.filter((call) => call.method === method).map((call) => [...call.args]);

/** The link as the MC holds it: `notify` null wakes the thread for every kind, `[]` for none. */
const link = (notify: ReadonlyArray<string> | null) =>
  ({
    host: "github.com",
    repository: "acme/shop",
    number: 42,
    url: URL_42,
    source: "agent",
    linkedAt: time(0),
    stack: null,
    snapshot: null,
    notify,
  }) as unknown as ThreadPullRequestLink;

/** Opens thread "t1" as a turn world, so its links and turns stream in like the MC's. */
async function openTurns(ctx: TurnWorld): Promise<void> {
  await ready(ctx);
  ctx.thread = thread() as NonNullable<ThreadWorld["thread"]>;
  await turns(ctx);
  await sync(ctx);
}

async function openActions(ctx: World): Promise<string[]> {
  await command(ctx, "Pull request actions…");
  await pick(ctx, "#42 Add tax to the cart");
  return labels(ctx);
}

// --- the watch ---------------------------------------------------------------------------------

step("a thread linked to a pull request", async (ctx: TurnWorld) => {
  openPullRequest(ctx, 42);
  await openTurns(ctx);
  await setThread(ctx, { pullRequests: [link([])] });
  ctx.fake!.override("watchPullRequest", async (_thread, _link, watching) => {
    await setThread(ctx, { pullRequests: [link(watching ? null : [])] });
  });
});

step(
  "the agent calls subscribe_pull_request, or the user picks Watch for changes",
  async (ctx: TurnWorld) => {
    expect(await openActions(ctx)).toContain("Watch for changes");
    await pick(ctx, "Watch for changes");
    expect(statusText(ctx)).toBe("Watching #42.");
  },
);

step("the MC checks it every minute", async (ctx: TurnWorld) => {
  expect(callsTo(ctx, "watchPullRequest")).toEqual([
    ["t1", { host: "github.com", repository: "acme/shop", number: 42, url: URL_42 }, true],
  ]);
  // The MC does: the client reads nothing by itself however long the watch goes on.
  const before = ctx.fake!.calls.length;
  await advance(ctx, 5 * 60_000);
  expect(ctx.fake!.calls.slice(before)).toEqual([]);
});

const NEWS = ["a check failed: test", "new review comment", "it conflicts with main"];
step(
  "it wakes the thread when a check fails, someone else comments or reviews, or it starts to conflict",
  async (ctx: TurnWorld) => {
    for (const news of NEWS) {
      const run = await startRun(ctx);
      const notification = {
        source: { kind: "pull_request", pullRequests: ["github.com/acme/shop#42"] },
        outcome: "updated",
        summary: `acme/shop#42: ${news}`,
      };
      Object.assign(ctx.turns!.messages.at(-1)!, {
        createdBy: "system",
        creationSource: "server",
        notification,
      });
      await addItem(ctx, "notification", { id: `turn-item:user:message:${run}`, ...notification });
      // The same rows again (a reconnect) add no second line.
      await sync(ctx);
      expect((await settle(ctx)).split(`acme/shop#42: ${news}`)).toHaveLength(2);
      await settleRun(ctx, "completed", 1);
    }
  },
);

step(
  "it wakes the thread when the required checks pass only if the watch asked for that",
  (ctx: TurnWorld) => {
    // Picking it asks for the MC's own kinds: nothing more is sent than that it is watched.
    expect(callsTo(ctx, "watchPullRequest").map((args) => args.length)).toEqual([3]);
  },
);

step("each change is reported once", async (ctx: TurnWorld) => {
  // One turn for each, folded once the agent has dealt with it.
  expect((await settle(ctx)).split("▸ Worked for")).toHaveLength(NEWS.length + 1);
  // The way out stands where the way in did, and keeps the pull request linked.
  const offered = await openActions(ctx);
  expect(offered).toContain("Stop watching");
  expect(offered).not.toContain("Watch for changes");
  await pick(ctx, "Stop watching");
  expect(callsTo(ctx, "watchPullRequest").at(-1)?.[2]).toBe(false);
  expect(statusText(ctx)).toBe("No longer watching #42.");
  expect(await openActions(ctx)).toContain("Watch for changes");
});

// --- linking from a draft ------------------------------------------------------------------------

const draftText = (ctx: World) => findObject(ctx, "composerInput").get("text");

/** Opens a listed thread, with the detail the MC sends for it. */
async function look(ctx: World, title: string, over: object = {}): Promise<void> {
  await selectThread(ctx, title);
  const { id, projectId } = threadNamed(ctx, title);
  ctx.fake!.emitThread({ ...thread(), id, projectId, title, ...over } as never);
  await settle(ctx);
}

step("a draft that has not been sent", async (ctx: World) => {
  await ui(ctx);
  openPullRequest(ctx, 42);
  addThread(ctx, "Older work", { updatedAt: "2020-01-01T00:00:00.000Z" });
  addThread(ctx, "Put away", { archivedAt: "2026-01-01T00:00:00.000Z" });
  change(ctx, () => {});
  await look(ctx, "Tidy logs");
  ctx.fake!.setVcsStatus(vcsStatus());
  await pressKey(ctx, "Ctrl+N");
  await typeText(ctx, "Do the same for carts");
  await settle(ctx);
});

step('the user chooses "Link to this thread"', async (ctx: World) => {
  const offered = await openActions(ctx);
  // The thread behind the draft is not "this thread", so it is not offered to watch either.
  expect(offered).not.toContain("Watch for changes");
  await pick(ctx, "Link to this thread");
});

step(
  "the picker of existing threads opens and the draft's text is untouched",
  async (ctx: World) => {
    expect(labels(ctx)).toEqual(["Tidy logs", "Older work"]);
    expect(select(ctx).options[0]!.description).toBe("shop");
    expect(draftText(ctx)).toBe("Do the same for carts");
    // Leaving it links nothing; choosing one links that thread and leaves the draft as it is.
    await pressKey(ctx, "Escape");
    await settle(ctx);
    expect(callsTo(ctx, "linkPullRequest")).toEqual([]);
    await openActions(ctx);
    await pick(ctx, "Link to this thread");
    await pick(ctx, "Older work");
    const { id } = threadNamed(ctx, "Older work");
    const target = { host: "github.com", repository: "acme/shop", number: 42, url: URL_42 };
    expect(callsTo(ctx, "linkPullRequest")).toEqual([[id, target]]);
    expect(statusText(ctx)).toBe("#42 is linked to Older work.");
    expect(draftText(ctx)).toBe("Do the same for carts");
    expect(ctx.host!.state.get("newThread")).not.toBeNull();

    const pullRequests = [link(null)];
    // The link shows where it can be made, once, and is taken back from the thread itself.
    Object.assign(threadNamed(ctx, "Older work"), { pullRequests });
    change(ctx, () => {});
    await openActions(ctx);
    await pick(ctx, "Link to this thread");
    expect(select(ctx).options[1]!.description).toBe("shop · linked");
    await pick(ctx, "Older work");
    expect(callsTo(ctx, "linkPullRequest")).toHaveLength(1);
    await look(ctx, "Older work", { pullRequests });
    ctx.fake!.setVcsStatus(vcsStatus());
    await openActions(ctx);
    await pick(ctx, "Unlink from this thread");
    expect(callsTo(ctx, "unlinkPullRequest")).toEqual([[id, target]]);
    expect(statusText(ctx)).toBe("#42 is no longer linked.");
  },
);

// The composer's own line for a finished turn: what the thread waits for, and Stop.
step(/^a thread whose only wait is a watch on pull request (\d+)$/, async (ctx: TurnWorld, n) => {
  await openTurns(ctx);
  await startRun(ctx, 60);
  await settleRun(ctx, "completed", 5);
  ctx.fake!.emitThread({
    ...ctx.thread!,
    pendingBackgroundTasks: [
      {
        taskId: `pull-request-watch:github.com/acme/shop#${n}`,
        taskType: "pull_request_watch",
        description: `Watching pull request #${n}`,
      },
    ],
  } as never);
});

step(
  /^the composer's status reads "([^"]*)", with nothing put before it$/,
  async (ctx: World, status: string) => {
    const row = (await settle(ctx)).split("\n").find((line) => line.includes(status))!;
    // The sidebar ends at its rule; the line's own text is the first thing after it.
    expect(row.slice(0, row.indexOf(status)).trimEnd()).toMatch(/(^|│)$/u);
    expect(row).not.toContain("Waiting on");
  },
);

step("the user can still stop the wait from there", async (ctx: World) => {
  await clickText(ctx, "■ Stop");
  await settle(ctx);
  expect(callsTo(ctx, "interrupt")).toEqual([["t1"]]);
});

// --- a watch the MC refuses --------------------------------------------------------------------

const NO_GLAB = "https://gitlab.com/acme/app/-/merge_requests/12: glab is not installed";

step("the MC has no glab command", async (ctx: TurnWorld) => {
  // Wide enough for the reason to stand on one line.
  ctx.columns = 160;
  await openTurns(ctx);
});

step("an agent asks to watch a GitLab merge request", async (ctx: TurnWorld) => {
  ctx.fake!.override("getCommandOutput", async () => ({ output: NO_GLAB, running: false }));
  await startRun(ctx);
  await addItem(ctx, "dynamic_tool", {
    status: "failed",
    toolName: "subscribe_pull_request",
    title: "subscribe_pull_request",
    input: { url: "https://gitlab.com/acme/app/-/merge_requests/12" },
    output: NO_GLAB,
  });
});

step("the request names the missing command and saves no watch", async (ctx: TurnWorld) => {
  expect(await settle(ctx)).toMatch(/subscribe_pull_request ✗ Failed/u);
  await clickText(ctx, "subscribe_pull_request");
  expect(await settle(ctx)).toContain("glab is not installed");
  await settleRun(ctx, "completed", 1);
  expect(hostState(ctx, "pullRequests").rows).toEqual([]);
  expect(await settle(ctx)).not.toContain("Watching pull request");
  // The user who asks for the watch themselves reads the same reason, and nothing is watched.
  openPullRequest(ctx, 42);
  ctx.fake!.override("linkPullRequest", async () => {
    throw new Error("glab is not installed");
  });
  await openActions(ctx);
  await pick(ctx, "Watch for changes");
  expect(statusText(ctx)).toContain("glab is not installed");
  expect(await openActions(ctx)).toContain("Watch for changes");
});

// --- going on with it in a thread --------------------------------------------------------------

interface ContinueWorld extends World {
  linked?: PullRequestLinkedThreadsResult["threads"][number][];
}

const linkedThread = (id: string, title: string, settled: boolean) =>
  ({ id, projectId: "p1", title, archivedAt: null, settled }) as never;

async function serveLinked(ctx: ContinueWorld, threads: ContinueWorld["linked"]) {
  ctx.linked = threads!;
  openPullRequest(ctx, 12);
  await ready(ctx);
  ctx.fake!.override("linkedThreads", async () => ({ threads: ctx.linked! }) as never);
}

step(
  "{string} and {string} work on #12 and {string} is settled",
  (ctx: ContinueWorld, one: string, two: string, settled: string) =>
    serveLinked(
      ctx,
      [one, two].map((title, index) => linkedThread(`t${index + 1}`, title, title === settled)),
    ),
);

step("only the settled thread {string} works on #12", (ctx: ContinueWorld, title: string) =>
  serveLinked(ctx, [linkedThread("t1", title, true)]),
);

const continueIt = async (ctx: World) => {
  await command(ctx, "Pull request actions…");
  await pick(ctx, "#12 Add tax to the cart");
  await pick(ctx, "Continue in a thread…");
};

step("the user continues #12 from the pull requests page", async (ctx: World) => {
  await continueIt(ctx);
  expect(callsTo(ctx, "linkedThreads")).toEqual([
    [{ projectId: "p1", host: "github.com", repository: "acme/shop", number: 12 }],
  ]);
});

step("{string} can be opened directly", (ctx: World, title: string) => {
  expect(labels(ctx)[0]).toBe(title);
});

step(
  "{string} is offered under the pull request's settled threads",
  async (ctx: World, title: string) => {
    expect(labels(ctx)).not.toContain(title);
    await pick(ctx, "Settled threads…");
    expect(labels(ctx)).toEqual([title, "Start a new thread"]);
    await pressKey(ctx, "Escape");
  },
);

step("starting a new thread on #12 is still offered", async (ctx: World) => {
  await continueIt(ctx);
  expect(labels(ctx)).toEqual(["Fix tax", "Settled threads…", "Start a new thread"]);
  await pick(ctx, "Fix tax");
  expect(sidebar(ctx).activeThreadKey).toEndWith("t1");
});

step(
  "the user chooses between opening {string} and starting a new thread",
  async (ctx: World, title: string) => {
    expect(labels(ctx)).toEqual([title, "Start a new thread"]);
    expect(await settle(ctx)).toContain("Settled.");
    await pick(ctx, title);
    expect(sidebar(ctx).activeThreadKey).toEndWith("t1");
  },
);
