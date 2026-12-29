// source-control/pull-request-actions.feature as the terminal client delivers it: the
// "Pull request actions…" palette command lists the project's open pull requests, reads the
// one chosen and offers what the host and the viewer both allow. The host's own half (who may
// do what, how it words a refusal) is proved by the MC's steps; the fake plays it back.
import { expect } from "bun:test";
import type { PullRequestDetail, PullRequestListEntry } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import { hostMode, ready, settle, statusText } from "../gitWorld.ts";
import { typeText, type World } from "../world.ts";
import { command, pick } from "./slice-repository.steps.ts";
import { select } from "./controls.steps.ts";

const REPOSITORY = "acme/shop";
const NOTICE =
  "Letting maintainers edit the branch also gives the branch's workflows access to the repository's secrets.";

export const world = (ctx: World) => ctx.fake!.server.pullRequestActions;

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

export function openPullRequest(ctx: World, number: number) {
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
    capabilities: {
      actions: HOST_ACTIONS,
      mergeMethods: ["merge", "squash", "rebase"],
      reviewers: { request: true, listCandidates: true },
      labels: true,
    },
    viewerPermissions: { actions: [], comment: true, resolve: true, verdicts: [] },
    projectId: "p1",
    repository: REPOSITORY,
    number,
    title: "Add tax to the cart",
    state: "open",
    isDraft: false,
    additions: 12,
    deletions: 4,
    changedFiles: 3,
    mergeCapabilities: { merge: true, squash: true, rebase: true },
  } as unknown as PullRequestDetail;
}

step("the open pull request {int} is a GitLab merge request", (ctx: World, number: number) => {
  openPullRequest(ctx, number);
  const url = `https://gitlab.com/${REPOSITORY}/-/merge_requests/${number}`;
  world(ctx).entry = { ...world(ctx).entry!, provider: "gitlab", host: "gitlab.com", url };
});

step("the list offers {string}", async (ctx: World, row: string) => {
  expect(await settle(ctx)).toContain(row);
});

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

const READ_AT = "a".repeat(40);

step(
  "the author of pull request {int} pushes a commit after the terminal read it",
  (ctx: World, _number: number) => {
    const actions = world(ctx);
    actions.detail = { ...actions.detail!, headSha: READ_AT } as PullRequestDetail;
    actions.pushed = "b".repeat(40);
  },
);

step(
  /^the user chooses "(.*)" by squash from the actions of pull request 42$/,
  async (ctx: World, choice: string) => {
    await openActions(ctx);
    await pick(ctx, choice);
    await pick(ctx, "squash");
  },
);

step(
  /^the host is asked to (\S+) pull request 42 by squash at the commit the terminal read$/,
  (ctx: World, action: string) => {
    expect(world(ctx).ran).toHaveLength(1);
    expect(world(ctx).ran[0]).toMatchObject({
      number: 42,
      action,
      mergeMethod: "squash",
      expectedHeadSha: READ_AT,
    });
  },
);

step("the user has only read access to {string}", (ctx: World) => {
  world(ctx).readOnly = true;
  world(ctx).viewerActions = [];
});

step("pull request {int} has the label {string}", (ctx: World, _number: number, name: string) => {
  const labels = world(ctx).labels;
  labels.length = 0;
  labels.push({ name, isApplied: true }, { name: "tax", isApplied: false });
});

/** A menu row by the name it shows, whether or not it is marked. */
async function pickMarked(ctx: World, name: string) {
  const row = select(ctx).options.find((option) => option.label.replace(/^\[.\] /, "") === name);
  expect(row, `no "${name}" in the menu`).toBeDefined();
  await pick(ctx, row!.label);
  await settle(ctx);
}

step(
  /^the user asks "([^"]*)" (?:and the team "([^"]*)" )?to review pull request 42$/,
  async (ctx: World, person: string, team?: string) => {
    const reviewers = world(ctx).reviewers;
    reviewers.push({ id: person, login: person, kind: "user", isRequested: false });
    if (team) reviewers.push({ id: team, login: team, kind: "team", isRequested: false });
    await openActions(ctx);
    await pick(ctx, "Ask for reviewers…");
    await settle(ctx);
    await pickMarked(ctx, person);
    // The menu is open again, as the host holds it now, for the next one.
    if (team) await pickMarked(ctx, team);
  },
);

// --- people past the menu's first page ---

step(
  /^a pull request on GitHub whose repository has 300 people who may be asked to review$/,
  (ctx: World) => {
    openPullRequest(ctx, 42);
    const everyone = [...Array.from({ length: 299 }, (_, at) => `dev-${at + 1}`), "zed"];
    // One the first page holds matches the search as well.
    everyone[4] = "zeke";
    world(ctx).reviewers.push(
      ...everyone.map((login) => ({ id: login, login, kind: "user" as const, isRequested: false })),
    );
    world(ctx).reviewerPage = 100;
  },
);

step("{string} is not among the first 100 the menu loaded", async (ctx: World, person: string) => {
  await openActions(ctx);
  await pick(ctx, "Ask for reviewers…");
  await settle(ctx);
  const names = select(ctx).options.map((option) => option.label);
  expect(names).toHaveLength(100);
  expect(names).not.toContain(`[ ] ${person}`);
  expect(statusText(ctx)).toContain("type a name to look for the rest");
});

step("the user searches the reviewer menu for {string}", async (ctx: World, text: string) => {
  await typeText(ctx, text);
  await settle(ctx);
});

