// Steps for source-control/commit-and-generated-messages.feature, errors.feature,
// push-pull-and-default-branch.feature and status-and-changes.feature as the
// terminal client runs them through its source-control panel.
import { expect } from "bun:test";

import type { GitRunStackedActionResult, GitStackedAction } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import {
  changes,
  focusPanel,
  gitState,
  hostMode,
  moveTo,
  PR_URL,
  runAction,
  runFromPanel,
  scm,
  serverResult,
  setCheckout,
  settle,
  statusText,
  vcsStatus,
} from "../gitWorld.ts";
import { pressKey, typeText, type World } from "../world.ts";

const CWD = "/workspace/shop";

/** Start the Commit menu entry and stop at its message prompt. */
async function startCommit(ctx: World): Promise<void> {
  await runFromPanel(ctx, "Commit");
  expect(hostMode(ctx)).toBe("commit");
}

// --- setup ---

step("a connected environment with the project {string} in a git repository", (ctx: World) => {
  scm(ctx);
});

step(
  "a connected environment with a thread in the git project {string} with the remote {string}",
  (ctx: World) => {
    scm(ctx);
  },
);

step("the user has changed {string} and {string}", (ctx: World, a: string, b: string) => {
  setCheckout(ctx, vcsStatus(changes(a, b)));
});

step("the working tree is clean", (ctx: World) => setCheckout(ctx, vcsStatus()));

step("the working tree is clean and the branch is ahead of its upstream", (ctx: World) =>
  setCheckout(ctx, vcsStatus({ aheadCount: 1 })),
);

step(
  "{string} tracks {string} and is {int} commit ahead",
  (ctx: World, branch: string, _upstream: string, ahead: number) => {
    setCheckout(ctx, vcsStatus({ refName: branch, aheadCount: ahead }));
    ctx.fake!.setGitOutcome({ kind: "succeed", result: serverResult("push") });
  },
);

step(
  "{string} is {int} commits behind its upstream and has no local commits",
  (ctx: World, branch: string, behind: number) => {
    setCheckout(ctx, vcsStatus({ refName: branch, behindCount: behind }));
  },
);

step("the push will be rejected by the remote", (ctx: World) => {
  setCheckout(ctx, vcsStatus({ aheadCount: 1 }));
  ctx.fake!.setGitOutcome({
    kind: "fail",
    message: "! [rejected] feature/tax -> feature/tax (fetch first)",
  });
});

