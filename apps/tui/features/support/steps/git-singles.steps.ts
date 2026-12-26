// Steps for git-action and commit scenarios whose rules are the MC's: what the terminal
// client asks for, and what it shows of the answer. The answers here are the ones the MC
// gives (apps/server-ex/lib/hal_c2/git_actions.ex); its own steps prove them.
import { expect } from "bun:test";
import type { GitRunStackedActionResult } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import {
  changes,
  focusPanel,
  gitState,
  hostMode,
  ready,
  runAction,
  runFromPanel,
  serverResult,
  setCheckout,
  settle,
  statusText,
  vcsStatus,
} from "../gitWorld.ts";
import { pressKey, typeText, type World } from "../world.ts";
import { select } from "./controls.steps.ts";
import { failureText } from "./source-control-failures.steps.ts";

/** The panel as it reads, each wrapped row joined to the next. */
async function panelText(ctx: World): Promise<string> {
  await focusPanel(ctx);
  return (await settle(ctx))
    .split("\n")
    .map((row) => row.replace(/^.*?││\s?/, "").replace(/\s*│\s*$/, ""))
    .join(" ")
    .replace(/\s+/g, " ");
}

// --- a pull request opened, its link unknown ---

step("the checkout has commits on a feature branch with a remote", (ctx: World) => {
  setCheckout(ctx, vcsStatus({ hasUpstream: false, aheadCount: 2 }));
});

step("the host fails to list pull requests once the new one is opened", (ctx: World) => {
  const result = {
    ...serverResult("create_pr"),
    pr: { status: "created", baseBranch: "main", headBranch: "feature/tax" },
    toast: { title: "Created PR", cta: { kind: "none" } },
  } as GitRunStackedActionResult;
  ctx.fake!.setGitOutcome({ kind: "succeed", result });
});

step(
  "the action is reported as having created a pull request for {string}",
  async (ctx: World, branch: string) => {
    // Asked for once: a pull request already open is not opened again.
    expect(ctx.fake!.gitCalls).toHaveLength(1);
    expect(ctx.fake!.gitCalls[0]).toMatchObject({ action: "create_pr" });
    expect(statusText(ctx)).toBe("Created PR");
    expect(gitState(ctx).failed).toBe(false);
    expect(await panelText(ctx)).toContain(`PR opened for ${branch}; its link`);
  },
);

step("no link to it is offered", async (ctx: World) => {
  const text = await panelText(ctx);
  expect(text).not.toContain("http");
  expect(text).not.toContain("undefined");
  expect(gitState(ctx).actions.map((action) => action.label)).not.toContain("View PR");
});

// --- the base branch has no pull request to open ---

// git_actions.ex refuses before it commits or pushes.
const ON_BASE = "is the base branch. Work on another branch to open a pull request.";

step(
  "the thread's checkout is on {string}, the repository's base branch",
  (ctx: World, branch: string) => {
    setCheckout(ctx, vcsStatus({ ...changes("src/cart.ts"), refName: branch, isDefaultRef: true }));
    ctx.fake!.setGitOutcome({ kind: "fail", message: `${branch} ${ON_BASE}` });
  },
);

step("the user runs Commit, push & PR", async (ctx: World) => {
  await runAction(ctx, "Commit, push & PR");
  // The client asks first on the default branch; the user goes on there.
  const go = select(ctx).options.findIndex((option) => option.label.startsWith("Continue"));
  expect(go).toBeGreaterThanOrEqual(0);
  while (select(ctx).index !== go) await pressKey(ctx, "Down");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(hostMode(ctx)).toBe("commit");
  await typeText(ctx, "Add tax to the cart");
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

step("nothing is pushed and no pull request is opened", async (ctx: World) => {
  // One action, refused whole: the client does not go on to push or open one by itself.
  expect(ctx.fake!.gitCalls).toHaveLength(1);
  expect(ctx.fake!.gitCalls[0]).toMatchObject({ action: "commit_push_pr" });
  expect(ctx.fake!.gitCalls[0]).not.toHaveProperty("featureBranch");
  expect(gitState(ctx).failed).toBe(true);
  expect(gitState(ctx).busy).toBe(false);
  const text = await panelText(ctx);
  expect(text).not.toContain("Pushed");
  expect(text).not.toContain("Created PR");
});

step("the user is told to work on another branch first", async (ctx: World) => {
  expect(await failureText(ctx)).toContain(`main ${ON_BASE}`);
});

// --- a first commit's net changes ---

step(
  "the user staged a new one-line file and replaced that line without staging again",
  (ctx: World) => {
    // The MC compares the file as it is with no commit at all: one line, whatever is staged.
    const files = [{ path: "rate.ts", insertions: 1, deletions: 0 }];
    setCheckout(
      ctx,
      vcsStatus({
        refName: "main",
        isDefaultRef: true,
        hasPrimaryRemote: false,
        hasUpstream: false,
        hasWorkingTreeChanges: true,
        workingTree: { files, insertions: 1, deletions: 0 },
      }),
    );
  },
);

step("the user prepares the first commit with all changes", async (ctx: World) => {
  await ready(ctx);
  await runFromPanel(ctx, "Commit");
  if (select(ctx).open) await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(hostMode(ctx)).toBe("commit");
  await pressKey(ctx, "Ctrl+F");
  await settle(ctx);
});

step("the file shows one addition and no deletions", async (ctx: World) => {
  expect(select(ctx).title).toBe("Commit 1 of 1 files");
  expect(await settle(ctx)).toMatch(/\[x\] rate\.ts {2}\+1 -0\s/);
});

// --- the subject the writer gave a commit ---

step("the user chose Conventional Commits for generated messages", async (ctx: World) => {
  setCheckout(ctx, vcsStatus(changes("src/api.ts")));
  await ready(ctx);
});

step("the writer proposes {string}", async (ctx: World, proposed: string) => {
  // The MC lowers the description's first letter before it commits, and answers with that.
  const subject = proposed.replace(/: ./, (start) => start.toLowerCase());
  expect(subject).not.toBe(proposed);
  ctx.fake!.setGitOutcome({ kind: "succeed", result: serverResult("commit", { subject }) });
  await runFromPanel(ctx, "Commit");
  await pressKey(ctx, "Tab");
  await settle(ctx);
});

step("the suggested subject is {string}", async (ctx: World, subject: string) => {
  // Sent with no message of the user's, so the subject is the writer's.
  expect(ctx.fake!.gitCalls).toHaveLength(1);
  expect(ctx.fake!.gitCalls[0]).not.toHaveProperty("commitMessage");
  expect(await panelText(ctx)).toContain(`Message: ${subject}`);
});
