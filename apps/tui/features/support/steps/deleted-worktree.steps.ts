// threads/sidebar-list.feature on the terminal client: a thread whose worktree folder is gone.
// The MC watches the folder and says what became of it (apps/server-ex/test/steps/threads/
// missing_worktree_steps.exs); the fake says the same, folder by folder.
import { expect } from "bun:test";
import type { VcsStatusResult } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import { addThread, change, flush, ui, type EnvThread } from "../environment.ts";
import { vcsStatus } from "../gitWorld.ts";
import { listedRow } from "../threadUi.ts";
import { plain } from "../threadWorld.ts";
import { snapshot, type World } from "../world.ts";

interface CheckoutWorld extends World {
  checkouts?: Checkouts;
}

/** What the MC says of each folder, and who watches it. */
class Checkouts {
  readonly status = new Map<string, VcsStatusResult>();
  readonly watching = new Map<string, Set<(status: VcsStatusResult) => void>>();

  subscribe(cwd: string, onStatus: (status: VcsStatusResult) => void) {
    const watchers = this.watching.get(cwd) ?? new Set();
    this.watching.set(cwd, watchers.add(onStatus));
    const now = this.status.get(cwd);
    if (now) onStatus(now);
    return () => {
      watchers.delete(onStatus);
    };
  }

  tell(cwd: string, status: Partial<VcsStatusResult>) {
    this.status.set(cwd, vcsStatus(status));
    for (const watcher of this.watching.get(cwd) ?? []) watcher(this.status.get(cwd)!);
  }
}

/** A thread in a worktree of its own, which nothing is wrong with so far. */
async function worktreeThread(ctx: CheckoutWorld, title: string, branch: string) {
  const worktreePath = `/work/shop/.worktrees/${branch}`;
  ctx.checkouts!.tell(worktreePath, { refName: branch });
  change(ctx, () => void addThread(ctx, title, { branch, worktreePath } as Partial<EnvThread>));
  await flush(ctx);
  expect(await cardOf(ctx, title)).toBe(`shop · ⎇ ${branch}`);
  expect(await snapshot(ctx)).toContain(`shop · ⎇ ${branch}`);
  return worktreePath;
}

/** The line under the title of a thread's card. */
async function cardOf(ctx: World, title: string) {
  await flush(ctx);
  return plain(listedRow(ctx, title)!.lines[1]!).trim();
}

step(
  "a thread points at a worktree folder that has been deleted from disk",
  async (ctx: CheckoutWorld) => {
    await ui(ctx);
    const checkouts = (ctx.checkouts = new Checkouts());
    ctx.fake!.override("subscribeVcsStatus", (cwd, onStatus) => checkouts.subscribe(cwd, onStatus));
    await worktreeThread(ctx, "Stale work", "old-cart");
  },
);

step("the sidebar refreshes the thread's branch status", async (ctx: CheckoutWorld) => {
  ctx.checkouts!.tell("/work/shop/.worktrees/old-cart", { isRepo: false, refName: null });
  await flush(ctx);
});

step(
  "the sidebar row hides the stale branch name and worktree icon",
  async (ctx: CheckoutWorld) => {
    expect(await cardOf(ctx, "Stale work")).toBe("shop");
    const screen = await snapshot(ctx);
    expect(screen).toContain("Stale work");
    expect(screen).not.toContain("old-cart");
    expect(screen).not.toContain("⎇");
  },
);

step(
  "a thread in an existing repository on a detached HEAD keeps its repository indicator",
  async (ctx: CheckoutWorld) => {
    const path = await worktreeThread(ctx, "Detached work", "tax");
    ctx.checkouts!.tell(path, { refName: null });
    expect(await cardOf(ctx, "Detached work")).toBe("shop · ⎇ detached");
    expect(await snapshot(ctx)).toContain("shop · ⎇ detached");
    // The other one's row did not come back with it.
    expect(await cardOf(ctx, "Stale work")).toBe("shop");
  },
);
