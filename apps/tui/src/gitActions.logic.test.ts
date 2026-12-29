import { describe, expect, it } from "bun:test";

import type { VcsStatusResult } from "@hal-c2/contracts";
import {
  buildGitMenuItems,
  buildGitPanelActions,
  featureBranchUnavailableReason,
  mergeVcsStatus,
  vcsStatusFold,
  resolveGitQuickAction,
} from "./gitActions.logic.ts";

const status = (over: Partial<VcsStatusResult>): VcsStatusResult =>
  ({
    isRepo: true,
    hasPrimaryRemote: true,
    isDefaultRef: false,
    refName: "feature/x",
    hasWorkingTreeChanges: false,
    workingTree: { files: [], insertions: 0, deletions: 0 },
    hasUpstream: true,
    aheadCount: 0,
    behindCount: 0,
    pr: null,
    ...over,
  }) as unknown as VcsStatusResult;

const openPr = {
  number: 7,
  title: "x",
  url: "https://example/pr/7",
  baseRef: "main",
  headRef: "feature/x",
  state: "open",
};

describe("resolveGitQuickAction", () => {
  it("Given a busy state, then it shows a disabled in-progress hint", () => {
    const action = resolveGitQuickAction(status({}), true);
    expect(action).toMatchObject({ kind: "show_hint", disabled: true });
  });

  it("Given working-tree changes on a feature branch with upstream, then it offers Commit, push & PR", () => {
    const action = resolveGitQuickAction(status({ hasWorkingTreeChanges: true }), false);
    expect(action).toMatchObject({
      kind: "run_action",
      action: "commit_push_pr",
      label: "Commit, push & PR",
    });
  });

  // Every conflict resolved toward the current branch: the tree is clean, the merge is not
  // concluded until a commit records its second parent (hal-c2#3548).
  it("Given a merge in progress on a clean tree, then it offers Commit and holds the PR back", () => {
    const merging = status({ mergeInProgress: true, aheadCount: 1, aheadOfDefaultCount: 1 });
    expect(resolveGitQuickAction(merging, false)).toMatchObject({
      kind: "run_action",
      action: "commit_push_pr",
    });
    const items = buildGitMenuItems(merging, false);
    expect(items.find((item) => item.id === "commit")).toMatchObject({ disabled: false });
    expect(items.find((item) => item.id === "pr")).toMatchObject({ disabled: true });
  });

  it("Given ahead of upstream with no PR, then it offers Push & create PR", () => {
    const action = resolveGitQuickAction(status({ aheadCount: 2 }), false);
    expect(action).toMatchObject({
      kind: "run_action",
      action: "create_pr",
      label: "Push & create PR",
    });
  });

  it("Given an open PR that is up to date, then it offers View PR", () => {
    const action = resolveGitQuickAction(status({ pr: openPr as never }), false);
    expect(action).toMatchObject({ kind: "open_pr", label: "View PR" });
  });

  it("Given changes on a branch behind its upstream, then it offers only Commit", () => {
    const action = resolveGitQuickAction(
      status({ hasWorkingTreeChanges: true, behindCount: 1 }),
      false,
    );
    expect(action).toMatchObject({ kind: "run_action", action: "commit", label: "Commit" });
  });

  it("Given behind upstream, then it offers Pull", () => {
    const action = resolveGitQuickAction(status({ behindCount: 1 }), false);
    expect(action).toMatchObject({ kind: "run_pull", label: "Pull" });
  });

  it("Given no upstream and no commits, then Push is disabled with a hint", () => {
    const action = resolveGitQuickAction(status({ hasUpstream: false, aheadCount: 0 }), false);
    expect(action).toMatchObject({ kind: "show_hint", label: "Push", disabled: true });
  });

  it("uses a push-only action for a clean default branch that is ahead", () => {
    expect(
      resolveGitQuickAction(
        status({ isDefaultRef: true, hasUpstream: true, aheadCount: 1 }),
        false,
      ),
    ).toMatchObject({ kind: "run_action", label: "Push", action: "push" });
    expect(
      resolveGitQuickAction(
        status({ isDefaultRef: true, hasUpstream: false, aheadCount: 1 }),
        false,
      ),
    ).toMatchObject({ kind: "run_action", label: "Push", action: "push" });
  });
});

describe("mergeVcsStatus", () => {
  const local = {
    isRepo: true,
    hasPrimaryRemote: true,
    isDefaultRef: false,
    refName: "feature/x",
    hasWorkingTreeChanges: true,
    workingTree: { files: [], insertions: 0, deletions: 0 },
  } as never;
  const remote = { hasUpstream: true, aheadCount: 3, behindCount: 1, pr: null } as never;

  it("Given no local result yet, then the merged status is null", () => {
    expect(mergeVcsStatus(null, remote)).toBeNull();
  });

  it("Given local with no remote, then it defaults remote fields to 'no upstream'", () => {
    const merged = mergeVcsStatus(local, null);
    expect(merged).toMatchObject({ hasUpstream: false, aheadCount: 0, behindCount: 0, pr: null });
    expect(merged?.refName).toBe("feature/x");
  });

  it("Given local and remote, then it combines both halves", () => {
    const merged = mergeVcsStatus(local, remote);
    expect(merged).toMatchObject({ hasWorkingTreeChanges: true, aheadCount: 3, behindCount: 1 });
    expect(merged).not.toHaveProperty("upstreamRef");
  });

  it("Given a named upstream, then its name comes with the counts", () => {
    const named = { ...(remote as object), upstreamRef: "main" } as never;
    expect(mergeVcsStatus(local, named)).toMatchObject({ upstreamRef: "main", aheadCount: 3 });
  });

  it("Given each half on its own, then the other half stays as it was", () => {
    const fold = vcsStatusFold();
    expect(fold({ _tag: "remoteUpdated", remote })).toBeNull();
    expect(fold({ _tag: "localUpdated", local })).toMatchObject({ aheadCount: 3 });
    const clean = { ...(local as object), hasWorkingTreeChanges: false } as never;
    expect(fold({ _tag: "localUpdated", local: clean })).toMatchObject({
      hasWorkingTreeChanges: false,
      aheadCount: 3,
    });
    expect(fold({ _tag: "remoteUpdated", remote: null })).toMatchObject({
      refName: "feature/x",
      hasWorkingTreeChanges: false,
      hasUpstream: false,
    });
  });
});

