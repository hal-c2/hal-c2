// Steps for the pull requests a thread is linked to, as the source-control panel shows them:
// an action under way on one.
import { expect } from "bun:test";
import type { ThreadPullRequestLink } from "@hal-c2/contracts";

import type { LinkedPullRequests } from "../../../src/host/features/linkedPullRequests.ts";
import { step } from "../../steps.ts";
import { focusPanel, scm, setDetail, settle, vcsStatus } from "../gitWorld.ts";
import { goTo, openThreads, type ThreadIn } from "../twoThreads.ts";
import { pressKey, type World } from "../world.ts";
import { openPullRequest, world } from "./pull-request-actions.steps.ts";
import { command, pick } from "./slice-repository.steps.ts";

interface LinkedWorld extends World {
  threads?: ThreadIn[];
  switchBack?: () => Promise<void>;
}

export const linked = (ctx: World) => ctx.host!.state.get("pullRequests") as LinkedPullRequests;

export const link = (
  number: number,
  url: string,
  snapshot: Partial<NonNullable<ThreadPullRequestLink["snapshot"]>> = {},
) =>
  ({
    host: new URL(url).host,
    repository: "acme/shop",
    number,
    url,
    source: "agent",
    linkedAt: "2026-07-15T12:00:00.000Z",
    stack: null,
    snapshot: {
      state: "open",
      title: `Change ${number}`,
      headBranch: `feature/${number}`,
      baseBranch: "main",
      isDraft: false,
      ...snapshot,
    },
  }) as unknown as ThreadPullRequestLink;

export const threadOn = (title: string, pullRequest: ThreadPullRequestLink): ThreadIn => ({
  id: `t-${pullRequest.number}`,
  title,
  branch: `feature/${pullRequest.number}`,
  worktreePath: `/worktrees/${pullRequest.number}`,
  pullRequests: [pullRequest],
});

// --- an action under way ------------------------------------------------------------------------

const github = (number: number) => `https://github.com/acme/shop/pull/${number}`;
step(
  "the user started merging pull request {int} and it has not finished",
  async (ctx: LinkedWorld, number: number) => {
    ctx.threads = [
      threadOn("Tax", link(number, github(number))),
      threadOn("Search", link(57, github(57))),
    ];
    // Wide enough for the panel to stay beside the conversation.
    ctx.columns = 160;
    await openThreads(ctx, ctx.threads);
    ctx.fake!.setVcsStatus(vcsStatus());
    openPullRequest(ctx, number);
    world(ctx).viewerActions = ["merge"];
    ctx.fake!.override("runPullRequestAction", (() => new Promise(() => {})) as never);
    await focusPanel(ctx);
    expect(await settle(ctx)).toContain(`◰ PR #${number} open Change ${number}`);
    await pressKey(ctx, "Escape");
    await command(ctx, "Pull request actions…");
    await pick(ctx, `#${number} Add tax to the cart`);
    await pick(ctx, "Merge…");
    await pick(ctx, "squash");
    expect(await settle(ctx)).toContain(`◰ PR #${number} merging… Change ${number}`);
  },
);

step(
  "the user switches to a thread whose pull request is {int}",
  async (ctx: LinkedWorld, number: number) => {
    await goTo(
      ctx,
      ctx.threads!.find((each) => each.id === `t-${number}`)!,
    );
    ctx.switchBack = () => goTo(ctx, ctx.threads![0]!);
  },
);

step("pull request {int} shows no pending merge", async (ctx: LinkedWorld, number: number) => {
  const screen = await settle(ctx);
  expect(linked(ctx).rows.map(({ name, state }) => [name, state])).toEqual([
    [`◰ PR #${number}`, "open"],
  ]);
  expect(screen).toContain(`◰ PR #${number} open Change ${number}`);
  expect(screen).not.toContain("merging…");
});

step(
  "pull request {int} still shows its merge as pending",
  async (ctx: LinkedWorld, number: number) => {
    expect(await settle(ctx)).toContain(`◰ PR #${number} merging… Change ${number}`);
  },
);

// --- through a reconnect ------------------------------------------------------------------------

step(
  "{string} is linked to pull request {int}",
  async (ctx: LinkedWorld, title: string, number: number) => {
    ctx.threads = [threadOn(title, link(number, github(number)))];
    ctx.columns = 160;
    await openThreads(ctx, ctx.threads);
    ctx.fake!.setVcsStatus(vcsStatus());
    await focusPanel(ctx);
    expect(await settle(ctx)).toContain(`◰ PR #${number} open Change ${number}`);
  },
);

step(
  "the client reconnects and the thread's title or status has changed meanwhile",
  async (ctx: LinkedWorld) => {
    const [open] = ctx.threads!;
    const shown = linked(ctx);
    const stays = async () => {
      await settle(ctx);
      expect(linked(ctx)).toEqual(shown);
    };
    ctx.fake!.emitConnection("reconnecting");
    await stays();
    ctx.fake!.emitConnection("connected");
    // The list catches up first: the open thread is still the one from before the drop.
    const title = "Cart totals and tax";
    const list = ctx.fake!.latestShell();
    const threads = [{ ...list.threads[0]!, title, settledOverride: "settled" }];
    ctx.fake!.emitShell({ ...list, threads } as never);
    await stays();
    // Then the thread itself.
    setDetail(ctx, { ...scm(ctx).detail, title });
    await stays();
    ctx.threads = [{ ...open!, title }];
  },
);

step("{string} still shows pull request {int}", async (ctx: LinkedWorld, _: string, n: number) => {
  const screen = await settle(ctx);
  expect(screen).toContain(ctx.threads![0]!.title);
  expect(screen).toContain(`◰ PR #${n} open Change ${n}`);
});
