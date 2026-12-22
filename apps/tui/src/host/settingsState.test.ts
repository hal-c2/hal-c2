import { describe, expect, it } from "bun:test";

import type { VcsStatusResult } from "@hal-c2/contracts";
import type { TuiClusterState } from "./clusterState.ts";
import { buildTuiSettingsState } from "./settingsState.ts";

const workingTree = (status: Partial<VcsStatusResult>) =>
  buildTuiSettingsState({
    active: true,
    detail: null,
    vcsStatus: { refName: "main", pr: null, ...status } as unknown as VcsStatusResult,
    cluster: { status: null, error: null, invite: null } as unknown as TuiClusterState,
    loadBalancing: null,
    width: 80,
  })
    .groups.flatMap((group) => group.rows)
    .find((row) => row.label === "working tree")?.value;

describe("the Settings working tree row", () => {
  it("says a merge is waiting on its commit instead of clean", () => {
    expect(workingTree({ hasWorkingTreeChanges: false, mergeInProgress: true })).toBe(
      "merge in progress, ready to commit",
    );
    expect(workingTree({ hasWorkingTreeChanges: false })).toBe("clean");
  });
});
