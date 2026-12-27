import { describe, expect, it } from "bun:test";

import type { VcsStatusResult } from "@hal-c2/contracts";
import type { TuiClusterState } from "./clusterState.ts";
import type { KeyNameOf } from "../keymap.ts";
import type { TuiLoadBalancingState } from "./loadBalancingState.ts";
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

describe("the Settings load balancing hint", () => {
  const hint = (keyName?: KeyNameOf) =>
    buildTuiSettingsState({
      active: true,
      detail: null,
      vcsStatus: null,
      cluster: { status: null, error: null, invite: null } as unknown as TuiClusterState,
      loadBalancing: {
        machines: [],
        settings: { enabled: false, weights: {} },
        error: null,
      } as unknown as TuiLoadBalancingState,
      width: 80,
      ...(keyName && { keyName }),
    })
      .groups.flatMap((group) => group.rows)
      .find((row) => row.value.startsWith("turn it on or off"))?.label;

  it("names the key its page has now, or the palette when it has none", () => {
    expect(hint()).toBe("press b");
    expect(hint((action) => (action === "settings.loadBalancing" ? "z" : null))).toBe("press z");
    expect(hint(() => null)).toBe("in the palette");
  });
});
