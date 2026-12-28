import { describe, expect, it } from "bun:test";

import {
  resolveInitialBranch,
  resolveNewThreadBranchSelection,
  resolveNewThreadContext,
  validateNewThread,
} from "./newThread.logic.ts";

const projects = [{ id: "project-one" }, { id: "project-two" }] as never;
const refs = [
  {
    name: "feature/tui",
    current: true,
    isDefault: false,
    worktreePath: null,
  },
  { name: "main", current: false, isDefault: true, worktreePath: null },
] as never;

describe("new-thread parity with the web UI", () => {
  it("Given a selected thread, when opening a new thread, then its project and workspace are inherited", () => {
    expect(
      resolveNewThreadContext({
        projects,
        thread: {
          projectId: "project-two",
          branch: "feature/tui",
          worktreePath: "/tmp/hal-c2-feature-tui",
        } as never,
        defaultEnvironmentMode: "local",
      }),
    ).toEqual({
      projectIndex: 1,
      workspaceMode: "current",
      branch: "feature/tui",
      worktreePath: "/tmp/hal-c2-feature-tui",
    });
  });

  it("Given a thread in the project checkout and worktree is the default, then a new worktree is based on its branch", () => {
    expect(
      resolveNewThreadContext({
        projects,
        thread: { projectId: "project-one", branch: "main", worktreePath: null } as never,
        defaultEnvironmentMode: "worktree",
      }),
    ).toEqual({
      projectIndex: 0,
      workspaceMode: "new-worktree",
      branch: "main",
      worktreePath: null,
    });
  });

  it("Given no selected thread and worktree is the server default, then a new worktree is preselected", () => {
    expect(
      resolveNewThreadContext({
        projects,
        thread: null,
        defaultEnvironmentMode: "worktree",
      }).workspaceMode,
    ).toBe("new-worktree");
  });

  it("Given a project header is selected, when opening a new thread, then that project is used", () => {
    expect(
      resolveNewThreadContext({
        projects,
        selectedProjectId: "project-two",
        thread: null,
        defaultEnvironmentMode: "local",
      }),
    ).toEqual({
      projectIndex: 1,
      workspaceMode: "current",
      branch: null,
      worktreePath: null,
    });
  });

  it("Given refs are loaded, then the current branch is selected for a new-worktree draft", () => {
    expect(resolveInitialBranch(refs, null)).toBe("feature/tui");
  });

  it("Given new worktrees start from origin, then the default branch is the base", () => {
    expect(resolveInitialBranch(refs, null, true)).toBe("main");
  });

  it("Given the default branch is only on origin, then its own name is the base from origin", () => {
    const remoteOnly = [
      { name: "feature/tui", current: true, isDefault: false, worktreePath: null },
      {
        name: "origin/main",
        current: false,
        isDefault: true,
        isRemote: true,
        remoteName: "origin",
        worktreePath: null,
      },
    ] as never;
    expect(resolveInitialBranch(remoteOnly, null, true)).toBe("main");
  });

  it("Given a new-worktree draft, when another ref is selected, then it becomes the base without switching a checkout", () => {
    expect(
      resolveNewThreadBranchSelection({
        workspaceMode: "new-worktree",
        projectCwd: "/repo",
        currentWorktreePath: "/repo/.hal-c2/worktrees/current",
        ref: {
          name: "origin/feature/base",
          current: false,
          isDefault: false,
          isRemote: true,
          worktreePath: null,
        } as never,
      }),
    ).toEqual({
      kind: "select-base",
      branch: "origin/feature/base",
      worktreePath: null,
    });
  });

  it("Given a branch already has a worktree, when it is selected for the current workspace, then that worktree is reused", () => {
    expect(
      resolveNewThreadBranchSelection({
        workspaceMode: "current",
        projectCwd: "/repo",
        currentWorktreePath: null,
        ref: {
          name: "feature/existing",
          current: false,
          isDefault: false,
          worktreePath: "/repo/.hal-c2/worktrees/existing",
        } as never,
      }),
    ).toEqual({
      kind: "reuse-worktree",
      branch: "feature/existing",
      worktreePath: "/repo/.hal-c2/worktrees/existing",
    });
  });

  it("Given a project in a folder of its repository, when the branch its checkout is on is selected, then it stays in the folder", () => {
    const pick = (projectCwd: string, worktreePath: string) =>
      resolveNewThreadBranchSelection({
        workspaceMode: "current",
        projectCwd,
        currentWorktreePath: null,
        ref: { name: "main", current: true, isDefault: true, worktreePath } as never,
      });
    expect(pick("/repo/packages/app", "/repo")).toMatchObject({ worktreePath: null });
    expect(pick("C:\\repo\\packages\\app", "C:\\repo")).toMatchObject({ worktreePath: null });
  });

  it("Given a project in a worktree inside its repository, when the branch of the checkout around it is selected, then the thread goes there", () => {
    const pick = (current: boolean, worktreePath: string) =>
      resolveNewThreadBranchSelection({
        workspaceMode: "current",
        projectCwd: "/repo/.claude/worktrees/x",
        currentWorktreePath: null,
        ref: { name: "main", current, isDefault: true, worktreePath } as never,
      });
    expect(pick(false, "/repo")).toMatchObject({ worktreePath: "/repo" });
    expect(pick(true, "/repo/.claude/worktrees/x")).toMatchObject({ worktreePath: null });
  });

  it("Given an unchecked-out branch, when it is selected for the current workspace, then the active checkout is switched", () => {
    expect(
      resolveNewThreadBranchSelection({
        workspaceMode: "current",
        projectCwd: "/repo",
        currentWorktreePath: "/repo/.hal-c2/worktrees/current",
        ref: {
          name: "origin/feature/next",
          current: false,
          isDefault: false,
          isRemote: true,
          worktreePath: null,
        } as never,
      }),
    ).toEqual({
      kind: "switch-checkout",
      branch: "feature/next",
      checkoutCwd: "/repo/.hal-c2/worktrees/current",
      worktreePath: "/repo/.hal-c2/worktrees/current",
    });
  });

  it("Given New worktree has no base branch, when validating, then creation is blocked", () => {
    expect(
      validateNewThread({
        hasProject: true,
        message: "Implement it",
        hasModelSelection: true,
        workspaceMode: "new-worktree",
        branch: null,
      }),
    ).toBe("missing-base-branch");
  });

  it("Given an empty task, when validating, then the local draft remains invalid", () => {
    expect(
      validateNewThread({
        hasProject: true,
        message: "  ",
        hasModelSelection: true,
        workspaceMode: "current",
        branch: "main",
      }),
    ).toBe("missing-message");
  });

  it("Given a task of only images, when validating, then creation is allowed", () => {
    expect(
      validateNewThread({
        hasProject: true,
        message: "",
        hasAttachments: true,
        hasModelSelection: true,
        workspaceMode: "current",
        branch: "main",
      }),
    ).toBeNull();
  });
});
