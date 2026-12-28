// Steps for what the source-control surfaces show after something changed: the host's reply to
// an action on a pull request, and the branches a checkout made. What the MC reads and what git
// does is proved by the MC's steps; here the client shows the MC's answer at once.
import { expect } from "bun:test";
import { DEFAULT_SERVER_SETTINGS, type PullRequestAction } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import { REPLIES } from "../fakeFeatureClient.ts";
import { focusPanel, gitState, scm, setDetail, settle, vcsStatus } from "../gitWorld.ts";
import { openThreads } from "../twoThreads.ts";
import { pressKey, type World } from "../world.ts";
import { callsTo } from "./composer.steps.ts";
import { newThread, select } from "./controls.steps.ts";
import { link, linked, threadOn } from "./linked-pull-requests.steps.ts";
import { openPullRequest, world } from "./pull-request-actions.steps.ts";
import { answer, command, pick } from "./slice-repository.steps.ts";

const URL_42 = "https://github.com/acme/shop/pull/42";
type Snapshot = Parameters<typeof link>[2];

/** "Tax", with pull request 42 linked, open beside its source-control panel. */
async function openTax(ctx: World, snapshot: Snapshot = {}) {
  ctx.columns = 160;
  const tax = threadOn("Tax", link(42, URL_42, snapshot));
  await openThreads(ctx, [tax]);
  openPullRequest(ctx, 42);
  await focusPanel(ctx);
  await pressKey(ctx, "Escape");
  await settle(ctx);
}

// --- the host's reply ----------------------------------------------------------------------------

const ACTIONS: Record<string, { action: PullRequestAction; press: string[] }> = {
  merges: { action: "merge", press: ["Merge…", "squash"] },
  closes: { action: "close", press: ["Close"] },
  "marks ready for review": { action: "ready", press: ["Mark ready for review"] },
  "turns auto-merge on": {
    action: "enable-auto-merge",
    press: ["Turn on auto-merge…", "squash"],
  },
};

step(
  /^the user (merges|closes|marks ready for review|turns auto-merge on) pull request 42 on GitHub$/,
  async (ctx: World & { asked?: number }, how: string) => {
    const { action, press } = ACTIONS[how]!;
    const isDraft = action === "ready";
    await openTax(ctx, { isDraft });
    const actions = world(ctx);
    actions.viewerActions = [action];
    actions.entry = { ...actions.entry!, isDraft };
    actions.detail = { ...actions.detail!, isDraft };
    expect(await settle(ctx)).toContain(`◰ PR #42 ${isDraft ? "draft" : "open"} Change 42`);
    await command(ctx, "Pull request actions…");
    await pick(ctx, "#42 Add tax to the cart");
    ctx.asked = ctx.fake!.calls.length;
    for (const row of press) await pick(ctx, row);
    await settle(ctx);
    expect(actions.ran.map((ran) => ran.action)).toEqual([action]);
    // The MC puts the reply on the thread's link too, and sends the thread.
    const now = link(42, URL_42, { isDraft, ...REPLIES[action] });
    setDetail(ctx, { ...scm(ctx).detail, pullRequests: [now] });
    await settle(ctx);
  },
);

const SHOWN: Record<string, { card: string; row: string; old?: boolean }> = {
  merged: { card: "merged", row: " · merged", old: true },
  closed: { card: "closed", row: " · closed", old: true },
  "ready for review": { card: "open", row: "" },
  "set to auto-merge": { card: "auto-merge on", row: " · auto-merge on" },
};

step(
  /^the pull request, its row in the list and its thread's card show it (.+) from the host's reply$/,
  async (ctx: World, state: string) => {
    const { card, row, old } = SHOWN[state]!;
    expect(await settle(ctx)).toContain(`◰ PR #42 ${card} Change 42`);
    // Nothing was read to get there: the MC's own word is what the card shows.
    const since = ctx.fake!.calls.slice((ctx as { asked?: number }).asked);
    expect(since.map((call) => call.method).filter((method) => /pull/iu.test(method))).toEqual([
      "runPullRequestAction",
    ]);
    await command(ctx, "Pull request actions…");
    if (old) {
      expect(select(ctx).options.map((option) => option.label)).toEqual(["Closed and merged too…"]);
      await pick(ctx, "Closed and merged too…");
      await settle(ctx);
    }
    expect(select(ctx).options[0]).toMatchObject({
      label: "#42 Add tax to the cart",
      description: `feature/tax → main${row}`,
    });
    await pick(ctx, "#42 Add tax to the cart");
    await settle(ctx);
    expect(select(ctx).title).toBe(`#42 Add tax to the cart${row}`);
  },
);

step("the MC does not read the pull request again to learn it", (ctx: World) => {
  // The MC answers from what it holds unless a client asks for a fresh read, which none does.
  for (const method of ["listPullRequests", "pullRequestDetail"] as const)
    for (const { args } of ctx.fake!.calls.filter((call) => call.method === method))
      expect(JSON.stringify(args)).not.toMatch(/refresh|fresh/u);
});

// --- the branch lists already open ---------------------------------------------------------------

