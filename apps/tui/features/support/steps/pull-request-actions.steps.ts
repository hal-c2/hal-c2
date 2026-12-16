// source-control/pull-request-actions.feature as the terminal client delivers it: the
// "Pull request actions…" palette command lists the project's open pull requests, reads the
// one chosen and offers what the host and the viewer both allow. The host's own half (who may
// do what, how it words a refusal) is proved by the MC's steps; the fake plays it back.
import { expect } from "bun:test";
import type { PullRequestDetail, PullRequestListEntry } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import { hostMode, ready, settle, statusText } from "../gitWorld.ts";
import type { World } from "../world.ts";
import { command, pick } from "./slice-repository.steps.ts";
import { select } from "./controls.steps.ts";

const REPOSITORY = "acme/shop";
const NOTICE =
  "Letting maintainers edit the branch also gives the branch's workflows access to the repository's secrets.";

const world = (ctx: World) => ctx.fake!.server.pullRequestActions;

/** What the host offers a viewer who may take every action it supports. */
const HOST_ACTIONS = [
  "merge",
  "ready",
  "draft",
  "close",
  "reopen",
  "update-branch",
  "enable-auto-merge",
  "disable-auto-merge",
  "revert",
  "approve-workflows",
  "allow-maintainer-edits",
  "stop-maintainer-edits",
];

function openPullRequest(ctx: World, number: number) {
  const actions = world(ctx);
  actions.entry = {
    provider: "github",
    host: "github.com",
    projectId: "p1",
    projectTitle: "shop",
    repository: REPOSITORY,
    number,
    title: "Add tax to the cart",
    url: `https://github.com/${REPOSITORY}/pull/${number}`,
    author: null,
    headBranch: "feature/tax",
    baseBranch: "main",
    state: "open",
    isDraft: false,
    mergeability: "mergeable",
    additions: 0,
    deletions: 0,
    createdAt: "2026-07-15T12:00:00.000Z",
    updatedAt: "2026-07-15T12:00:00.000Z",
    viewerReviewRequested: false,
    labels: [],
  } as unknown as PullRequestListEntry;
  actions.detail = {
    provider: "github",
    capabilities: { actions: HOST_ACTIONS, mergeMethods: ["merge", "squash", "rebase"] },
    viewerPermissions: { actions: [], comment: true, resolve: true, verdicts: [] },
    projectId: "p1",
    repository: REPOSITORY,
    number,
    title: "Add tax to the cart",
    state: "open",
    isDraft: false,
    mergeCapabilities: { merge: true, squash: true, rebase: true },
  } as unknown as PullRequestDetail;
}

step("the open pull request {int}", (ctx: World, number: number) => {
  openPullRequest(ctx, number);
});

step("the user has write access to {string}", (ctx: World) => {
  world(ctx).viewerActions = ["merge", "close", "draft", "enable-auto-merge", "revert"];
});

step(
  "the user opened pull request {int} from their fork of {string}",
  (ctx: World, number: number) => {
    openPullRequest(ctx, number);
    world(ctx).maintainerEdits = false;
  },
);

step("pull request {int} comes from a branch of {string} itself", (ctx: World) => {
  // GitHub does not offer the choice here: the pull request carries no such state.
  world(ctx).maintainerEdits = null;
});

step(/^maintainer edits are (on|off)(?: for pull request 42)?$/, (ctx: World, state: string) => {
  world(ctx).maintainerEdits = state === "on";
});

step("GitHub refuses the change", (ctx: World) => {
  world(ctx).refuse = "GraphQL: Something went wrong.";
});

const EDITS = {
  allows: { label: "Let maintainers edit this branch" },
  stops: { label: "Stop maintainers editing this branch" },
} as const;

/** The menu of the pull request's actions, opened from the palette. */
async function openActions(ctx: World) {
  await command(ctx, "Pull request actions…");
  await pick(ctx, "#42 Add tax to the cart");
  await settle(ctx);
}

step("the user looks at its actions", async (ctx: World) => {
  await openActions(ctx);
});

