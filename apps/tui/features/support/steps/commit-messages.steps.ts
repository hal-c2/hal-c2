// source-control/commit-and-generated-messages.feature as the terminal client delivers it. The
// MC proves what it writes and creates; here the client shows the pull request the MC answered
// with, its title and base and its link, the refusal of a commit the MC will not make, and the
// commit that concludes a merge whose tree matches HEAD.
import { expect } from "bun:test";
import type { GitRunStackedActionResult } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import { pressKey, typeText } from "../world.ts";
import {
  changes,
  focusPanel,
  gitState,
  hostMode,
  PR_URL,
  runAction,
  runFromPanel,
  serverResult,
  setCheckout,
  settle,
  statusText,
  vcsStatus,
} from "../gitWorld.ts";
import type { World } from "../world.ts";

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

// --- the pull request the MC opened: what it targets and what it is called ---

/** A branch with commits ahead of the default and no pull request: Create PR is offered. */
function readyForPr(ctx: World): void {
  setCheckout(ctx, vcsStatus({ aheadOfDefaultCount: 2 } as Parameters<typeof vcsStatus>[0]));
}

/** What the MC answers a Create PR with: the pull request it opened, into this base. */
function opened(ctx: World, base: string, title = "Add tax to the cart"): void {
  readyForPr(ctx);
  ctx.fake!.setGitOutcome({
    kind: "succeed",
    result: {
      action: "create_pr",
      branch: { status: "skipped_not_requested" },
      commit: { status: "skipped_not_requested" },
      push: { status: "skipped_not_requested" },
      pr: {
        status: "created",
        number: 43,
        url: "https://github.com/acme/shop/pull/43",
        baseBranch: base,
        headBranch: "feature/tax",
        title,
      },
      toast: {
        title: "Created PR #43",
        cta: { kind: "open_pr", label: "View PR", url: "https://github.com/acme/shop/pull/43" },
      },
    } as unknown as GitRunStackedActionResult,
  });
}

// The MC resolves the base (a recorded merge base, the branch's upstream, the host's default);
// the client shows the branch the MC chose, so each situation is the answer the MC gives for it.
const BASE_BY_SITUATION: Record<string, string> = {
  [`"feature/tax" has the recorded merge base "release" and the host's default is "main"`]:
    "release",
  [`"feature/tax" tracks "origin/develop" and is not from a fork`]: "develop",
  [`"feature/tax" tracks a branch of the same name and the host's default is "trunk"`]: "trunk",
  [`the host cannot be asked and the remote's default branch is "master"`]: "master",
  [`nothing records a default branch`]: "main",
};
for (const [situation, base] of Object.entries(BASE_BY_SITUATION)) {
  step(situation, (ctx: World) => opened(ctx, base));
}

step(
  /^"feature\/tax" has the recorded merge base (?:the commit|the tag|the revision) "[^"]+" and the host's default is "main"$/,
  (ctx: World) => opened(ctx, "main"),
);

step(/^"feature\/tax" has the recorded merge base "([^"]+)"$/, (ctx: World, ref: string) =>
  opened(ctx, ref.replace(/^origin\//, "")),
);

step("the pull request targets {string}", async (ctx: World, base: string) => {
  await settle(ctx);
  expect(ctx.fake!.gitCalls).toEqual([
    { method: "runGitStackedAction", cwd: expect.any(String), action: "create_pr" },
  ]);
  await focusPanel(ctx);
  await settle(ctx);
  expect(gitState(ctx).log.map((line) => line.text.trim())).toContainEqual(
    expect.stringMatching(new RegExp(`^PR #43 → ${base}: `)),
  );
});

step("the thread's checkout is on the feature branch {string}", (ctx: World, branch: string) => {
  setCheckout(ctx, vcsStatus({ refName: branch }));
});

step("the writer model answers the pull request title with nothing", async (ctx: World) => {
  // The MC's writer falls back to a generic title; the client shows the title it was given.
  opened(ctx, "main", "Update project changes");
  await runAction(ctx, "Create PR");
});

step("the pull request title is {string}", async (ctx: World, title: string) => {
  await settle(ctx);
  await focusPanel(ctx);
  await settle(ctx);
  expect(gitState(ctx).log.map((line) => line.text.trim())).toContain(`PR #43 → main: ${title}`);
});

// --- a commit the MC refuses ---

step("Git decodes a UTF-16 working file containing unresolved merge markers", (ctx: World) => {
  setCheckout(ctx, vcsStatus(changes("notes.txt")));
  ctx.fake!.setGitOutcome({
    kind: "fail",
    message:
      "Cannot commit: notes.txt still has unresolved conflict markers. Resolve the conflicts first.",
  });
});

step("the user tries to commit all changes", async (ctx: World) => {
  await runFromPanel(ctx, "Commit");
  await typeText(ctx, "Resolve notes");
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

step("the commit is refused before staging the file", async (ctx: World) => {
  await settle(ctx);
  expect(ctx.fake!.gitCalls).toEqual([
    {
      method: "runGitStackedAction",
      cwd: expect.any(String),
      action: "commit",
      commitMessage: "Resolve notes",
    },
  ]);
  expect(statusText(ctx)).toContain("Git failed");
  await focusPanel(ctx);
  await settle(ctx);
  const errors = gitState(ctx)
    .log.filter((line) => line.kind === "error")
    .map((line) => line.text)
    .join(" ");
  expect(errors).toContain("notes.txt still has unresolved conflict markers");
});

// --- a merge resolved entirely in favour of the current branch ---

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