interface ListsWorld extends World {
  worktree?: string;
  /** Lets the checkout under way finish. */
  finish?: () => void;
}

const SHOP = "/workspace/shop";

/** The refs the MC reads: "fix-tax" only once the pull request is checked out. */
function serveBranches(ctx: ListsWorld) {
  ctx.fake!.override("listRefs", async () => {
    const names = ["main", "feature/tax", ...(ctx.worktree ? ["fix-tax"] : [])];
    return {
      refs: names.map((name) => ({
        name,
        current: name === "feature/tax",
        isDefault: name === "main",
        worktreePath: name === "fix-tax" ? ctx.worktree : null,
      })),
      isRepo: true,
      hasPrimaryRemote: true,
      nextCursor: null,
      totalCount: names.length,
    } as never;
  });
}

/** Starts the checkout of #42, which finishes at `finish`. */
async function checkOut(ctx: ListsWorld, branch: string) {
  ctx.fake!.server.pullRequests = [
    {
      number: 42,
      title: "Fix the tax",
      url: URL_42,
      baseBranch: "main",
      headBranch: branch,
      state: "open",
    },
  ];
  ctx.fake!.override("preparePullRequest", async () => {
    await new Promise<void>((resolve) => (ctx.finish = resolve));
    ctx.worktree = `${SHOP}-worktrees/pr-42`;
    return {
      pullRequest: ctx.fake!.server.pullRequests[0],
      branch,
      worktreePath: ctx.worktree,
      isOnPullRequestHead: true,
    } as never;
  });
  await command(ctx, "Check out a pull request…");
  await answer(ctx, "#42");
  await pick(ctx, "Check out in a worktree");
}

const rows = (ctx: World) =>
  Object.fromEntries(select(ctx).options.map((option) => [option.label, option.description]));

step(
  "the user has the branch list and the base list of a new worktree open in {string}",
  async (ctx: ListsWorld) => {
    await openTax(ctx);
    serveBranches(ctx);
    await command(ctx, "Switch or create a branch…");
    expect(Object.keys(rows(ctx))).toEqual(["＋ New branch…", "main", "feature/tax"]);
  },
);

step(
  "the user checks out pull request #42 on the branch {string} in a new worktree",
  async (ctx: ListsWorld, branch: string) => {
    await pressKey(ctx, "Esc");
    await checkOut(ctx, branch);
  },
);

step("both lists show {string} with its worktree", async (ctx: ListsWorld, branch: string) => {
  // The terminal has one list open at a time: the branch list is, as the checkout ends.
  const path = `${SHOP}-worktrees/pr-42`;
  await command(ctx, "Switch or create a branch…");
  expect(Object.keys(rows(ctx))).not.toContain(branch);
  ctx.finish!();
  await settle(ctx);
  expect(rows(ctx)[branch]).toBe(`in a worktree: ${path}`);
  expect(await settle(ctx)).toContain(path);
  await pressKey(ctx, "Esc");

  // Then the base list of a draft in a new worktree, over the same checkout again.
  delete ctx.worktree;
  ctx.host!.dispatch("thread.new", {});
  await settle(ctx);
  ctx.host!.dispatch("newThread.workspaceMode", { mode: "new-worktree" });
  await settle(ctx);
  await checkOut(ctx, branch);
  await command(ctx, "Change base branch");
  expect(select(ctx).title).toBe("base branch");
  expect(Object.keys(rows(ctx))).not.toContain(branch);
  ctx.finish!();
  await settle(ctx);
  expect(rows(ctx)[branch]).toBe("worktree");
});

// --- the branch menu -----------------------------------------------------------------------------

step(
  "the thread's branch has an open pull request with passing checks",
  async (ctx: ListsWorld) => {
    await openTax(ctx, { checksState: "passing" });
    ctx.fake!.setVcsStatus(
      vcsStatus({
        pr: {
          number: 42,
          title: "Change 42",
          url: URL_42,
          baseRef: "main",
          headRef: "feature/42",
          state: "open",
        },
      }),
    );
    expect(await settle(ctx)).toContain("◰ PR #42 open checks ✓");
  },
);

step("the user opens the branch menu", async (ctx: ListsWorld) => {
  serveBranches(ctx);
  await command(ctx, "Switch or create a branch…");
  await settle(ctx);
});

step("the pull request and its checks are still shown", async (ctx: ListsWorld) => {
  expect(select(ctx).open).toBe(true);
  expect(gitState(ctx)).toMatchObject({ prState: "open", prUrl: URL_42 });
  expect(linked(ctx).rows[0]).toMatchObject({ state: "open checks ✓" });
  expect(await settle(ctx)).toContain("◰ PR #42 open checks ✓");
});

// --- the base of a new worktree ------------------------------------------------------------------