// A refusal the MC knows the remedy of: the panel lists it first.
step(
  /^the push will be refused, offering "([^"]+)" to (open|copy) "([^"]+)"$/,
  (ctx: World, label: string, verb: string, target: string) => {
    setCheckout(ctx, vcsStatus({ aheadCount: 1 }));
    ctx.fake!.setGitOutcome({
      kind: "fail",
      message: "git push failed: refused",
      remedy:
        verb === "open"
          ? { kind: "open_url", label, url: target }
          : { kind: "copy_command", label, command: target },
    });
  },
);

step("the highlighted git action is {string}", async (ctx: World, label: string) => {
  await settle(ctx);
  const git = gitState(ctx);
  expect(git.actions[git.selectedIndex]?.label).toBe(label);
});

step("the push will go through and the user pushes from the panel again", async (ctx: World) => {
  ctx.fake!.setGitOutcome({ kind: "succeed" });
  await moveTo(ctx, "Push");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(
    ctx.fake!.gitCalls.filter((call) => "action" in call && call.action === "push"),
  ).toHaveLength(2);
});

step("the user chooses {string} on the failure", async (ctx: World, label: string) => {
  expect(gitState(ctx).actions[0]).toMatchObject({ id: "remedy", label });
  await runFromPanel(ctx, label);
});

// The terminal opens a link with a Ctrl-click on it (OSC 8); Enter copies it.
step("the browser opens {string}", async (ctx: World, url: string) => {
  await settle(ctx);
  expect(gitState(ctx).actions[0]).toMatchObject({ id: "remedy", kind: "url", url });
  expect(ctx.clipboard ?? []).toEqual([url]);
  expect(statusText(ctx)).toBe(`Link copied: ${url}`);
});

step("the failure is still shown", async (ctx: World) => {
  const screen = await settle(ctx);
  expect(gitState(ctx).failed).toBe(true);
  expect(screen).toContain("git push failed: refused");
});

// --- committing ---

step("the user commits with the message {string}", async (ctx: World, message: string) => {
  ctx.fake!.setGitOutcome({
    kind: "succeed",
    result: serverResult("commit", { subject: message }),
  });
  await startCommit(ctx);
  await typeText(ctx, message);
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

step("a commit {string} holds both files", async (ctx: World, message: string) => {
  await settle(ctx);
  expect(ctx.fake!.gitCalls).toEqual([
    { method: "runGitStackedAction", cwd: CWD, action: "commit", commitMessage: message },
  ]);
  // The server commits the whole working tree the panel summed up.
  expect(gitState(ctx).changesLine).toBe("2 files · +6 -2");
  expect(scm(ctx).status!.workingTree.files.map((file) => file.path)).toEqual([
    "src/cart.ts",
    "src/tax.ts",
  ]);
});

step("the user is told the commit was made with its short hash", async (ctx: World) => {
  const screen = await settle(ctx);
  expect(statusText(ctx)).toBe("Committed 1a2b3c4");
  expect(screen).toContain("Committed 1a2b3c4");
});

step("the user commits from the terminal client with an empty message", async (ctx: World) => {
  await startCommit(ctx);
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

step("nothing is committed", async (ctx: World & { indexLocked?: boolean }) => {
  await settle(ctx);
  if (!ctx.indexLocked) {
    expect(ctx.fake!.gitCalls).toEqual([]);
    return;
  }
  // The MC was asked and refused at the reset, before committing.
  expect(ctx.fake!.gitCalls).toMatchObject([{ filePaths: ["src/cart.ts"] }]);
  expect(gitState(ctx).changesLine).toBe("2 files · +6 -2");
  expect(statusText(ctx)).not.toContain("Committed");
});

step("the user starts a commit and then cancels it", async (ctx: World) => {
  await startCommit(ctx);
  await typeText(ctx, "wip");
  await pressKey(ctx, "Esc");
  await settle(ctx);
});

step("nothing is committed and both files are still changed", async (ctx: World) => {
  const screen = await settle(ctx);
  expect(ctx.fake!.gitCalls).toEqual([]);
  expect(gitState(ctx).commitPrompt).toBeNull();
  expect(gitState(ctx).changesLine).toBe("2 files · +6 -2");
  // the panel sums the tree up on one line; it lists no files.
  expect(screen).toContain("2 files · +6 -2");
  expect(scm(ctx).status!.workingTree.files.map((file) => file.path)).toEqual([
    "src/cart.ts",
    "src/tax.ts",
  ]);
});

step("the user runs a commit from the terminal client", (ctx: World) => runAction(ctx, "Commit"));
step("the user runs commit and push from the terminal client", (ctx: World) =>
  runAction(ctx, "Commit & push"),
);

step("no commit message is asked for and the branch is pushed", async (ctx: World) => {
  await settle(ctx);
  expect(ctx.fake!.gitCalls).toEqual([{ method: "runGitStackedAction", cwd: CWD, action: "push" }]);
  expect(gitState(ctx).commitPrompt).toBeNull();
  expect(hostMode(ctx)).not.toBe("commit");
});

// --- pushing and pulling ---

step("the user pushes", (ctx: World) => runAction(ctx, "Push"));
step("the user pushes from the terminal client", (ctx: World) => runAction(ctx, "Push"));

step("{string} has the new commit", async (ctx: World) => {
  await settle(ctx);
  expect(ctx.fake!.gitCalls).toEqual([{ method: "runGitStackedAction", cwd: CWD, action: "push" }]);
});

step("the user is told where the branch was pushed", async (ctx: World) => {
  const screen = await settle(ctx);
  expect(statusText(ctx)).toBe("Pushed to origin/feature/tax");
  expect(screen).toContain("Pushed to origin/feature/tax");
});

// --- push destinations (upstream #24047, #36695) ---
// A branch that tracks one remote and pushes to another: the terminal client asks
// the MC once and shows where the work went.

/** The MC's result for a push to `pushedTo`, opening a pull request from `head` when given. */
function pushedResult(
  action: GitStackedAction,
  branch: string,
  pushedTo: string,
  head?: string,
): GitRunStackedActionResult {
  return {
    action,
    branch: { status: "skipped_not_requested" },
    commit: { status: "skipped_not_requested" },
    push: { status: "pushed", branch, upstreamBranch: pushedTo, setUpstream: false },
    pr: head
      ? { status: "created", number: 42, url: PR_URL, baseBranch: "main", headBranch: head }
      : { status: "skipped_not_requested" },
    toast: head
      ? { title: "Created PR #42", cta: { kind: "open_pr", label: "View PR", url: PR_URL } }
      : { title: `Pushed to ${pushedTo}`, cta: { kind: "none" } },
  } as unknown as GitRunStackedActionResult;
}

/** The client asked for `action` once (no separate push first), and listed the push before the PR. */
async function pullRequestAfterPush(ctx: World): Promise<void> {
  await settle(ctx);
  expect(ctx.fake!.gitCalls).toEqual([
    { method: "runGitStackedAction", cwd: CWD, action: "create_pr" },
  ]);
  expect(statusText(ctx)).toBe("Created PR #42");
  // The panel's log lists what the MC did: the push, then the pull request.
  await focusPanel(ctx);
  const screen = await settle(ctx);
  const phases = gitState(ctx)
    .log.filter((line) => line.kind === "phase")
    .map((line) => line.text);
  expect(phases).toEqual(["▸ Pushing", "▸ Creating pull request"]);
  expect(screen).toContain("▸ Creating pull request");
}

step(
  "the branch is level with its upstream in the fetch repository but absent from the push repository",
  (ctx: World) => {
    setCheckout(ctx, vcsStatus());
    ctx.fake!.setGitOutcome({
      kind: "succeed",
      result: pushedResult("create_pr", "feature/tax", "origin/feature/tax", "forker:feature/tax"),
    });
  },
);

step("the user creates a pull request", (ctx: World) => runAction(ctx, "Create PR"));

step(
  "the branch is published to the push repository before the pull request opens",
  pullRequestAfterPush,
);

step(
  "{string} tracks {string} but Git is configured to push to {string}",
  (ctx: World, branch: string, _upstream: string, remote: string) => {
    setCheckout(ctx, vcsStatus({ refName: branch, aheadCount: 1 }));
    ctx.fake!.setGitOutcome({
      kind: "succeed",
      result: pushedResult("push", branch, `${remote}/${branch}`),
    });
  },
);

step("the user pushes {string}", async (ctx: World, branch: string) => {
  expect(scm(ctx).status?.refName).toBe(branch);
  await runAction(ctx, "Push");
});

step(
  "the commits go to {string} and the branch still tracks {string}",
  async (ctx: World, destination: string) => {
    const screen = await settle(ctx);
    expect(ctx.fake!.gitCalls).toEqual([
      { method: "runGitStackedAction", cwd: CWD, action: "push" },
    ]);
    expect(statusText(ctx)).toBe(`Pushed to ${destination}`);
    expect(screen).toContain(`Pushed to ${destination}`);
    // The branch keeps its upstream: the panel still measures it against one.
    expect(gitState(ctx).syncLine).not.toBe("");
  },
);

step(
  "{string} matches its upstream but the configured push remote lacks the branch",
  (ctx: World, branch: string) => {
    setCheckout(ctx, vcsStatus({ refName: branch }));
    ctx.fake!.setGitOutcome({
      kind: "succeed",
      result: pushedResult("create_pr", branch, `fork/${branch}`, `forker:${branch}`),
    });
  },
);

// Level with its upstream, pushing and opening a pull request is Create PR, which
// pushes first (the MC's create_pr runs the push step).
step("the user pushes and creates a pull request", (ctx: World) => runAction(ctx, "Create PR"));

step(
  "the new pull request uses the newly published branch on the push remote as its head",
  pullRequestAfterPush,
);

step("the user pulls", async (ctx: World) => {
  // The server fast-forwards, then the status stream reports the new position.
  const state = scm(ctx);
  const refName = state.status?.refName ?? null;
  state.onPull = () => setCheckout(ctx, vcsStatus({ refName }));
  await runAction(ctx, "Pull");
});

step("the branch has the {int} new commits", async (ctx: World) => {
  const screen = await settle(ctx);
  expect(ctx.fake!.gitCalls).toEqual([{ method: "runGitPull", cwd: CWD }]);
  expect(statusText(ctx)).toBe("Pulled.");
  expect(gitState(ctx).syncLine).toBe("up to date with upstream");
  expect(screen).toContain("up to date with upstream");
});

step("the current branch tracks the local branch {string}", (ctx: World, upstream: string) => {
  setCheckout(ctx, vcsStatus({ upstreamRef: upstream, aheadCount: 2, behindCount: 1 }));
});

step("the user checks sync status", (ctx: World) => focusPanel(ctx));

step(
  "the upstream is {string} with its ahead and behind counts",
  async (ctx: World, upstream: string) => {
    const screen = await settle(ctx);
    expect(gitState(ctx).syncLine).toBe(`↑2 ↓1 ${upstream}`);
    expect(screen).toContain(`↑2 ↓1 ${upstream}`);
  },
);

step("the status line reads the failure starting {string}", async (ctx: World, prefix: string) => {
  const screen = await settle(ctx);
  const status = ctx.host!.state.get("status") as { text: string; kind: string };
  expect(status.text.startsWith(prefix)).toBe(true);
  expect(status.text).toContain("[rejected]");
  expect(status.kind).toBe("error");
  expect(screen).toContain(prefix);
});

// --- status ---

// "the user is looking at a thread in {string}" is threads.steps.ts (its git world opens the panel).

step("the agent's turn ends after editing a file", async (ctx: World) => {
  setCheckout(ctx, vcsStatus(changes("src/cart.ts")));
  await settle(ctx);
});

step(
  "the thread's status shows the new change without the user asking for a refresh",
  async (ctx: World) => {
    const screen = await settle(ctx);
    expect(gitState(ctx).changesLine).toBe("1 file · +3 -1");
    expect(screen).toContain("1 file · +3 -1");
    expect(ctx.fake!.gitCalls).toEqual([]);
  },
);
