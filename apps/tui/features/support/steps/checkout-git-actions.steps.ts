// Steps for git actions that stay with the checkout they were started in, a remote that is
// not called origin, and searching a list of branches.
import { expect } from "bun:test";
import type { GitActionProgressEvent, GitRunStackedActionResult } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import {
  changes,
  gitState,
  hostMode,
  ready,
  runFromPanel,
  scm,
  serverResult,
  setCheckout,
  settle,
  statusText,
  vcsStatus,
} from "../gitWorld.ts";
import { clickText } from "../threadUi.ts";
import { deferred } from "../threadWorld.ts";
import { goTo, openThreads, type ThreadIn } from "../twoThreads.ts";
import { clickObject, findObject, pressKey, typeText, type World } from "../world.ts";
import { newThread, select } from "./controls.steps.ts";
import { command } from "./slice-repository.steps.ts";

interface CheckoutWorld extends World {
  threads?: ThreadIn[];
  remote?: string;
  branches?: string[];
  chosenFrom?: string;
  firstFound?: string;
}

// --- a remote with another name -------------------------------------------------------------

step("the checkout's only remote is {string}", (ctx: CheckoutWorld, remote: string) => {
  ctx.remote = remote;
});

step("the checkout is on a branch with commits that were never pushed", (ctx: CheckoutWorld) => {
  expect(ctx.remote).toBe("github");
  // The MC counts the only remote as the primary one, whatever its name (vcs.ex).
  setCheckout(ctx, vcsStatus({ hasUpstream: false, aheadCount: 2, hasPrimaryRemote: true }));
});

const offered = (ctx: World) =>
  gitState(ctx)
    .actions.filter((action) => !action.disabled)
    .map((action) => action.label);

step("the git menu offers pushing and creating a pull request", async (ctx: World) => {
  const screen = await settle(ctx);
  for (const label of ["Push", "Create PR"]) {
    expect(offered(ctx)).toContain(label);
    expect(screen).toContain(label);
  }
  await runFromPanel(ctx, "Push");
  expect(ctx.fake!.gitCalls).toMatchObject([{ action: "push", cwd: "/workspace/shop" }]);
});

step("{string} is not recommended", async (ctx: World, label: string) => {
  expect(gitState(ctx).actions.length).toBeGreaterThan(0);
  expect(gitState(ctx).actions.map((action) => action.label)).not.toContain(label);
  expect(await settle(ctx)).not.toContain(label);
});

// --- the thread the user switched to ----------------------------------------------------------

step(
  "the thread {string} works in the worktree on {string}",
  (ctx: CheckoutWorld, title: string, branch: string) => {
    (ctx.threads ??= []).push({
      id: `t-${title.toLowerCase()}`,
      title,
      branch,
      worktreePath: `/worktrees/${branch.replace("/", "-")}`,
    });
  },
);

const named = (ctx: CheckoutWorld, title: string) =>
  ctx.threads!.find((each) => each.title === title)!;

/** The pull request the running action opens once it is let go. */
let running = deferred<GitRunStackedActionResult>();
let report: (event: GitActionProgressEvent) => void = () => {};

step(
  "the user goes from {string} to {string} and runs {string}",
  async (ctx: CheckoutWorld, from: string, to: string, action: string) => {
    scm(ctx, { title: from }).status = vcsStatus(changes("src/cart.ts"));
    await openThreads(ctx, [named(ctx, from), named(ctx, to)]);
    ctx.fake!.setVcsStatus(vcsStatus(changes("src/cart.ts")));
    running = deferred();
    ctx.fake!.override("runGitStackedAction", ((
      _input: unknown,
      onProgress: (event: GitActionProgressEvent) => void,
    ) => {
      report = onProgress;
      return running.promise;
    }) as never);
    await goTo(ctx, named(ctx, to));
    await runFromPanel(ctx, action);
    expect(hostMode(ctx)).toBe("commit");
    await typeText(ctx, "Explain the tax");
    await pressKey(ctx, "Enter");
    await settle(ctx);
  },
);

step(
  "the commit, push and pull request are made in the {string} worktree",
  (ctx: CheckoutWorld, branch: string) => {
    const { worktreePath } = ctx.threads!.find((each) => each.branch === branch)!;
    expect(ctx.fake!.gitCalls).toEqual([
      {
        method: "runGitStackedAction",
        cwd: worktreePath,
        action: "commit_push_pr",
        commitMessage: "Explain the tax",
      },
    ]);
  },
);

