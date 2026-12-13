// composer/model-and-mode.feature: the terminal client's new-thread draft meets a plain folder.
import { DEFAULT_SERVER_SETTINGS } from "@hal-c2/contracts";
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { findObject, settle, snapshot, type World } from "../world.ts";
import { shownText } from "../threadWorld.ts";
import { newThread, restartClient, select, type ControlsWorld } from "./controls.steps.ts";

interface FolderWorld extends ControlsWorld {
  plainFolder?: boolean;
}

// The MC answers a refs request for a folder that is no repository with `isRepo: false`.
step("the project is a plain folder with no Git repository", (ctx: FolderWorld) => {
  ctx.plainFolder = true;
});

// The last thread's way, or a saved draft's, comes back as the server's default for new threads.
step(
  "the last thread was started in a new worktree, or a saved draft asked for one",
  async (ctx: FolderWorld) => {
    expect(ctx.plainFolder).toBe(true);
    await restartClient(ctx, {
      getServerConfig: async () =>
        ({
          settings: { ...DEFAULT_SERVER_SETTINGS, defaultThreadEnvMode: "worktree" },
        }) as never,
      listRefs: async () =>
        ({
          refs: [],
          isRepo: false,
          hasPrimaryRemote: false,
          nextCursor: null,
          totalCount: 0,
        }) as never,
    });
  },
);

step("the thread works in the project's folder", async (ctx: World) => {
  await settle(ctx);
  expect(newThread(ctx)).toMatchObject({
    plainFolder: true,
    workspaceMode: "current",
    worktreePath: null,
    branch: null,
  });
  const rows = await snapshot(ctx);
  expect(rows).toContain("Project folder");
  expect(shownText(findObject(ctx, "composerWorkspace").get("text"))).toBe("Project folder");
});

step("no branch or worktree can be chosen", async (ctx: World) => {
  for (const action of ["composer.workspacePicker.toggle", "composer.branchPicker.toggle"]) {
    ctx.host!.dispatch(action);
    await settle(ctx);
    expect(select(ctx).open).toBe(false);
  }
  ctx.host!.dispatch("newThread.workspaceMode", { mode: "new-worktree" });
  await settle(ctx);
  expect(newThread(ctx)).toMatchObject({ workspaceMode: "current" });
});