describe("buildGitMenuItems", () => {
  it("Given a feature branch ahead with no PR, then Create PR is enabled and View PR is absent", () => {
    const items = buildGitMenuItems(status({ aheadCount: 2 }), false);
    expect(items.map((i) => i.label)).toEqual(["Commit", "Push", "Create PR"]);
    const pr = items.find((i) => i.id === "pr");
    expect(pr).toMatchObject({ label: "Create PR", action: "create_pr", disabled: false });
    expect(items.find((i) => i.id === "push")?.disabled).toBe(false);
  });

  it("Given an open PR, then the PR item becomes a clickable View PR with the url", () => {
    const items = buildGitMenuItems(status({ pr: openPr as never }), false);
    const pr = items.find((i) => i.id === "pr");
    expect(pr).toMatchObject({ label: "View PR", action: null, openUrl: "https://example/pr/7" });
  });

  it("Given no primary remote, then only Commit is offered", () => {
    const items = buildGitMenuItems(status({ hasPrimaryRemote: false }), false);
    expect(items.map((i) => i.label)).toEqual(["Commit"]);
  });

  it("Given a busy state, then every actionable item is disabled", () => {
    const items = buildGitMenuItems(status({ hasWorkingTreeChanges: true, aheadCount: 2 }), true);
    expect(items.every((i) => i.disabled)).toBe(true);
  });
});

describe("buildGitPanelActions", () => {
  it("Given a workspace is not a repository, then it offers an honest initialization hint", () => {
    expect(buildGitPanelActions(status({ isRepo: false }), false)).toEqual([
      {
        id: "quick",
        label: "Initialize repository",
        primary: true,
        disabled: true,
        kind: "unavailable",
        hint: "Repository initialization is not available in the TUI yet.",
      },
    ]);
  });

  it("Given an open PR, then keyboard activation receives the exact PR URL", () => {
    expect(buildGitPanelActions(status({ pr: openPr as never }), false)[0]).toMatchObject({
      kind: "url",
      url: "https://example/pr/7",
      disabled: false,
    });
  });
});

describe("featureBranchUnavailableReason", () => {
  const reason = (
    action: Parameters<typeof featureBranchUnavailableReason>[0]["action"],
    changes: boolean,
  ) =>
    featureBranchUnavailableReason({ action, branchName: "main", hasWorkingTreeChanges: changes });

  it("lets an action that commits changes move them onto a feature branch", () => {
    expect(reason("commit_push", true)).toBeNull();
    expect(reason("commit_push_pr", true)).toBeNull();
  });

  it("refuses with nothing to commit", () => {
    expect(reason("commit_push", false)).toStartWith("There are no changes to commit");
    expect(reason("push", false)).toEndWith("continue on main.");
  });

  it("does not call a clean-tree merge nothing to commit", () => {
    const merging = (action: Parameters<typeof reason>[0]) =>
      featureBranchUnavailableReason({
        action,
        branchName: "main",
        hasWorkingTreeChanges: false,
        mergeInProgress: true,
      });
    expect(merging("commit_push")).toStartWith("This merge changed no files");
    expect(merging("push")).toStartWith("This action doesn't commit your changes");
  });

  it("refuses for an action that commits nothing", () => {
    expect(reason("push", true)).toStartWith("This action doesn't commit your changes");
    expect(reason("create_pr", true)).toStartWith("This action doesn't commit your changes");
  });
});

describe("a checkout whose host's plugin is off", () => {
  const labels = (over: Partial<VcsStatusResult>) =>
    buildGitPanelActions(status(over), false, false).map(({ label }) => label);

  it("commits, pushes and pulls, and offers no pull request", () => {
    const changed = { hasWorkingTreeChanges: true };
    for (const over of [{}, changed, { pr: openPr }, { aheadCount: 1 }, { aheadOfDefaultCount: 2 }])
      expect(labels(over as Partial<VcsStatusResult>).join()).not.toMatch(/PR/);
    expect(resolveGitQuickAction(status(changed), false, false)).toMatchObject({
      label: "Commit & push",
      action: "commit_push",
    });
    expect(resolveGitQuickAction(status({ aheadCount: 1 }), false, false)).toMatchObject({
      label: "Push",
    });
    expect(resolveGitQuickAction(status({ behindCount: 1 }), false, false).kind).toBe("run_pull");
  });
});
