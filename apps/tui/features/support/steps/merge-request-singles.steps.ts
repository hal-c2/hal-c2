// The GitLab half of source-control/pull-request-review.feature: a merge request's changes and
// its review threads, both reached from "Pull request actions…". What GitLab holds is the MC's
// to read (its own steps prove it); the fake answers as the MC does.
import { expect } from "bun:test";
import type {
  PullRequestActivity,
  PullRequestDetail,
  PullRequestListEntry,
} from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import { hostMode, scm, settle, statusText } from "../gitWorld.ts";
import { type World } from "../world.ts";
import { select } from "./controls.steps.ts";
import { openPullRequest, world } from "./pull-request-actions.steps.ts";
import { answer, command, pick } from "./slice-repository.steps.ts";

step("the open pull request {int} by {string}", (ctx: World, number: number, login: string) => {
  openPullRequest(ctx, number);
  const author = { login, name: null, avatarUrl: null };
  world(ctx).entry = { ...world(ctx).entry!, author } as PullRequestListEntry;
});

function openMergeRequest(ctx: World, number: number, counts: Partial<PullRequestDetail> = {}) {
  scm(ctx);
  openPullRequest(ctx, number);
  const actions = world(ctx);
  const url = `https://gitlab.com/acme/shop/-/merge_requests/${number}`;
  actions.entry = { ...actions.entry!, provider: "gitlab", host: "gitlab.com", url };
  actions.detail = {
    ...actions.detail!,
    ...counts,
    provider: "gitlab",
    capabilities: {
      ...actions.detail!.capabilities,
      diff: true,
      review: { inlineComment: true, reply: true, resolve: true, verdicts: [] },
    },
  } as PullRequestDetail;
}

/** The merge request's menu, then its row `label`. */
async function choose(ctx: World, label: string): Promise<string> {
  await command(ctx, "Pull request actions…");
  await pick(ctx, `!${world(ctx).entry!.number} Add tax to the cart`);
  await pick(ctx, label);
  return settle(ctx);
}

// --- its line counts --------------------------------------------------------------------------

const fileSection = (path: string, deleted: number, added: number) =>
  [
    `diff --git a/${path} b/${path}`,
    `--- a/${path}`,
    `+++ b/${path}`,
    `@@ -1,${deleted} +1,${added} @@`,
    ...Array.from({ length: deleted }, (_, at) => `-old ${at + 1}`),
    ...Array.from({ length: added }, (_, at) => `+new ${at + 1}`),
    "",
  ].join("\n");

step(
  "GitLab merge request {int} adds {int} lines and removes {int} across {int} files",
  (ctx: World, number: number, additions: number, deletions: number, changedFiles: number) => {
    openMergeRequest(ctx, number, { additions, deletions, changedFiles });
    ctx.rows = 50;
    world(ctx).diff = {
      // GitLab withholds the lines of rates.json, so its section is a header alone.
      diff: `${fileSection("src/cart.ts", 3, 8)}${fileSection("src/tax.ts", 1, 2)}diff --git a/src/rates.json b/src/rates.json\n`,
      truncated: true,
      files: [{ path: "src/rates.json", previousPath: null, additions: 2, deletions: 0 }],
      notice: "The host left out the lines of some files (binary, or too large).",
    };
  },
);

step("the user opens merge request {int}", async (ctx: World, number: number) => {
  await command(ctx, "Pull request actions…");
  await pick(ctx, `!${number} Add tax to the cart`);
  await settle(ctx);
});

step(
  "it shows {int} added and {int} removed lines",
  async (ctx: World, additions: number, deletions: number) => {
    expect(await settle(ctx)).toContain(`+${additions} -${deletions} in 3 files.`);
  },
);

step(
  "each of the {int} files shows its own added and removed lines",
  async (ctx: World, files: number) => {
    await pick(ctx, "Read the changes");
    const screen = await settle(ctx);
    expect(hostMode(ctx)).toBe("diff");
    expect(screen).toContain(`${files} files`);
    const header = (path: string) =>
      screen.split("\n").find((row) => row.includes(`${path}  · `)) ?? "";
    expect(header("src/cart.ts")).toContain("+8 -3");
    expect(header("src/tax.ts")).toContain("+2 -1");
    expect(header("src/rates.json")).toContain("+2 -0");
    expect(screen).toMatch(/\+ new 8/);
    expect(screen).toContain("The host left out the lines of some files");
  },
);