step(
  /^the user (allows|stops) edits from maintainers$/,
  async (ctx: World, action: "allows" | "stops") => {
    await ready(ctx);
    const actions = world(ctx);
    // A page already open when the state changed still shows the opposite choice: the host
    // answers it with the state that holds.
    const wanted = action === "allows";
    if (actions.maintainerEdits === wanted) actions.staleMaintainerEdits = !wanted;
    await openActions(ctx);
    await pick(ctx, EDITS[action].label);
    await settle(ctx);
  },
);

step(
  /^maintainers of "acme\/shop" (can|can no longer) push to the branch of pull request 42$/,
  (ctx: World, after: string) => {
    const actions = world(ctx);
    expect(actions.ran).toMatchObject([
      {
        repository: REPOSITORY,
        number: 42,
        action: after === "can" ? "allow-maintainer-edits" : "stop-maintainer-edits",
      },
    ]);
    expect(actions.maintainerEdits).toBe(after === "can");
  },
);

step(
  "the user is told this also gives the branch's workflows access to the repository's secrets",
  async (ctx: World) => {
    // The notice sits on the choice, so it is read before the choice is made, and the
    // terminal shows it again with the result.
    expect(statusText(ctx)).toContain("Maintainers can");
    expect(statusText(ctx)).toContain(NOTICE.slice(0, 40));
  },
);

step("allowing edits from maintainers is not offered", (ctx: World) => {
  expect(hostMode(ctx)).toBe("select");
  expect(select(ctx).options.map((option) => option.label)).not.toContain(EDITS.allows.label);
  expect(select(ctx).options.map((option) => option.label)).not.toContain(EDITS.stops.label);
});

step("the user is told the change failed", (ctx: World) => {
  // Read before the menu was opened again to look at the choice.
  expect((ctx as World & { told?: string }).told).toContain("Something went wrong");
});

step("maintainer edits read as off again", async (ctx: World) => {
  // Nothing was kept from the failed save: the choice offered is read from the host again.
  expect(world(ctx).maintainerEdits).toBe(false);
  (ctx as World & { told?: string }).told = statusText(ctx);
  world(ctx).refuse = null;
  await openActions(ctx);
  expect(select(ctx).options.map((option) => option.label)).toContain(EDITS.allows.label);
});

step(/^"acme\/shop" cannot be read, the host saying "(.*)"$/, (ctx: World, message: string) => {
  world(ctx).entry = null;
  world(ctx).listErrors = [{ projectTitle: "shop", message }];
});

step('"acme/shop" has no open pull requests', (ctx: World) => {
  world(ctx).entry = null;
});

step("the user lists the pull requests", async (ctx: World) => {
  await ready(ctx);
  await command(ctx, "Pull request actions…");
  await settle(ctx);
});

step("the user is not told there are no open pull requests", (ctx: World) => {
  expect(statusText(ctx)).not.toContain("No open pull requests.");
});

step("pull request {int} is behind its base", (ctx: World) => {
  world(ctx).detail = { ...world(ctx).detail!, behindBy: 3 } as PullRequestDetail;
});

step(
  /^the host names no (update|merge) methods for pull request 42$/,
  (ctx: World, kind: string) => {
    const detail = world(ctx).detail!;
    // Both are optional on the wire: a host that says nothing about them has none.
    world(ctx).detail =
      kind === "update"
        ? ({
            ...detail,
            viewerPermissions: { ...detail.viewerPermissions, updateMethods: undefined },
          } as PullRequestDetail)
        : ({
            ...detail,
            mergeCapabilities: { merge: false, squash: false, rebase: false },
          } as PullRequestDetail);
    world(ctx).viewerActions.push("update-branch");
  },
);

step(
  /^the user chooses "(.*)" from the actions of pull request 42$/,
  async (ctx: World, choice: string) => {
    await openActions(ctx);
    await pick(ctx, choice);
    await settle(ctx);
  },
);

step(
  /^the host is asked to (\S+) pull request 42 with no method$/,
  (ctx: World, action: string) => {
    expect(world(ctx).ran).toHaveLength(1);
    const ran = world(ctx).ran[0]!;
    expect(ran).toMatchObject({ number: 42, action });
    expect(ran.mergeMethod).toBeUndefined();
    expect(ran.updateMethod).toBeUndefined();
  },
);