step(
  "{string} is offered below the loaded people who match",
  async (ctx: World, person: string) => {
    const screen = await settle(ctx);
    expect(select(ctx).options.map((option) => option.label)).toEqual([
      "[ ] zeke",
      `[ ] ${person}`,
    ]);
    expect(screen).toContain(`[ ] ${person}`);
  },
);

step("the user asks {string} to review it", (ctx: World, person: string) =>
  pickMarked(ctx, person),
);

step("{string} is marked as requested in the reviewer menu", async (ctx: World, person: string) => {
  expect(await settle(ctx)).toContain(`▸ [x] ${person}`);
  const requested = world(ctx).reviewers.filter((reviewer) => reviewer.isRequested);
  expect(requested.map((reviewer) => reviewer.login)).toEqual([person]);
});

step("both are listed as requested reviewers", (ctx: World) => {
  const requested = world(ctx).reviewers.filter((reviewer) => reviewer.isRequested);
  expect(requested.map((reviewer) => reviewer.login)).toEqual(["hubot", "acme/core"]);
  expect(select(ctx).options.map((option) => option.label)).toEqual(["[x] hubot", "[x] acme/core"]);
});

step(
  /^the user adds "(.*)" and removes "(.*)"$/,
  async (ctx: World, added: string, removed: string) => {
    await openActions(ctx);
    await pick(ctx, "Set labels…");
    await settle(ctx);
    await pickMarked(ctx, added);
    await pickMarked(ctx, removed);
  },
);

step(/^pull request 42 has only the label "(.*)"$/, (ctx: World, name: string) => {
  expect(
    world(ctx)
      .labels.filter((label) => label.isApplied)
      .map((label) => label.name),
  ).toEqual([name]);
  expect(select(ctx).options.map((option) => option.label)).toContain(`[x] ${name}`);
});

step(/^the user adds the label "(.*)" to pull request 42$/, async (ctx: World, name: string) => {
  world(ctx).labels.push({ name, isApplied: false });
  await openActions(ctx);
  await pick(ctx, "Set labels…");
  await settle(ctx);
  await pickMarked(ctx, name);
});

// --- fast-forward only merges (Forgejo) ---

// The MC's `merge_capabilities/1` for a repository that allows only fast-forward merges.
step("a Forgejo repository permits only fast-forward merges", (ctx: World) => {
  openPullRequest(ctx, 42);
  const detail = world(ctx).detail!;
  world(ctx).viewerActions = ["merge", "close"];
  world(ctx).detail = {
    ...detail,
    provider: "forgejo",
    capabilities: {
      ...detail.capabilities,
      mergeMethods: ["merge", "squash", "rebase", "fast-forward"],
    },
    mergeCapabilities: { merge: false, squash: false, rebase: false, "fast-forward": true },
  } as unknown as PullRequestDetail;
});

// The user takes the first method the menu offers, as the merge button does.
step("the user merges an eligible pull request", async (ctx: World) => {
  await openActions(ctx);
  await pick(ctx, "Merge…");
  await settle(ctx);
  const methods = select(ctx).options.map((option) => option.label);
  expect(methods).toEqual(["fast-forward"]);
  await pick(ctx, methods[0]!);
  await settle(ctx);
});

// The terminal asks for the one method the repository permits and shows the merge done;
// that the MC then advances the target without a merge commit is proved by its own steps.
step("the target advances to the head without a merge commit", (ctx: World) => {
  expect(world(ctx).ran).toHaveLength(1);
  expect(world(ctx).ran[0]).toMatchObject({
    number: 42,
    action: "merge",
    mergeMethod: "fast-forward",
  });
  expect(statusText(ctx)).toContain("Merged #42.");
});

// --- pull-request-list.feature: repository names ---

step(
  "a connected environment with the GitHub projects {string} and {string}",
  async (ctx: World) => {
    await ready(ctx);
  },
);

step("the GitHub CLI is installed and signed in", () => {});

function listedEntry(repository: string, number: number, title: string) {
  return {
    provider: "azureDevOps",
    host: "dev.azure.com",
    projectId: "p1",
    projectTitle: "shop",
    repository,
    number,
    title,
    url: `https://dev.azure.com/acme/shop/_git/${repository}/pullrequest/${number}`,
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
}

step(
  "an Azure DevOps project contains both {string} and {string}",
  (ctx: World, dotted: string, plain: string) => {
    world(ctx).repositories = {
      [dotted]: [listedEntry(dotted, 7, "Dotted repository change")],
      [plain]: [listedEntry(plain, 8, "Plain repository change")],
    };
  },
);

step("the user lists pull requests for {string}", async (ctx: World, repository: string) => {
  world(ctx).remoteRepository = repository;
  await command(ctx, "Pull request actions…");
});

step("only pull requests for {string} appear", async (ctx: World, repository: string) => {
  const wanted = world(ctx).repositories[repository]!;
  const other = Object.entries(world(ctx).repositories).find(([name]) => name !== repository)![1];
  // Its last row is not a pull request: it widens the list.
  const { options } = select(ctx);
  expect(options.at(-1)?.label).toBe("Closed and merged too…");
  expect(options.slice(0, -1).map((option) => option.label)).toEqual(
    wanted.map((entry) => `#${entry.number} ${entry.title}`),
  );
  const screen = await settle(ctx);
  for (const entry of other) expect(screen).not.toContain(entry.title);
});