step(
  "the user is choosing a new worktree before the checkout's branch has loaded",
  async (ctx: World & { load?: (branch: string) => void }) => {
    scm(ctx, { title: "Tax" });
    // Based on this machine's branches: from origin, the base is the default branch.
    const settings = { ...DEFAULT_SERVER_SETTINGS, newWorktreesStartFromOrigin: false };
    ctx.fake!.override("getServerConfig", (async () => ({ settings })) as never);
    await openTax(ctx);
    setDetail(ctx, { ...scm(ctx).detail, branch: null, worktreePath: null });
    ctx.fake!.override(
      "listRefs",
      () =>
        new Promise((resolve) => {
          ctx.load = (branch) =>
            resolve({
              refs: ["main", branch].map((name) => ({
                name,
                current: name === branch,
                isDefault: name === "main",
                worktreePath: null,
              })),
              isRepo: true,
              hasPrimaryRemote: true,
              nextCursor: null,
              totalCount: 2,
            } as never);
        }),
    );
    await pressKey(ctx, "Ctrl+N");
    await settle(ctx);
    ctx.host!.dispatch("newThread.workspaceMode", { mode: "new-worktree" });
    await settle(ctx);
    expect(newThread(ctx)).toMatchObject({ workspaceMode: "new-worktree", branch: null });
  },
);

step(
  "the checkout's branch loads as {string}",
  async (ctx: World & { load?: (branch: string) => void }, branch: string) => {
    ctx.load!(branch);
    await settle(ctx);
  },
);

step("the new worktree's base is {string}", async (ctx: World, branch: string) => {
  expect(newThread(ctx)?.branch).toBe(branch);
  expect(await settle(ctx)).toContain(`branch ${branch} ▾`);
});

// --- a pull request's own branch -----------------------------------------------------------------

/** The checkouts the MC made: the branch it chose is its answer, never the client's guess. */
interface CheckoutWorld extends World {
  mode?: "local" | "worktree";
  made?: { branch: string; worktreePath: string | null };
  /** The local branches there before. */
  before?: string[];
}

async function takeUp(ctx: CheckoutWorld, choice: string) {
  ctx.fake!.server.pullRequests = [
    {
      number: 42,
      title: "Add tax to the cart",
      url: URL_42,
      baseBranch: "main",
      headBranch: "tax",
      state: "open",
    },
  ];
  ctx.fake!.override("listRefs", async () => {
    const names = [...ctx.before!, ...(ctx.made ? [ctx.made.branch] : [])];
    return {
      refs: names.map((name) => ({
        name,
        current: name === (ctx.made && !ctx.made.worktreePath ? ctx.made.branch : "main"),
        isDefault: name === "main",
        worktreePath: name === ctx.made?.branch ? ctx.made.worktreePath : null,
      })),
      isRepo: true,
      hasPrimaryRemote: true,
      nextCursor: null,
      totalCount: names.length,
    } as never;
  });
  await command(ctx, "Check out a pull request…");
  await answer(ctx, "#42");
  await pick(ctx, choice);
  await settle(ctx);
}

const makes = (ctx: CheckoutWorld, made: { branch: string; worktreePath: string | null }) =>
  ctx.fake!.override("preparePullRequest", async () => {
    ctx.made = made;
    return {
      ...made,
      pullRequest: ctx.fake!.server.pullRequests[0],
      isOnPullRequestHead: true,
    } as never;
  });

step(
  "a local branch already owns the prefix intended for a fork pull request",
  async (ctx: CheckoutWorld) => {
    await openTax(ctx);
    ctx.before = ["main", "hal-c2/pr-42"];
    makes(ctx, { branch: "hal-c2-pr-42/tax", worktreePath: `${SHOP}-worktrees/pr-42` });
  },
);
step("the user opens the pull request in a worktree", (ctx: CheckoutWorld) =>
  takeUp(ctx, "Check out in a worktree"),
);
step(
  "the worktree uses a free branch name and preserves the existing branch",
  async (ctx: CheckoutWorld) => {
    expect(await settle(ctx)).toContain(`#42 is on ${ctx.made!.branch} in`);
    await command(ctx, "Switch or create a branch…");
    expect(rows(ctx)).toMatchObject({
      "hal-c2/pr-42": "local branch",
      [ctx.made!.branch]: `in a worktree: ${ctx.made!.worktreePath}`,
    });
  },
);

step(
  "a GitHub remote fetches only selected branches excluding the pull request branch",
  async (ctx: CheckoutWorld) => {
    await openTax(ctx);
    ctx.before = ["main"];
    makes(ctx, { branch: "tax", worktreePath: null });
  },
);
step("the user checks out that pull request", (ctx: CheckoutWorld) =>
  takeUp(ctx, "Check out here"),
);
step("the new local branch tracks its remote branch", async (ctx: CheckoutWorld) => {
  expect(await settle(ctx)).toContain("#42 is on tax.");
  await command(ctx, "Switch or create a branch…");
  expect(rows(ctx)).toMatchObject({ tax: "current", main: "local branch" });
});
step("only that branch is added to the existing fetch mappings", (ctx: CheckoutWorld) => {
  // The MC alone sets up the remote: the client asks for the checkout and nothing beside it.
  expect(callsTo(ctx, "preparePullRequest").map((call) => call.args[0])).toMatchObject([
    { reference: "#42", mode: "local" },
  ]);
  for (const method of ["createRef", "switchRef", "runGitPull", "runGitStackedAction"] as const)
    expect(callsTo(ctx, method)).toEqual([]);
});
