import { describe, expect, it } from "bun:test";
import type { VcsStatusResult } from "@hal-c2/contracts";

import { buildTuiGitState } from "./gitState.ts";

const syncLine = (over: Partial<VcsStatusResult>, width = 32) =>
  buildTuiGitState({
    status: {
      isRepo: true,
      hasPrimaryRemote: true,
      isDefaultRef: false,
      refName: "feature/tax",
      hasWorkingTreeChanges: false,
      workingTree: { files: [], insertions: 0, deletions: 0 },
      hasUpstream: true,
      aheadCount: 0,
      behindCount: 0,
      pr: null,
      ...over,
    },
    busy: false,
    selectedIndex: 0,
    commitPrompt: null,
    width,
  } as Parameters<typeof buildTuiGitState>[0]).syncLine;

describe("syncLine", () => {
  it("names the upstream the counts are against", () => {
    const upstreamRef = "origin/main";
    expect(syncLine({ upstreamRef, aheadCount: 2, behindCount: 1 })).toBe("↑2 ↓1 origin/main");
    expect(syncLine({ upstreamRef })).toBe("up to date with origin/main");
  });

  it("reads as before without a name, and is empty without an upstream", () => {
    expect(syncLine({ aheadCount: 2 })).toBe("↑2 upstream");
    expect(syncLine({})).toBe("up to date with upstream");
    expect(syncLine({ hasUpstream: false })).toBe("");
  });

  it("shortens a long name in its middle and keeps the counts", () => {
    const upstreamRef = "origin/feature/rewrite-the-whole-cart/tax-lines";
    const line = syncLine({ upstreamRef, aheadCount: 12, behindCount: 345 });
    expect(Bun.stringWidth(line)).toBe(28);
    expect(line).toStartWith("↑12 ↓345 origin/fe");
    expect(line).toEndWith("tax-lines");
  });
});
