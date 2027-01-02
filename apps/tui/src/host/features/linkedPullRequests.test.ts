import { expect, it } from "bun:test";
import type { ThreadPullRequestLink } from "@hal-c2/contracts";

import type { FeatureKit } from "./kit.ts";
import { linkedPullRequests, type LinkedPullRequests } from "./linkedPullRequests.ts";

const link = (number: number, over: object = {}, url?: string) =>
  ({
    host: "github.com",
    repository: "acme/shop",
    number,
    url: url ?? `https://github.com/acme/shop/pull/${number}`,
    snapshot: { state: "open", title: `Change ${number}`, isDraft: false, ...over },
  }) as unknown as ThreadPullRequestLink;

function card(pullRequests: ReadonlyArray<ThreadPullRequestLink>) {
  let shown!: LinkedPullRequests;
  let published = 0;
  const open = { id: "t1", pullRequests };
  const linked = linkedPullRequests({
    store: { getState: () => ({ selection: { kind: "thread", id: "t1" }, detail: open }) },
    state: {
      set: (_key: string, value: LinkedPullRequests) => {
        shown = value;
        published += 1;
      },
    },
    hostPluginOff: () => null,
  } as unknown as Pick<FeatureKit, "store" | "state" | "hostPluginOff">);
  linked.sync();
  return { ...linked, open, shown: () => shown, published: () => published };
}

it("shows the action started last until that one ends", () => {
  const { begin, shown } = card([link(42)]);
  const endReady = begin(link(42), "ready");
  const endMerge = begin({ host: "GitHub.com", repository: "Acme/Shop", number: 42 }, "merge");
  endReady();
  expect(shown().rows[0]!.state).toBe("merging…");
  endMerge();
  expect(shown().rows[0]!.state).toBe("open");
});

it("goes back to the action still under way when the one started after it ends first", () => {
  const { begin, shown } = card([link(42)]);
  const endMerge = begin(link(42), "merge");
  begin(link(42), "ready")();
  expect(shown().rows[0]!.state).toBe("merging…");
  endMerge();
  expect(shown().rows[0]!.state).toBe("open");
});

it("says how an open pull request's checks stand, and nothing of a finished one's", () => {
  const { shown } = card([
    link(1, { checksState: "passing" }),
    link(2, { checksState: "failing", isDraft: true }),
    link(3, { checksState: "pending" }),
    link(4, { checksState: "passing", state: "merged" }),
  ]);
  expect(shown().rows.map(({ state }) => state)).toEqual([
    "open checks ✓",
    "draft checks ✗",
    "open checks …",
    "merged",
  ]);
});

it("says each state, and shows only the text and web links of a host's answer", () => {
  const { shown } = card([
    link(1, { isDraft: true, title: "A\u001b[31m red\u0007 title that is far too long to fit" }),
    link(2, { autoMergeEnabled: true }),
    link(3, { state: "merged" }, "javascript:alert(1)"),
    { ...link(4), snapshot: null },
    link(5),
    link(6),
  ]);
  expect(shown().rows.map(({ state, tone, url }) => [state, tone, url])).toEqual([
    ["draft", "open", "https://github.com/acme/shop/pull/1"],
    ["auto-merge on", "open", "https://github.com/acme/shop/pull/2"],
    ["merged", "merged", ""],
    ["", "other", "https://github.com/acme/shop/pull/4"],
  ]);
  expect(shown().more).toBe("+2 more");
  const [first] = shown().rows;
  // eslint-disable-next-line no-control-regex
  expect(first!.title).not.toMatch(/[\u0000-\u001f]/);
  expect(`${first!.name} ${first!.state} ${first!.title}`.length).toBeLessThanOrEqual(38);
});

it("shows one in the merge queue as such, and not a layer the user took off its stack", () => {
  const { shown } = card([
    link(1, { mergeQueue: { position: 2 }, autoMergeEnabled: true }),
    { ...link(2), source: "stack-dismissed" },
  ]);
  expect(shown().rows.map(({ key, state }) => [key, state])).toEqual([
    ["github.com/acme/shop#1", "in the merge queue"],
  ]);
});

it("publishes only what changed", () => {
  const { sync, open, published } = card([link(42)]);
  const before = published();
  open.pullRequests = [link(42)];
  sync();
  expect(published()).toBe(before);
});