step("its progress and result are shown on {string}", async (ctx: CheckoutWorld, title: string) => {
  const other = ctx.threads!.find((each) => each.title !== title)!;
  const here = named(ctx, title);
  const phase = (label: string, name: string) =>
    report({ kind: "phase_started", phase: name, label } as never);
  phase("Pushing…", "push");
  let screen = await settle(ctx);
  expect(gitState(ctx).busy).toBe(true);
  expect(screen).toContain("Pushing…");

  // The other thread's checkout runs nothing, then or while more is reported.
  await goTo(ctx, other);
  const quiet = async () => {
    screen = await settle(ctx);
    const { busy, progress, log } = gitState(ctx);
    expect([busy, progress, log.length]).toEqual([false, null, 0]);
    expect(screen).not.toContain("Pushing…");
    expect(screen).not.toContain("Creating PR…");
    expect(screen).not.toContain("Created PR #43");
    expect(statusText(ctx)).not.toContain("PR");
  };
  await quiet();
  phase("Creating PR…", "pr");
  await quiet();
  await goTo(ctx, here);
  expect(await settle(ctx)).toContain("Creating PR…");

  // The answer comes while the user is away again: it waits on the thread it belongs to.
  await goTo(ctx, other);
  running.resolve(serverResult("commit_push_pr", { subject: "Explain the tax" }));
  await quiet();
  await goTo(ctx, here);
  screen = await settle(ctx);
  expect(gitState(ctx)).toMatchObject({ busy: false, progress: null });
  expect(statusText(ctx)).toBe("Created PR #43");
  expect(screen).toContain("✓ Created PR #43");
});

// --- searching the branches ----------------------------------------------------------------------

step(
  "{string} has the branches {string}, {string} and {string}",
  (ctx: CheckoutWorld, _repo: string, ...names: string[]) => {
    ctx.branches = names;
  },
);

/** The checkout is on "feature/tax", which the list's "New branch…" row names as well. */
async function listBranches(ctx: CheckoutWorld): Promise<void> {
  setCheckout(ctx, vcsStatus());
  await ready(ctx);
  ctx.fake!.override("listRefs", (async () => ({
    // The one checked out comes last here: the search picks what it lists first.
    refs: ctx
      .branches!.toSorted()
      .toReversed()
      .map((name) => ({
        name,
        current: name === "feature/tax",
        isDefault: name === "main",
        worktreePath: null,
      })),
    isRepo: true,
    hasPrimaryRemote: true,
    nextCursor: null,
    totalCount: ctx.branches!.length,
  })) as never);
}

async function searchFor(ctx: CheckoutWorld, query: string): Promise<void> {
  expect(select(ctx).searchable).toBe(true);
  await typeText(ctx, query);
  await settle(ctx);
  const shown = select(ctx);
  expect(shown.query).toBe(query);
  // The first result is highlighted, and it is a branch the search found.
  expect(shown.index).toBe(0);
  ctx.firstFound = shown.options[0]!.label;
  expect(ctx.branches!.filter((name) => name.includes(query))).toContain(ctx.firstFound);
  expect(findObject(ctx, "selectSearch").get("text")).toBe(query);
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(select(ctx).open).toBe(false);
}

step(
  "the user searches the branch list for {string} and presses Enter",
  async (ctx: CheckoutWorld, query: string) => {
    await listBranches(ctx);
    await command(ctx, "Switch or create a branch…");
    ctx.chosenFrom = "branch list";
    await searchFor(ctx, query);
  },
);

step(
  "the user searches the base picker of a new worktree for {string} and presses Enter",
  async (ctx: CheckoutWorld, query: string) => {
    await listBranches(ctx);
    await pressKey(ctx, "Ctrl+N");
    await settle(ctx);
    await clickObject(ctx, "composerWorkspace");
    await clickText(ctx, "New worktree");
    await clickObject(ctx, "composerBranch");
    await settle(ctx);
    expect(select(ctx)).toMatchObject({ open: true, title: "base branch" });
    ctx.chosenFrom = "base picker";
    await searchFor(ctx, query);
  },
);

step(
  "the first branch listed for {string} is chosen",
  async (ctx: CheckoutWorld, query: string) => {
    expect(ctx.firstFound).toContain(query);
    if (ctx.chosenFrom === "branch list") {
      const switched = ctx.fake!.calls.filter((call) => call.method === "switchRef");
      expect(switched.map((call) => call.args)).toEqual([["/workspace/shop", ctx.firstFound!]]);
      return;
    }
    expect(newThread(ctx)).toMatchObject({ workspaceMode: "new-worktree", branch: ctx.firstFound });
    expect(await settle(ctx)).toContain(`${ctx.firstFound} ▾`);
  },
);
