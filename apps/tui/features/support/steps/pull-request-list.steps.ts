// source-control/pull-request-list.feature as the terminal client delivers it: the list behind
// "Pull request actions…", searched as the user types. What the hosts search and how a refusal
// is worded is proved by the MC's steps; the fake plays both back.
import { expect } from "bun:test";
import type { PullRequestListEntry } from "@hal-c2/contracts";

import type { TuiSelectState } from "../../../src/host/composerState.ts";
import { step } from "../../steps.ts";
import { ready, setCheckout, settle, statusText, vcsStatus } from "../gitWorld.ts";
import { pressKey, typeText, type World } from "../world.ts";
import { openPullRequest, world } from "./pull-request-actions.steps.ts";
import { command } from "./slice-repository.steps.ts";

interface ListWorld extends World {
  listed?: PullRequestListEntry[];
  /** What the host's own search answers, by what is searched for; held until `answer`. */
  found?: Record<string, PullRequestListEntry[]>;
  answer?: () => void;
  credential?: string;
  /** Read by "the user searches for …" (thread-search.steps.ts). */
  search?: (ctx: World, query: string) => Promise<void>;
}

const select = (ctx: World) => ctx.host!.state.get("select") as TuiSelectState;
const numbers = (ctx: World) =>
  select(ctx).options.flatMap(({ label }) => /^#(\d+) /u.exec(label)?.[1] ?? []);
const reads = (ctx: World) =>
  ctx
    .fake!.calls.filter((call) => call.method === "listPullRequests")
    .map((call) => call.args[1] as { query?: string } | undefined);

/** Another open pull request of the same repository. */
function entry(ctx: World, number: number, title: string): PullRequestListEntry {
  openPullRequest(ctx, number);
  return { ...world(ctx).entry!, title };
}

/** The list as the MC answers it, and its searches, which wait for `answer`. */
function serveList(ctx: ListWorld): void {
  ctx.fake!.override("listPullRequests", async (_project, options) => {
    const query = options?.query;
    if (query === undefined) return { entries: ctx.listed!, errors: [], providers: [] } as never;
    await new Promise<void>((resolve) => (ctx.answer = resolve));
    return { entries: ctx.found?.[query] ?? [], errors: [], providers: [] } as never;
  });
}

// --- searching -----------------------------------------------------------------------------------

step(
  "pull request {int} is titled {string}",
  async (ctx: ListWorld, number: number, title: string) => {
    ctx.listed = [entry(ctx, 7, "Move the cart"), entry(ctx, number, title)];
    await ready(ctx);
    serveList(ctx);
  },
);

step("the user searches pull requests for {string}", async (ctx: ListWorld, query: string) => {
  await command(ctx, "Pull request actions…");
  await typeText(ctx, query);
});

step("pull request {int} is listed", async (ctx: ListWorld, number: number) => {
  // At once, by what the client holds: the host is still looking.
  expect(ctx.answer).toBeDefined();
  expect(numbers(ctx)).toEqual([String(number)]);
  expect(await settle(ctx)).toContain(`#${number} Completed toast`);
});

step("it is still listed once the host's own search has answered", async (ctx: ListWorld) => {
  // The host matches whole words only, and finds nothing.
  ctx.answer!();
  await settle(ctx);
  ctx.answer!();
  await settle(ctx);
  expect(reads(ctx).at(-1)).toMatchObject({ query: "toa" });
  expect(numbers(ctx)).toEqual(["42"]);
  expect(select(ctx).options[0]!.description).not.toContain("matches in the description");
});

step(
  "pull requests 24, 45 and 50 mention {string} in their number, title and description respectively",
  async (ctx: ListWorld, query: string) => {
    const byNumber = entry(ctx, 24, "Add tax to the cart");
    const byTitle = entry(ctx, 45, `Follow up on ${query}`);
    const byDescription = entry(ctx, 50, "Round the totals");
    // Newest first, as the MC lists them: the other way round from how well they match.
    ctx.listed = [byDescription, byTitle, byNumber];
    ctx.found = { [query]: [byDescription, byTitle] };
    ctx.search = searchList;
    await ready(ctx);
    serveList(ctx);
  },
);

async function searchList(ctx: ListWorld, query: string): Promise<void> {
  await command(ctx, "Pull request actions…");
  await typeText(ctx, query);
  while (reads(ctx).at(-1)?.query !== query) {
    ctx.answer!();
    await settle(ctx);
  }
  ctx.answer!();
  await settle(ctx);
}

step(
  /^the results start with (\d+) followed by (\d+) and then (\d+)$/,
  (ctx: ListWorld, ...order: string[]) => {
    expect(numbers(ctx)).toEqual(order.slice(0, 3));
  },
);

step(
  /^only (\d+) is described as matching in the description$/,
  (ctx: ListWorld, number: string) => {
    const described = select(ctx).options.filter((option) =>
      option.description.startsWith("matches in the description"),
    );
    expect(described.map((option) => option.label)).toEqual([`#${number} Round the totals`]);
  },
);

// --- what the list says when it cannot be read ------------------------------------------------------

/** As `HalC2.PullRequests` words each (`unseen_by`). */
const REFUSED: Record<string, [reason: string, advice: string]> = {
  "the GitHub token saved in Settings": [
    "the GitHub token saved in Settings cannot see it.",
    "Give the token access, or change it in Settings › Source Control.",
  ],
  "the MC's environment token": [
    "the MC's environment token (GH_TOKEN) cannot see it.",
    "Give the token access, or save another in Settings › Source Control, which is used instead.",
  ],
  "the GitHub CLI's login": [
    "the GitHub CLI's login cannot see it.",
    "Switch to an account that can with `gh auth login`, or save a token in Settings › Source Control.",
  ],
};

step(
  /^the pull requests of the private repository "acme\/shop" are read with (.+)$/,
  async (ctx: ListWorld, credential: string) => {
    ctx.credential = credential;
    ctx.columns = 160;
    setCheckout(ctx, vcsStatus());
    await ready(ctx);
  },
);

step("GitHub says that credential cannot see {string}", (ctx: ListWorld, repository: string) => {
  world(ctx).listErrors = [
    { projectTitle: repository, message: REFUSED[ctx.credential!]!.join(" ") },
  ];
});

step("the user lists pull requests", async (ctx: ListWorld) => {
  await command(ctx, "Pull request actions…");
  await settle(ctx);
});

const said = (ctx: World) => statusText(ctx).replace(/\s+/gu, " ");

step(
  /^"acme\/shop" reports it is unavailable because (.+) cannot see it$/,
  (ctx: ListWorld, credential: string) => {
    expect(said(ctx)).toStartWith("acme/shop could not be read: ");
    expect(said(ctx)).toContain(REFUSED[credential]![0]);
    // An unreadable repository is never taken for one with nothing open.
    expect(said(ctx)).not.toContain("No open pull requests");
  },
);

step(/^it says what to do about (.+)$/, async (ctx: ListWorld, credential: string) => {
  expect(said(ctx)).toEndWith(REFUSED[credential]![1]);
  // The status line has no room for it all: the list says it whole, and tries again.
  const screen = (await settle(ctx)).replace(/[│\s]+/gu, " ");
  expect(screen).toContain(REFUSED[credential]!.join(" "));
  world(ctx).listErrors = [];
  const before = reads(ctx).length;
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(reads(ctx)).toHaveLength(before + 1);
  expect(said(ctx)).toBe("No open pull requests.");
});

// --- when it is read again ------------------------------------------------------------------------

step("a pull request refresh signal arrives", async (ctx: ListWorld) => {
  ctx.listed = [entry(ctx, 42, "Add tax to the cart")];
  await ready(ctx);
  serveList(ctx);
  await command(ctx, "Pull request actions…");
  expect(numbers(ctx)).toEqual(["42"]);
  // The view goes; the host then has another one, and the MC's streams say so.
  await pressKey(ctx, "Escape");
  await settle(ctx);
  ctx.listed = [entry(ctx, 43, "Round the totals"), ...ctx.listed];
});

step("no view shows a query that is only kept by its idle time", async (ctx: ListWorld) => {
  setCheckout(ctx, vcsStatus({ aheadCount: 1 }));
  await settle(ctx);
});

step("it is marked stale and refreshes the next time a view reads it", async (ctx: ListWorld) => {
  expect(reads(ctx)).toHaveLength(1);
  await command(ctx, "Pull request actions…");
  expect(reads(ctx)).toHaveLength(2);
  expect(numbers(ctx)).toEqual(["43", "42"]);
});
