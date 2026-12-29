import { expect, it } from "bun:test";
import type { PullRequestListEntry } from "@hal-c2/contracts";

import type { PullRequestListing } from "../../featureClient.ts";
import type { PickRequest } from "../composerState.ts";
import type { FeatureKit } from "./kit.ts";
import { pullRequestKey, pullRequestList, searchedPullRequests } from "./pullRequestList.ts";

const entry = (number: number, over: Partial<PullRequestListEntry> = {}) =>
  ({
    projectId: "p1",
    host: "github.com",
    repository: "acme/shop",
    number,
    title: `Change ${number}`,
    url: `https://github.com/acme/shop/pull/${number}`,
    headBranch: `branch-${number}`,
    baseBranch: "main",
    state: "open",
    isDraft: false,
    ...over,
  }) as PullRequestListEntry;
const listing = (entries: PullRequestListEntry[], over: object = {}) =>
  ({ entries, errors: [], providers: [], ...over }) as unknown as PullRequestListing;

/** The project's list on screen; every read of it waits in `asks` for the test's answer. */
async function open(first: PullRequestListing) {
  const asks: Array<PromiseWithResolvers<PullRequestListing> & { query?: string }> = [];
  const statuses: string[] = [];
  const opened: PullRequestListEntry[] = [];
  let menu!: PickRequest;
  let shown: Partial<PickRequest> = {};
  const kit = {
    client: {
      listPullRequests: (_id: string, { query }: { query?: string }) => {
        const ask = Object.assign(Promise.withResolvers<PullRequestListing>(), { query });
        asks.push(ask as (typeof asks)[number]);
        return ask.promise;
      },
    },
    workspace: () => ({ projectId: "p1", cwd: "/repo" }),
    status: (text: string) => statuses.push(text),
    track: (promise: Promise<unknown>) => promise,
    menu: (request: PickRequest) => {
      menu = request;
      shown = request;
      return (next: Partial<PickRequest>) => (shown = { ...shown, ...next });
    },
  } as unknown as FeatureKit;
  const settle = () => new Promise<void>((resolve) => setImmediate(resolve));
  pullRequestList(kit, (chosen) => opened.push(chosen), String)();
  asks[0]!.resolve(first);
  await settle();
  const labels = () => shown.options!.map(({ label }) => label);
  return { asks, statuses, opened, settle, labels, menu: () => menu, shown: () => shown };
}

it("tells apart pull requests with one number by machine, host and repository", async () => {
  const same = [
    entry(42),
    entry(42, { host: "git.example.org", url: "https://git.example.org/acme/shop/pull/42" }),
    entry(42, { repository: "acme/docs", url: "https://github.com/acme/docs/pull/42" }),
    entry(42, { projectId: "env-desktop:p1" as never }),
  ];
  expect(new Set(same.map(pullRequestKey)).size).toBe(4);
  expect(pullRequestKey(entry(42, { host: "GitHub.com", repository: "Acme/Shop" }))).toBe(
    pullRequestKey(entry(42)),
  );
  const { menu, shown, opened } = await open(listing(same));
  expect(shown().options!.map(({ description }) => description)).toEqual([
    "branch-42 → main · github.com/acme/shop",
    "branch-42 → main · git.example.org/acme/shop",
    "branch-42 → main · github.com/acme/docs",
    "branch-42 → main · github.com/acme/shop",
    undefined as never,
  ]);
  menu().onChoose(shown().options![1]!.value);
  expect(opened).toEqual([same[1]!]);
});

it("lists a search's best match first, the number before titles before branches", () => {
  const entries = [
    entry(7, { title: "Other", headBranch: "fix-42" }),
    entry(8, { title: "Follow up to 42" }),
    entry(420),
    entry(42),
    entry(9, { title: "Unrelated" }),
    entry(10, { title: "In words" }),
  ];
  const found = searchedPullRequests(entries, "42", new Set([pullRequestKey(entries[5]!)]));
  expect(found.map((row) => [row.entry.number, row.inDescription])).toEqual([
    [42, false],
    [420, false],
    [8, false],
    [7, false],
    [10, true],
  ]);
  expect(searchedPullRequests(entries, "#42", new Set()).map((row) => row.entry.number)).toEqual([
    42, 420,
  ]);
});

it("asks the hosts one search at a time, and only for what is typed last", async () => {
  const { asks, menu, settle, labels, shown } = await open(listing([entry(1), entry(2)]));
  menu().onSearch!("t");
  menu().onSearch!("ta");
  menu().onSearch!("tax");
  expect(asks.map(({ query }) => query)).toEqual([undefined, "t"]);
  expect(shown().emptyText).toBe("Looking on the host…");
  // The answer to "t" is not taken for one to "tax".
  asks[1]!.resolve(listing([entry(3, { title: "Later" })]));
  await settle();
  expect(asks.map(({ query }) => query)).toEqual([undefined, "t", "tax"]);
  expect(labels()).toEqual([]);
  asks[2]!.resolve(listing([entry(4, { title: "Rounding" })]));
  await settle();
  expect(labels()).toEqual(["#4 Rounding"]);
  expect(shown().options![0]!.description).toContain("matches in the description");
});

it("asks nothing further once the list is closed", async () => {
  const { asks, menu, settle } = await open(listing([entry(1)]));
  menu().onSearch!("t");
  menu().onSearch!("tax");
  menu().onClose!();
  asks[1]!.resolve(listing([]));
  await settle();
  expect(asks).toHaveLength(2);
});

it("says a host's search failed and keeps the rows it has", async () => {
  const { asks, menu, settle, labels, statuses } = await open(
    listing([entry(1, { title: "Tax" })]),
  );
  menu().onSearch!("tax");
  asks[1]!.reject("rate limited");
  await settle();
  expect(labels()).toEqual(["#1 Tax"]);
  expect(statuses.at(-1)).toBe("The search on the host failed: rate limited");
});

it("shows a repository it could not read as a row, without control characters", async () => {
  const { shown, statuses, menu, asks } = await open(
    listing([entry(1, { title: "Red\u001b[31m\u0007 title" })], {
      errors: [{ projectTitle: "shop", message: "\u001b]0;x\u0007Sign in to gh." }],
    }),
  );
  expect(shown().options!.slice(0, 2)).toMatchObject([
    { label: "#1 Red title" },
    { label: "shop could not be read", detail: "Sign in to gh." },
  ]);
  expect(statuses.at(-1)).toBe("shop could not be read: Sign in to gh.");
  menu().onChoose(shown().options![1]!.value);
  expect(asks).toHaveLength(2);
});
