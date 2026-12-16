import { describe, expect, it } from "bun:test";

import { reviewSourceDiff } from "./featureClient.ts";

describe("reviewSourceDiff", () => {
  // The MC's preview sends both sources, the working tree first.
  const sources = [
    { kind: "working-tree", diff: "uncommitted" },
    { kind: "branch-range", diff: "committed" },
  ];

  it("a base asks for the commits since it", () => {
    expect(reviewSourceDiff(sources, "main")).toBe("committed");
  });

  it("no base asks for the uncommitted changes", () => {
    expect(reviewSourceDiff(sources, null)).toBe("uncommitted");
  });

  it("a source the MC did not send is an empty diff, not the other one", () => {
    expect(reviewSourceDiff([sources[1]!], null)).toBe("");
  });
});