// --- its review threads -----------------------------------------------------------------------

const FINDING = "This drops the tax.\nPlease keep it.";

const thread = (path: string | null) => ({
  id: "T1",
  path,
  line: null,
  side: "right",
  isResolved: false,
  isOutdated: false,
  comments: [
    {
      id: "N1",
      author: { login: "ada", avatarUrl: null },
      body: FINDING,
      createdAt: "2026-07-15T12:00:00.000Z",
      url: null,
    },
  ],
});

function holds(
  ctx: World,
  threads: Partial<Record<"reviewThreads" | "overviewThreads", unknown[]>>,
) {
  world(ctx).activity = {
    comments: [],
    commentCount: 1,
    commentsTruncated: false,
    reviewThreads: [],
    commits: [],
    ...threads,
  } as unknown as PullRequestActivity;
}

step(
  "merge request {int} has an unresolved thread on no file or line",
  (ctx: World, number: number) => {
    openMergeRequest(ctx, number);
    holds(ctx, { overviewThreads: [thread(null)] });
  },
);

step(
  /^a GitLab merge request has an unresolved comment on (?:a whole file|an image) of "([^"]+)"$/,
  (ctx: World, path: string) => {
    openMergeRequest(ctx, 7);
    // On a line of nothing: the MC names the file and leaves the line out for either kind.
    holds(ctx, { reviewThreads: [thread(path)] });
  },
);

step("the user reads the review threads", async (ctx: World) => {
  await choose(ctx, "Review threads…");
});

step("the user reads the merge request", async (ctx: World) => {
  await choose(ctx, "Review threads…");
});

/** The one listed thread stands on `place` and is `state`, on the screen too. */
async function listed(ctx: World, place: string, state: "open" | "resolved") {
  const screen = await settle(ctx);
  expect(select(ctx).title).toBe(`!7 review threads · ${state === "open" ? 1 : 0} of 1 unresolved`);
  expect(select(ctx).options.map(({ label }: { label: string }) => label)).toEqual([place]);
  expect(screen).toContain(place);
  expect(screen).toContain(`${state} · This drops the tax.`);
  // The whole remark stands under the list, not only its first line.
  expect(screen).toContain("ada: This drops the tax.");
  expect(screen).toContain("Please keep it.");
}

const held = (ctx: World) => {
  const { overviewThreads, reviewThreads } = world(ctx).activity!;
  return [...(overviewThreads ?? []), ...reviewThreads][0]!;
};

async function settleThread(ctx: World, choice: "Resolve" | "Unresolve") {
  await pick(ctx, select(ctx).options[0]!.label);
  await pick(ctx, choice);
}

step("the thread is listed as on the overview", async (ctx: World) => {
  await listed(ctx, "On the overview", "open");
});

step("the user resolves it", async (ctx: World) => {
  await settleThread(ctx, "Resolve");
});

step("the user unresolves it", async (ctx: World) => {
  await settleThread(ctx, "Unresolve");
});

step("the thread is resolved", async (ctx: World) => {
  expect(held(ctx).isResolved).toBe(true);
  expect(statusText(ctx)).toContain("Resolved a thread of !7.");
  await listed(ctx, "On the overview", "resolved");
});

step("the thread is open again", async (ctx: World) => {
  expect(held(ctx).isResolved).toBe(false);
  expect(statusText(ctx)).toContain("Opened a thread of !7 again.");
  await listed(ctx, "On the overview", "open");
});

step(
  "the comment is listed apart as a conversation on {string} that can be replied to and resolved",
  async (ctx: World, path: string) => {
    await listed(ctx, path, "open");
    await pick(ctx, path);
    await pick(ctx, "Reply…");
    await answer(ctx, "Kept it");
    expect(world(ctx).replies).toEqual([{ threadId: "T1", body: "Kept it" }]);
    expect(statusText(ctx)).toContain("Replied on !7.");
    await settleThread(ctx, "Resolve");
    expect(held(ctx).isResolved).toBe(true);
    await listed(ctx, path, "resolved");
    await settleThread(ctx, "Unresolve");
  },
);

step("it counts as an unresolved finding", async (ctx: World) => {
  await settle(ctx);
  expect(select(ctx).title).toBe("!7 review threads · 1 of 1 unresolved");
});
