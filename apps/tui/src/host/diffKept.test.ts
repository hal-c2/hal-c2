// The diff viewer over a trip to another thread or page, through the real host: what it was left
// with is there again, and it has the keys.
import { afterEach, describe, expect, it } from "bun:test";

import { shell, thread } from "../../features/support/fakeClient.ts";
import { hostMode, ready, scm, setDetail, settle } from "../../features/support/gitWorld.ts";
import type { World } from "../../features/support/world.ts";

const changed = (path: string, at = 1) =>
  [
    `diff --git a/${path} b/${path}`,
    `--- a/${path}`,
    `+++ b/${path}`,
    `@@ -${at} +${at} @@`,
    "-was",
    "+is",
    "",
  ].join("\n");

const worlds: World[] = [];
afterEach(async () => {
  for (const ctx of worlds.splice(0))
    for (const cleanup of ctx.cleanups.splice(0).toReversed()) await cleanup();
});

/** Two threads of one project; `t1` is open, with `diff` for its changes. */
async function open(diff: string) {
  const ctx: World = { tags: [], cleanups: [] };
  worlds.push(ctx);
  scm(ctx).diffs.set("all", diff);
  await ready(ctx);
  const [row] = shell().threads;
  ctx.fake!.emitShell(shell([row, { ...row, id: "t2", title: "Thread two" }] as never) as never);
  await settle(ctx);
  const act = async (action: string, payload?: unknown) => {
    ctx.host!.dispatch(action, payload);
    await settle(ctx);
  };
  return {
    act,
    /** Picks the thread in the sidebar; the MC sends it. */
    goTo: async (id: string) => {
      await act("thread.open", { key: `local:${id}` });
      setDetail(ctx, { ...thread(), id, worktreePath: "/workspace/shop" } as never);
      await settle(ctx);
    },
    mode: () => hostMode(ctx),
    diff: () =>
      ctx.host!.state.get("diff") as {
        open: boolean;
        view: string;
        files: Array<{ key: string; folded: boolean }>;
      },
    folded: () =>
      (ctx.host!.state.get("diff") as { files: Array<{ key: string; folded: boolean }> }).files
        .filter((file) => file.folded)
        .map((file) => file.key),
  };
}

describe("a thread's diff, left for another thread and come back to", () => {
  it("has the files folded that were, and the other thread's has its own", async () => {
    const view = await open(changed("a.ts") + changed("b.ts"));
    await view.act("diff.open", {});
    await view.act("diff.toggleFile", { key: "b.ts" });
    await view.goTo("t2");
    await view.act("diff.open", {});
    expect(view.folded()).toEqual([]);
    await view.act("diff.toggleFile", { key: "a.ts" });

    await view.goTo("t1");
    expect(view.diff().open).toBe(true);
    expect(view.folded()).toEqual(["b.ts"]);
    await view.goTo("t2");
    expect(view.folded()).toEqual(["a.ts"]);
  });

  it("is shown the way it was, whatever another thread's was switched to", async () => {
    const view = await open(changed("a.ts"));
    await view.act("diff.open", {});
    const before = view.diff().view;
    await view.goTo("t2");
    await view.act("diff.open", {});
    await view.act("diff.toggleView");
    expect(view.diff().view).not.toBe(before);
    await view.goTo("t1");
    expect(view.diff().view).toBe(before);
  });
});

it("a file opened by name is unfolded, both sections of it, and one named like the second is not", async () => {
  // Two sections of `a.ts` beside a file really called `a.ts#2`: the second goes by `a.ts#3`.
  const view = await open(changed("a.ts") + changed("a.ts", 9) + changed("a.ts#2"));
  await view.act("diff.open", {});
  const keys = ["a.ts", "a.ts#3", "a.ts#2"];
  expect(view.diff().files.map((file) => file.key)).toEqual(keys);
  for (const key of keys) await view.act("diff.toggleFile", { key });
  expect(view.folded()).toEqual(keys);
  await view.act("diff.open", { path: "a.ts" });
  expect(view.folded()).toEqual([]);
  await view.act("diff.open", {});
  expect(view.folded()).toEqual(["a.ts#2"]);
});

describe("picking the open thread in the sidebar", () => {
  it("leaves the keys with its diff, also from a settings page over it", async () => {
    const view = await open(changed("a.ts"));
    await view.act("diff.open", {});
    await view.act("section.open", { id: "diagnostics" });
    expect(view.diff().open).toBe(false);
    await view.act("thread.open", { key: "local:t1" });
    expect(view.diff().open).toBe(true);
    expect(view.mode()).toBe("diff");
    // Another thread has no diff open, so the prompt has them there.
    await view.goTo("t2");
    expect(view.diff().open).toBe(false);
    expect(view.mode()).toBe("compose");
  });
});
