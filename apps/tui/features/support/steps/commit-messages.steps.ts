// source-control/commit-and-generated-messages.feature as the terminal client delivers it. The
// MC proves what it writes and creates; here the client shows the pull request the MC answered
// with, and its link, when the branch already had one.
import { expect } from "bun:test";
import type { GitRunStackedActionResult } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import {
  focusPanel,
  gitState,
  hostMode,
  PR_URL,
  runFromPanel,
  serverResult,
  setCheckout,
  settle,
  statusText,
  vcsStatus,
} from "../gitWorld.ts";
import { pressKey, typeText, type World } from "../world.ts";

step(
  "the branch {string} is pushed and has the open pull request #{int}",
  (ctx: World, branch: string, number: number) => {
    setCheckout(
      ctx,
      vcsStatus({
        refName: branch,
        pr: {
          number,
          title: "Add tax to the cart",
          url: PR_URL,
          baseRef: "main",
          headRef: branch,
          state: "open",
        },
      }),
    );
    ctx.fake!.setGitOutcome({
      kind: "succeed",
      result: {
        action: "create_pr",
        branch: { status: "skipped_not_requested" },
        commit: { status: "skipped_not_requested" },
        push: { status: "skipped_not_requested" },
        pr: {
          status: "opened_existing",
          number,
          url: PR_URL,
          baseBranch: "main",
          headBranch: branch,
        },
        toast: {
          title: `Opened PR #${number}`,
          cta: { kind: "open_pr", label: "View PR", url: PR_URL },
        },
      } as unknown as GitRunStackedActionResult,
    });
  },
);

step("no text is written and nothing is created on the host", async (ctx: World) => {
  await settle(ctx);
  // One request, and no commit step in it: the MC decides there is nothing to write or create.
  expect(ctx.fake!.gitCalls).toEqual([
    { method: "runGitStackedAction", cwd: expect.any(String), action: "create_pr" },
  ]);
});

step(
  "the result is the existing pull request #{int} with its link",
  async (ctx: World, number: number) => {
    expect(statusText(ctx)).toBe(`Opened PR #${number}`);
    await focusPanel(ctx);
    await settle(ctx);
    expect(gitState(ctx).log.map((line) => line.text.trim())).toContain(PR_URL);
  },
);

// --- a merge resolved entirely in favour of the current branch ----------------------------

// The tree is clean, but the MC's status says a merge waits on its commit.
step("a resolved merge has no changes against HEAD", (ctx: World) => {
  setCheckout(ctx, vcsStatus({ mergeInProgress: true }));
  ctx.fake!.setGitOutcome({
    kind: "succeed",
    result: serverResult("commit", { subject: "Merge branch 'theirs'" }),
  });
});

step("the user commits", async (ctx: World) => {
  await runFromPanel(ctx, "Commit");
  expect(hostMode(ctx)).toBe("commit");
  await typeText(ctx, "Merge branch 'theirs'");
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

// The MC records the second parent; the client asks it to commit and shows the commit.
step("the merge commit records both parents", async (ctx: World) => {
  const screen = await settle(ctx);
  expect(ctx.fake!.gitCalls).toEqual([
    {
      method: "runGitStackedAction",
      cwd: expect.any(String),
      action: "commit",
      commitMessage: "Merge branch 'theirs'",
    },
  ]);
  expect(statusText(ctx)).toBe("Committed 1a2b3c4");
  expect(screen).toContain("Committed 1a2b3c4");
});
