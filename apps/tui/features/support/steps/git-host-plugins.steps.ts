// plugins/git-hosts.feature as the terminal client delivers it: the plugin that serves a
// project's host is turned off on the plugins page, and the project's pull request screens go
// with it. Another project of the same host is on a second machine, which runs its own.
import { expect } from "bun:test";

import type { TuiSelectState } from "../../../src/host/composerState.ts";
import { step } from "../../steps.ts";
import { project, shell } from "../fakeClient.ts";
import {
  changes,
  gitState,
  hostMode,
  PR_URL,
  scm,
  setDetail,
  settle,
  statusText,
  vcsStatus,
} from "../gitWorld.ts";
import {
  fakePlugin,
  type McPluginWorld,
  openPluginPage,
  plugin,
  serveMcPlugins,
  state,
} from "../mcPluginWorld.ts";
import { chooseRow, mc } from "../settingsWorld.ts";
import { chooseCommand, palette } from "../threadUi.ts";
import { goTo, openThreads, type ThreadIn } from "../twoThreads.ts";
import { boot, pressKey, typeText, type World } from "../world.ts";
import { link, linked, threadOn } from "./linked-pull-requests.steps.ts";
import { openPullRequest } from "./pull-request-actions.steps.ts";
import { serveRefs } from "./slice-repository.steps.ts";

const WORK = { id: "work", label: "Work" };
const HERE: ThreadIn = threadOn("Tax", link(42, PR_URL));
const THERE = {
  ...threadOn("Search", link(57, "https://github.com/acme/shop/pull/57")),
  projectId: "p2",
};
const PULL_REQUESTS = [
  "Check out a pull request…",
  "Pull request actions…",
  "This thread's pull requests…",
];
const LOCAL = [
  "Switch or create a branch…",
  "Worktrees…",
  "Review changes against a base…",
  "Review uncommitted changes…",
];

/** The open thread's checkout: a branch with an open pull request, work to commit and a remote. */
const checkout = (number: number, url: string) =>
  vcsStatus({
    ...changes("src/cart.ts"),
    pr: { number, title: "Tax", url, baseRef: "main", headRef: "feature/tax", state: "open" },
    sourceControlProvider: { kind: "github", name: "GitHub", baseUrl: "https://github.com" },
  } as never);

/** The keys back on the prompt: the panel and the settings have their own. */
async function toPrompt(ctx: World) {
  while (hostMode(ctx) !== "compose") await pressKey(ctx, "Esc");
}

async function offered(ctx: World, titles: ReadonlyArray<string>) {
  await toPrompt(ctx);
  await pressKey(ctx, "Ctrl+K");
  const listed = palette(ctx).commands.map(({ title }) => title);
  await pressKey(ctx, "Esc");
  return titles.filter((title) => listed.includes(title));
}

/** What "#" in the prompt opens: the picker's rows, or none when it stays a "#". */
async function mentioned(ctx: World) {
  await toPrompt(ctx);
  await typeText(ctx, "#");
  await settle(ctx);
  const rows =
    hostMode(ctx) === "select"
      ? (ctx.host!.state.get("select") as TuiSelectState).options.map(({ label }) => label)
      : [];
  if (rows.length > 0) await pressKey(ctx, "Esc");
  await pressKey(ctx, "Backspace");
  return rows;
}

async function showsPullRequests(ctx: World, number: number) {
  expect(await offered(ctx, PULL_REQUESTS)).toEqual(PULL_REQUESTS);
  expect(linked(ctx).rows.map(({ name }) => name)).toEqual([`◰ PR #${number}`]);
  expect(gitState(ctx).prLabel).toContain(`PR #${number}`);
  expect(gitState(ctx).actions.map(({ label }) => label)).toContain("View PR");
  expect(await mentioned(ctx)).toEqual(["#42 Add tax to the cart"]);
}

step("a project whose repository is on GitHub", async (ctx: McPluginWorld) => {
  ctx.columns = 160;
  scm(ctx, { title: HERE.title });
  serveMcPlugins(ctx, ["github", "forgejo"]);
  state(ctx).environments.push({ ...WORK, online: true, list: [fakePlugin("github")] });
  ctx.fake!.cluster.members.push({ ...WORK, addresses: ["work:47730"], connected: true });
  openPullRequest(ctx, 42);
  serveRefs(ctx, ["main", "feature/tax"]);
  await openThreads(ctx, [HERE, THERE]);
  const repositoryIdentity = { canonicalKey: "github.com/acme/shop" };
  const [row] = shell().threads;
  ctx.fake!.emitShell(
    shell(
      [HERE, THERE].map((each) => ({ ...row!, ...each })) as never,
      [
        { ...project, repositoryIdentity },
        { ...project, id: "p2", title: "shop-work", machineId: WORK.id, repositoryIdentity },
      ] as never,
    ),
  );
  ctx.fake!.setVcsStatus(checkout(42, PR_URL));
  await settle(ctx);
  await pressKey(ctx, "Ctrl+L");
  await showsPullRequests(ctx, 42);
});

step("the user turns the {string} plugin off", async (ctx: McPluginWorld, id: string) => {
  await boot(ctx);
  await openPluginPage(ctx, id);
  await chooseRow(ctx, "Turn off");
  await settle(ctx);
  expect(plugin(ctx, id).status).toBe("disabled");
  await toPrompt(ctx);
});

step("the project offers no pull request list, review or actions", async (ctx: McPluginWorld) => {
  expect(await offered(ctx, PULL_REQUESTS)).toEqual([]);
  expect(linked(ctx).rows).toEqual([]);
  expect(gitState(ctx)).toMatchObject({ prLabel: "", prStateLabel: "", prUrl: null });
  expect(gitState(ctx).actions.filter(({ label }) => /\bPR\b/u.test(label))).toEqual([]);
  expect(await settle(ctx)).not.toContain("PR #42");
  expect(await mentioned(ctx)).toEqual([]);

  // The project on the other machine goes by that machine's plugins.
  await goTo(ctx, THERE);
  ctx.fake!.setVcsStatus(checkout(57, "https://github.com/acme/shop/pull/57"));
  await settle(ctx);
  await showsPullRequests(ctx, 57);
  await goTo(ctx, HERE);
  ctx.fake!.setVcsStatus(checkout(42, PR_URL));
  await settle(ctx);
  expect(await offered(ctx, PULL_REQUESTS)).toEqual([]);

  // Back on: everything is there again at once, and off again under an open palette refuses.
  const set = async (status: string) => {
    Object.assign(plugin(ctx, "github"), { status });
    mc(ctx).emitPlugins("");
    await settle(ctx);
  };
  await set("running");
  await showsPullRequests(ctx, 42);
  ctx.fake!.calls.length = 0;
  await set("disabled");
  ctx.host!.dispatch("repo.pullRequestActions", {});
  await settle(ctx);
  expect(statusText(ctx)).toContain("The github plugin isn't running.");
  expect(ctx.fake!.calls.map(({ method }) => method)).not.toContain("listPullRequests");
});

step("it still offers its branches, worktrees and commits", async (ctx: McPluginWorld) => {
  expect(await offered(ctx, LOCAL)).toEqual(LOCAL);
  expect(gitState(ctx).branch).toBe("feature/tax");
  expect(gitState(ctx).actions.map(({ label }) => label)).toEqual(
    expect.arrayContaining(["Commit & push", "Commit", "Push"]),
  );
  await chooseCommand(ctx, "Switch or create a branch…");
  await settle(ctx);
  const { options } = ctx.host!.state.get("select") as TuiSelectState;
  expect(options.map(({ label }) => label)).toContain("main");
});
