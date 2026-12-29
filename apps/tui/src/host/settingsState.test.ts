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

describe("the Settings notice of machines on other versions", () => {
  const notice = (version?: string) =>
    buildTuiSettingsState({
      active: true,
      detail: null,
      vcsStatus: null,
      cluster: {
        status: {
          clustered: true,
          label: "desk",
          version,
          members: [{ id: "laptop", label: "laptop", connected: true, version: "1.2.0" }],
        },
        error: null,
        invite: null,
      } as unknown as TuiClusterState,
      loadBalancing: null,
      width: 80,
    })
      .groups.flatMap((group) => group.rows)
      .some((row) => row.label === "versions");

  it("needs this machine's own version to compare with", () => {
    expect(notice("1.3.0")).toBe(true);
    expect(notice("1.2.0")).toBe(false);
    expect(notice(undefined)).toBe(false);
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

describe("the Settings list of saved shortcuts", () => {
  it("is told in full, however narrow the pane or long the keys", () => {
    const why = "Show / hide the terminal: unavailable, a terminal does not send this key";
    const shown = (width: number) =>
      buildTuiSettingsState({
        active: true,
        detail: null,
        vcsStatus: null,
        cluster: { status: null, error: null, invite: null } as unknown as TuiClusterState,
        loadBalancing: null,
        keyGroups: [
          {
            title: "Saved shortcuts",
            inFull: true,
            bindings: [{ keys: "Ctrl+Shift+PageDown", description: why }],
          },
        ],
        width,
      }).groups.at(-1)!.rows;
    for (const width of [50, 66, 120]) {
      const rows = shown(width);
      expect(rows.map((row) => row.value).join(" ")).toBe(why);
      expect(rows.map((row) => row.label).join("")).toBe("Ctrl+Shift+PageDown");
      // Border, padding and scroll bar take the pane's other columns.
      for (const row of rows)
        expect(row.line.chunks.map((chunk) => chunk.text).join("").length).toBeLessThanOrEqual(
          width - 5,
        );
    }
  });
});
