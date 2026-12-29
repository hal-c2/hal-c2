// A thread's own pull requests: the list and the menu of each (which news wakes the thread),
// linking one by its address, and what the thread list shows of them. The MC holds the links,
// reads the hosts and wakes the threads, proved by its own steps; the fake answers a command
// with the row the MC then sends.
import { expect } from "bun:test";
import type { ThreadId, ThreadPullRequestLink } from "@hal-c2/contracts";

import { makeClusterClient } from "../../../src/clusterClient.ts";
import type { PullRequestNews } from "../../../src/featureClient.ts";
import type { TuiSelectState } from "../../../src/host/composerState.ts";
import { step } from "../../steps.ts";
import { fakeClient, project, shell, thread } from "../fakeClient.ts";
import {
  focusPanel,
  gitState,
  panelState,
  ready,
  setCheckout,
  settle,
  statusText,
  vcsStatus,
} from "../gitWorld.ts";
import { clickText, listOrigin, rowLineYs, selectThread } from "../threadUi.ts";
import type { ThreadWorld } from "../threadWorld.ts";
import {
  addItem,
  itemsOf,
  linesOf,
  setThread,
  settleRun,
  startRun,
  sync,
  time,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { boot, findObject, geometry, pressKey, snapshot, useClient, type World } from "../world.ts";
import { link } from "./linked-pull-requests.steps.ts";
import { answer, command, pick } from "./slice-repository.steps.ts";

interface LinksWorld extends TurnWorld {
  links?: ThreadPullRequestLink[];
  /** A second terminal, on another machine of the cluster, and the machine it sees the thread on. */
  away?: { ctx: World; cartsMachine: ReturnType<typeof fakeClient> };
}

const select = (ctx: World) => ctx.host!.state.get("select") as TuiSelectState;
const labels = (ctx: World) => select(ctx).options.map((option) => option.label);
const callsTo = (ctx: World, method: string) =>
  ctx.fake!.calls.filter((call) => call.method === method).map((call) => [...call.args]);

/** Opens thread "t1" as the MC sends it, with these links, wide enough for its panel. */
async function openLinked(ctx: LinksWorld, links: ThreadPullRequestLink[]): Promise<void> {
  ctx.columns = 160;
  await ready(ctx);
  ctx.thread = thread() as NonNullable<ThreadWorld["thread"]>;
  await turns(ctx);
  await sync(ctx);
  await setLinks(ctx, links);
}

const setLinks = async (ctx: LinksWorld, links: ThreadPullRequestLink[]) => {
  ctx.links = links;
  await setThread(ctx, { pullRequests: links });
};

const TITLES = ["Reviews", "Comments", "Checks", "Checks that pass", "Conflicts"];
const KINDS = [...TITLES, "Merge queue", "Merged", "Closed"];
const only = (...on: string[]) =>
  KINDS.map((kind) => `${on.includes(kind.toLowerCase()) ? "[x]" : "[ ]"} ${kind}`);

const openMenu = async (ctx: World, name: string) => {
  await command(ctx, "This thread's pull requests…");
  await pick(ctx, name);
};

// --- which news wakes the thread ---------------------------------------------------------------

step("an MC with a project {string} on Forgejo {string}", () => {});
step("an MC with a project {string} on GitHub {string}", () => {});

step(
  "thread {string} in {string} links Forgejo pull request {string}, which the MC has read once",
  async (ctx: LinksWorld) => {
    // The same number on another host is another pull request, and keeps its own news.
    const forgejo = { host: "codeberg.org", linkedAt: time(0) };
    await openLinked(ctx, [
      { ...link(7, "https://github.com/acme/shop/pull/7"), linkedAt: time(0), notify: [] } as never,
      {
        ...link(7, "https://codeberg.org/acme/shop/pulls/7", { title: "Fix totals" }),
        ...forgejo,
      } as never,
    ]);
    ctx.fake!.override("watchPullRequest", async (_thread, of, news) => {
      const held = news as PullRequestNews;
      await setLinks(
        ctx,
        ctx.links!.map((each) => (each.host === of.host ? { ...each, ...held } : each)),
      );
    });
  },
);

step(
  "the agent of {string} subscribed to {string} for {string}",
  (ctx: LinksWorld, _thread: string, _name: string, kind: string) =>
    setLinks(
      ctx,
      ctx.links!.map((each) =>
        each.host === "codeberg.org" ? { ...each, notify: [kind as "reviews"] } : each,
      ),
    ),
);

step(
  "the user opens the menu of {string} in the thread's pull requests",
  async (ctx: LinksWorld) => {
    await command(ctx, "This thread's pull requests…");
    expect(select(ctx).options.map(({ label, description }) => [label, description])).toEqual([
      ["#7 Change 7", "github.com/acme/shop · open"],
      ["#7 Fix totals", "codeberg.org/acme/shop · open"],
      ["Link a pull request…", expect.any(String)],
    ]);
    await pressKey(ctx, "Down");
    await pressKey(ctx, "Enter");
    await settle(ctx);
  },
);

step(
  "the menu shows {string} as waking the thread and the other kinds as not",
  async (ctx: LinksWorld, kind: string) => {
    expect(select(ctx).options[0]).toMatchObject({ description: `Woken by: ${kind}.` });
    await pick(ctx, "What wakes this thread…");
    expect(labels(ctx)).toEqual(only(kind));
    const screen = await snapshot(ctx);
    expect(screen).toContain("[x] Reviews");
    expect(screen).toContain("[ ] Checks");
  },
);

step("the user turns on {string} there", async (ctx: LinksWorld, kind: string) => {
  // The agent adds a kind meanwhile: the open menu shows it, and the user's choice keeps it.
  await setLinks(
    ctx,
    ctx.links!.map((each) =>
      each.host === "codeberg.org" ? { ...each, notify: ["reviews", "conflicts"] } : each,
    ),
  );
  expect(labels(ctx)).toEqual(only("reviews", "conflicts"));
  await pick(ctx, "[ ] Checks");
  expect(callsTo(ctx, "watchPullRequest")).toEqual([
    [
      "t1",
      {
        host: "codeberg.org",
        repository: "acme/shop",
        number: 7,
        url: "https://codeberg.org/acme/shop/pulls/7",
      },
      { notify: ["reviews", kind, "conflicts"], notifyPassing: false },
    ],
  ]);
  expect(statusText(ctx)).toBe("#7: checks now wake this thread.");
  // The menu stays where it was, for the next choice and to take this one back.
  expect(labels(ctx)).toEqual(only("reviews", kind, "conflicts"));
  await pick(ctx, "[x] Conflicts");
  expect(callsTo(ctx, "watchPullRequest").at(-1)?.[2]).toEqual({
    notify: ["reviews", kind],
    notifyPassing: false,
  });
  expect(labels(ctx)).toEqual(only("reviews", kind));
  await pressKey(ctx, "Escape");
  await settle(ctx);
});

/** The run a wake starts, with the notification that began it. */
async function wake(
  ctx: TurnWorld,
  pullRequest: string,
  summary: string,
  text = "A pull request changed.",
): Promise<string> {
  const run = await startRun(ctx);
  const notification = {
    source: { kind: "pull_request", pullRequests: [pullRequest] },
    outcome: "updated",
    summary,
  };
  Object.assign(ctx.turns!.messages.at(-1)!, {
    text,
    createdBy: "system",
    creationSource: "server",
    notification,
  });
  await addItem(ctx, "notification", { id: `turn-item:user:message:${run}`, ...notification });
  await sync(ctx);
  return settle(ctx);
}

step("failing checks on {string} wake the thread", async (ctx: LinksWorld, name: string) => {
  // Its own row in the panel opens the menu too, which says what wakes the thread by now.
  await focusPanel(ctx);
  await clickText(ctx, "Fix totals");
  await settle(ctx);
  expect(select(ctx).options[0]).toMatchObject({ description: "Woken by: reviews, checks." });
  await pressKey(ctx, "Escape");
  const screen = await wake(ctx, `codeberg.org/${name}`, `${name}: checks failing`);
  expect(screen.split(`${name}: checks failing`)).toHaveLength(2);
  await settleRun(ctx, "completed", 1);
});

// --- in the merge queue ------------------------------------------------------------------------

const APP = "https://github.com/acme/app/pull/12";
const appLink = (snapshot = {}) =>
  ({ ...link(12, APP, snapshot), repository: "acme/app" }) as ThreadPullRequestLink;

/** "t1" and what its MC lists of it, in the thread list and in the thread. */
const showLinks = async (ctx: LinksWorld, links: ThreadPullRequestLink[]) => {
  const [row] = shell().threads;
  ctx.fake!.emitShell(shell([{ ...row!, pullRequests: links }]));
  await setLinks(ctx, links);
  await settle(ctx);
};

/** The words of a thread's row in the list, as on screen. */
const rowText = async (ctx: World, title: string) => {
  const lines = (await snapshot(ctx)).split("\n");
  const end = listOrigin(ctx).x + geometry(findObject(ctx, "sidebarList")).width;
  return rowLineYs(ctx, title)
    .map((y) => lines[y]!.slice(0, end))
    .join("\n");
};

step(
  "thread {string} in {string} links pull request {string}, which the MC has read once",
  async (ctx: LinksWorld) => {
    await openLinked(ctx, [appLink()]);
    await showLinks(ctx, [appLink()]);
    expect(await rowText(ctx, "Thread one")).toContain("#12 open");
  },
);

step("it enters the merge queue and the MC reads {string} again", (ctx: LinksWorld) =>
  showLinks(ctx, [appLink({ mergeQueue: { state: "QUEUED", position: 1 } })]),
);

step(
  "the client shows {string} as in the merge queue on thread {string}",
  async (ctx: LinksWorld) => {
    expect(await rowText(ctx, "Thread one")).toContain("#12 queued");
    await focusPanel(ctx);
    expect(await snapshot(ctx)).toContain("PR #12 in the merge queue");
    await pressKey(ctx, "Escape");
    await command(ctx, "This thread's pull requests…");
    expect(select(ctx).options[0]).toMatchObject({
      label: "#12 Change 12",
      description: "github.com/acme/app · in the merge queue",
    });
    await pressKey(ctx, "Escape");
    // Out of the queue again, it is open and nothing more.
    await showLinks(ctx, [appLink()]);
    expect(await rowText(ctx, "Thread one")).toContain("#12 open");
    expect(await snapshot(ctx)).not.toContain("merge queue");
  },
);

// --- the words of a wake -----------------------------------------------------------------------

// As the MC words it (wakes.ex): it leaves the badge out and shortens the text.
const BOT =
  '- acme/app#12 (https://github.com/acme/app/pull/12): New comment from coderabbitai. "_⚠️ Potential issue_ | _🟠 Major_ **`run` must return `Promise<void>`.** The handler awaits it, so a callback that returns nothing leaves the queue waiting on a promise that never settles; return the pro..."';

step(
  "a review bot starts a comment with a long HTML badge followed by a warning about `Promise<void>`",
  (ctx: LinksWorld) => openLinked(ctx, [appLink()]),
);

step("the comment wakes the thread", async (ctx: LinksWorld) => {
  // The words are another's: none of them may steer the terminal.
  await wake(ctx, "github.com/acme/app#12", "acme/app#12: new comment", `${BOT}\u001b[2J\n\nMore.`);
});

step(
  "the quote omits the badge before shortening the text and keeps `Promise<void>` intact",
  async (ctx: LinksWorld) => {
    expect(await snapshot(ctx)).not.toContain("Promise");
    await clickText(ctx, "acme/app#12: new comment");
    const screen = await snapshot(ctx);
    expect(screen).toContain("`Promise<void>`");
    const shown = itemsOf(ctx, "work").flatMap(linesOf).join(" ").replace(/\s+/gu, " ");
    expect(shown).toContain(BOT);
    expect(shown).not.toContain("\u001b");
    await clickText(ctx, "acme/app#12: new comment");
    expect(await snapshot(ctx)).not.toContain("Promise");
  },
);

// --- linking one by its address ----------------------------------------------------------------

const SHOP = "https://dev.azure.com/acme/my%20shop/_git/web-app/pullrequest/1";

step(
  "the environment also has the Azure DevOps project {string}",
  async (ctx: LinksWorld, name: string) => {
    const [row] = shell().threads;
    const projects = [project, { ...project, id: "p2", title: name, workspaceRoot: "/azure" }];
    await openLinked(ctx, []);
    await setThread(ctx, { title: "Tax work" });
    ctx.fake!.emitShell(shell([{ ...row!, title: "Tax work" }], projects as never));
    // The MC has one spelling of a repository's name, and links by it (links.ex normalize).
    ctx.fake!.override("linkPullRequest", async () => {
      const azure = { ...link(1, SHOP), repository: name.replace("dev.azure.com/", "") };
      await setLinks(ctx, [{ ...azure, snapshot: null } as ThreadPullRequestLink]);
    });
  },
);

step("the user links {string}", async (ctx: LinksWorld, address: string) => {
  await openMenu(ctx, "Link a pull request…");
  // What is no pull request's address goes nowhere, and says so.
  await answer(ctx, "https://dev.azure.com/acme/My%20Shop/_git/web%2Dapp");
  expect(statusText(ctx)).toBe("That is not the web address of a pull request.");
  expect(callsTo(ctx, "linkPullRequest")).toEqual([]);
  await openMenu(ctx, "Link a pull request…");
  await answer(ctx, address);
});

step(
  "{string} lists pull request {int} of {string}",
  async (ctx: LinksWorld, title: string, number: number, repository: string) => {
    expect(callsTo(ctx, "linkPullRequest")).toEqual([
      [
        "t1",
        {
          host: "dev.azure.com",
          repository: "acme/My%20Shop/_git/web%2Dapp",
          number,
          url: "https://dev.azure.com/acme/My%20Shop/_git/web%2Dapp/pullrequest/1",
        },
      ],
    ]);
    expect(statusText(ctx)).toContain(`is linked to ${title}.`);
    await command(ctx, "This thread's pull requests…");
    expect(select(ctx).options[0]).toMatchObject({
      label: expect.stringContaining(`${number}`),
      description: `dev.azure.com/${repository} · not read yet`,
    });
    expect(await snapshot(ctx)).toContain(repository);
  },
);

// --- a draft that is ready, here and on another machine ----------------------------------------

/** "Cart totals" and its pull request 42, beside another host's 42 that stays a draft. */
const cart = (snapshot: object) => ({
  ...shell().threads[0]!,
  title: "Cart totals",
  branch: "feature/cart",
  pullRequests: [link(42, "https://github.com/acme/shop/pull/42", snapshot)],
});
const other = (id: string) => ({
  ...cart({ isDraft: true }),
  id: id as ThreadId,
  title: `Elsewhere ${id}`,
  pullRequests: [link(42, "https://codeberg.org/acme/shop/pulls/42", { isDraft: true })],
});

step(
  "{string} is linked to pull request {int}, a draft",
  async (ctx: LinksWorld, title: string, number: number) => {
    await ready(ctx);
    // A second terminal, on another machine: Cart totals is on a machine it sees through its own.
    const away: LinksWorld = { ...ctx, connectOnBoot: false };
    for (const key of ["app", "host", "fake", "scm", "stashDir", "spaceDraftsDir", "downloadsDir"])
      delete (away as Record<string, unknown>)[key];
    const machine = useClient(away, { shellSnapshot: shell([other("t3")]) });
    const cartsMachine = fakeClient({ shellSnapshot: shell([cart({ isDraft: true })]) });
    machine.cluster.members = [
      { id: "env-desk", label: "desk", addresses: ["desk:47730"], connected: true },
    ];
    away.hostClient = makeClusterClient(machine.client, () => cartsMachine.client);
    await boot(away);
    machine.connect();
    cartsMachine.connect();
    ctx.away = { ctx: away, cartsMachine };
    ctx.fake!.emitShell(shell([cart({ isDraft: true }), other("t2")]));
    for (const terminal of [ctx, away]) {
      await settle(terminal);
      expect(await rowText(terminal, title)).toContain(`#${number} draft`);
    }
  },
);

step("pull request {int} is marked ready for review", (ctx: LinksWorld) => {
  // The MC's rows say so, and nothing else about the pull request is new.
  ctx.fake!.emitShell(shell([cart({}), other("t2")]));
  ctx.away!.cartsMachine.emitShell(shell([cart({})]));
});

const showsOpen = async (ctx: World, elsewhere: string) => {
  await settle(ctx);
  expect(await rowText(ctx, "Cart totals")).toContain("#42 open");
  expect(await rowText(ctx, "Cart totals")).not.toContain("draft");
  expect(await rowText(ctx, elsewhere)).toContain("#42 draft");
};

step(
  "the sidebar shows pull request {int} as open rather than draft",
  (ctx: LinksWorld, _number: number) => showsOpen(ctx, "Elsewhere t2"),
);
step("so does a client connected to another machine of the cluster", (ctx: LinksWorld) =>
  showsOpen(ctx.away!.ctx, "Elsewhere t3"),
);

// --- the pull request of a branch ----------------------------------------------------------------

const X = { refName: "feature/x", upstreamRef: "origin/feature/x" };
const pullRequest = (number: number, title: string, headRef: string) => ({
  number,
  title,
  url: `https://github.com/acme/shop/pull/${number}`,
  baseRef: "main",
  headRef,
  state: "open" as const,
});

/** What the source-control panel says of the branch's pull request. */
const panelText = async (ctx: World) => {
  if (!panelState(ctx).visible) await focusPanel(ctx);
  return settle(ctx);
};

step("thread {string} exists in {string} on branch {string}", async (ctx: LinksWorld) => {
  ctx.columns = 160;
  setCheckout(ctx, vcsStatus(X as never));
  await ready(ctx);
});

step(
  "a feature branch tracks the fork's main branch which has an open pull request",
  async (ctx: LinksWorld) => {
    // On the fork's main, that branch's own pull request shows.
    const pr = pullRequest(9, "Sync the fork", "main");
    setCheckout(ctx, vcsStatus({ refName: "main", pr } as never));
    expect(await panelText(ctx)).toContain("PR #9 open");
  },
);

step("the user views the feature branch", async (ctx: LinksWorld) => {
  // The MC finds none of its own for a branch that only tracks the fork's main (branches.ex).
  setCheckout(ctx, vcsStatus({ refName: "feature/x", upstreamRef: "origin/main" } as never));
});

step("the thread does not claim the main branch's pull request", async (ctx: LinksWorld) => {
  const text = await panelText(ctx);
  expect(text).toContain("on feature/x");
  expect(text).not.toContain("#9");
  expect(gitState(ctx).actions.find(({ id }) => id === "menu-pr")).toMatchObject({
    action: "create_pr",
  });
  expect(await rowText(ctx, "Thread one")).not.toContain("#");
});

step(
  "a thread switched branches and the MC is looking up the new branch's pull request",
  async (ctx: LinksWorld) => {
    const [row] = shell().threads;
    ctx.fake!.emitShell(shell([row!, { ...row!, id: "t2" as ThreadId, title: "Elsewhere" }]));
    setCheckout(ctx, vcsStatus({ ...X, pr: pullRequest(9, "The old one", "feature/x") } as never));
    expect(await panelText(ctx)).toContain("PR #9 open");
    await selectThread(ctx, "Elsewhere");
    // The switch, as the MC tells it: the new branch, and no pull request of it yet.
    setCheckout(ctx, vcsStatus({ refName: "feature/y" }));
  },
);

step("the user visits the thread before the lookup returns", async (ctx: LinksWorld) => {
  await selectThread(ctx, "Thread one");
  const text = await panelText(ctx);
  expect(text).toContain("on feature/y");
  expect(text).not.toContain("#9");
});

step(
  "the new branch's open pull request appears without waiting for a periodic refresh",
  async (ctx: LinksWorld) => {
    const asked = ctx.fake!.calls.length;
    // The lookup returns: the MC's own stream brings it. The client's clock never moves on, and
    // it asks nobody.
    setCheckout(
      ctx,
      vcsStatus({ refName: "feature/y", pr: pullRequest(10, "The new one", "feature/y") } as never),
    );
    const text = await panelText(ctx);
    expect(text).toContain("on feature/y");
    expect(text).toContain("PR #10 open");
    expect(ctx.fake!.calls.slice(asked)).toEqual([]);
  },
);
