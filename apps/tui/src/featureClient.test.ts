import { describe, expect, it } from "bun:test";

import { reviewSourceDiff } from "./featureClient.ts";

describe("reviewSourceDiff", () => {
  // The MC's preview sends both sources, the working tree first.
  const sources = [
    { kind: "working-tree", diff: "uncommitted", truncated: true },
    { kind: "branch-range", diff: "committed", truncated: false, files: [] },
  ] as const;

  it("a base asks for the commits since it", () => {
    expect(reviewSourceDiff(sources, "main")).toEqual({
      diff: "committed",
      truncated: false,
      files: [],
    });
  });

  it("no base asks for the uncommitted changes, whose files the MC may not know", () => {
    expect(reviewSourceDiff(sources, null)).toEqual({
      diff: "uncommitted",
      truncated: true,
      files: null,
    });
  });

  it("a source the MC did not send is an empty diff, not the other one", () => {
    expect(reviewSourceDiff([sources[1]], null)).toMatchObject({ diff: "", truncated: false });
  });
});
