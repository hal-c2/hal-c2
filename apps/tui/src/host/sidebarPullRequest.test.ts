import { expect, test } from "bun:test";
import type { ThreadPullRequestLink } from "@hal-c2/contracts";

import { ansi, type Palette } from "../theme.ts";
import { pullRequestMark, pullRequestOf } from "./sidebarPullRequest.ts";

const palette = { success: "green", dim: "grey" } as unknown as Palette;
const link = (number: number, snapshot: object | null, over: object = {}) =>
  ({
    host: "github.com",
    repository: "acme/shop",
    number,
    url: `https://github.com/acme/shop/pull/${number}`,
    source: "manual",
    snapshot,
    ...over,
  }) as unknown as ThreadPullRequestLink;

test("the last still open stands for the thread, else the one linked last", () => {
  const open = { state: "open" };
  const merged = { state: "merged" };
  expect(pullRequestOf([link(1, open), link(2, open), link(3, merged)])?.number).toBe(2);
  expect(pullRequestOf([link(1, merged), link(2, merged)])?.number).toBe(2);
  expect(pullRequestOf([link(1, merged), link(2, null)])?.number).toBe(2);
  // One the user took off the stack does not come back here.
  expect(pullRequestOf([link(1, open, { source: "stack-dismissed" })])).toBeUndefined();
  expect(pullRequestOf(undefined)).toBeUndefined();
});

test("a row says where it stands in one word", () => {
  const mark = (snapshot: object | null) => pullRequestMark([link(42, snapshot)], palette);
  expect(mark({ state: "open" })).toEqual({ text: "#42 open", fg: palette.success });
  expect(mark({ state: "open", isDraft: true })).toEqual({ text: "#42 draft", fg: palette.dim });
  expect(mark({ state: "open", mergeQueue: { position: 1 } })?.text).toBe("#42 queued");
  expect(mark({ state: "merged" })).toEqual({ text: "#42 merged", fg: ansi("magenta") });
  expect(mark({ state: "closed" })?.text).toBe("#42 closed");
  // Nothing is claimed of one the MC has not read.
  expect(mark(null)?.text).toBe("#42");
  expect(pullRequestMark([], palette)).toBeNull();
});
