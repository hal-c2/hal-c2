// Steps for source-control/review-diffs.feature: the parts of a diff the viewer shows as they
// are, folds one by one, and comes back to.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { objectRows } from "../design.ts";
import { hostMode, ready, scm, settle } from "../gitWorld.ts";
import { chooseCommand } from "../threadUi.ts";
import { goTo, openThreads } from "../twoThreads.ts";
import { clickObject, pressKey, type World } from "../world.ts";
import { command, pick } from "./slice-repository.steps.ts";

interface DiffState {
  open: boolean;
  scopeLabel: string;
  status: string;
  files: Array<{ key: string; path: string; folded: boolean; body: string }>;
}
const diffState = (ctx: World) => ctx.host!.state.get("diff") as DiffState;

const reviewWorkingTree = async (ctx: World) => {
  await ready(ctx);
  await command(ctx, "Review uncommitted changes…");
  await pick(ctx, "Every change");
  expect(hostMode(ctx)).toBe("diff");
  return settle(ctx);
};

// --- one file, two sections -------------------------------------------------------------------

/** A file that became a link: git takes the file away in one section and adds the link in another. */
const BECAME_LINK = [
  "diff --git a/config.json b/config.json",
  "deleted file mode 100644",
  "index 1111111..0000000",
  "--- a/config.json",
  "+++ /dev/null",
  "@@ -1 +0,0 @@",
  '-{"shop": true}',
  "diff --git a/config.json b/config.json",
  "new file mode 120000",
  "index 0000000..2222222",
  "--- /dev/null",
  "+++ b/config.json",
  "@@ -0,0 +1 @@",
  "+shared/config.json",
  "\\ No newline at end of file",
  "",
].join("\n");

step("a diff contains two sections for the same file", async (ctx: World) => {
  scm(ctx);
  ctx.fake!.server.reviewDiffs.set("working-tree:all", BECAME_LINK);
  const screen = await reviewWorkingTree(ctx);
  expect(diffState(ctx).files.map((file) => file.path)).toEqual(["config.json", "config.json"]);
  expect(screen).toContain('{"shop": true}');
  expect(screen).toContain("shared/config.json");
});

step("the user folds the second section", async (ctx: World) => {
  // Tab goes to the next section, Enter folds the one it is on.
  await pressKey(ctx, "Tab");
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

step("the first section stays open and the second is folded", async (ctx: World) => {
  const expectFolded = async (second: boolean) => {
    const screen = await settle(ctx);
    expect(diffState(ctx).files.map((file) => file.folded)).toEqual([false, second]);
    expect(screen).toContain('{"shop": true}');
    expect(screen.includes("shared/config.json")).toBe(!second);
  };
  await expectFolded(true);
  // Its row unfolds it and folds it again, as the keys do.
  const [, second] = diffState(ctx).files;
  await clickObject(ctx, `diffFold-${second!.key}`);
  await expectFolded(false);
  await clickObject(ctx, `diffFold-${second!.key}`);
  await expectFolded(true);
});

// --- the end of the last hunk -----------------------------------------------------------------

step(
  "{string} holds {string}, {string}, {string} and an empty fourth line",
  (ctx: World, path: string, first: string, second: string, third: string) => {
    scm(ctx);
    // As git writes it: the empty line is a context row of one space, the patch's very last.
    ctx.fake!.server.reviewDiffs.set(
      "working-tree:all",
      [
        `diff --git a/${path} b/${path}`,
        "index 1111111..2222222 100644",
        `--- a/${path}`,
        `+++ b/${path}`,
        "@@ -1,4 +1,4 @@",
        `-${first}`,
        `+${first.toUpperCase()}`,
        ` ${second}`,
        ` ${third}`,
        " ",
        "",
      ].join("\n"),
    );
  },
);

step(
  "the user changes {string} to {string} and reviews the working tree",
  async (ctx: World, from: string, to: string) => {
    const held = ctx.fake!.server.reviewDiffs.get("working-tree:all") as string;
    expect(held).toContain(`-${from}\n+${to}\n`);
    await reviewWorkingTree(ctx);
  },
);

step(
  "the diff of {string} shows the empty fourth line as context",
  async (ctx: World, path: string) => {
    const rows = (await objectRows(ctx, `diffBody-${path}`)).map((row) => row.trim());
    // Its number and nothing else: no sign of a change, no text.
    expect(rows).toEqual(["1 - alpha", "1 + ALPHA", "2   beta", "3   gamma", "4"]);
  },
);

// --- a comparison kept per thread ---------------------------------------------------------------

const OTHER = {
  id: "t2",
  title: "Fix tax",
  branch: "fix/tax",
  worktreePath: "/workspace/shop-tax",
};
const searchThread = (title: string) => ({
  id: "t1",
  title,
  branch: "feature/search",
  worktreePath: "/workspace/shop",
});

const readsOf = (ctx: World) =>
  ctx.fake!.calls.filter((call) => call.method === "reviewDiff").map((call) => call.args[0]);

step(
  "the user chose Uncommitted in the diff panel of {string}",
  async (ctx: World, title: string) => {
    await openThreads(ctx, [searchThread(title), OTHER]);
    ctx.fake!.server.reviewDiffs.set("working-tree:all", BECAME_LINK);
    await reviewWorkingTree(ctx);
    expect(diffState(ctx)).toMatchObject({ open: true, scopeLabel: "uncommitted" });
    expect(readsOf(ctx)).toEqual(["/workspace/shop"]);
  },
);

step(
  "the user opens Settings and another thread, then goes back to {string}",
  async (ctx: World, title: string) => {
    await chooseCommand(ctx, "Open settings");
    expect(await settle(ctx)).not.toContain("shared/config.json");
    await pressKey(ctx, "Escape");
    // Back from Settings the diff is there, read again.
    expect(await settle(ctx)).toContain("shared/config.json");
    expect(hostMode(ctx)).toBe("diff");
    expect(readsOf(ctx)).toHaveLength(2);
    await goTo(ctx, OTHER);
    // The other thread compares nothing: the choice is this thread's own.
    expect(diffState(ctx).open).toBe(false);
    expect(await settle(ctx)).not.toContain("shared/config.json");
    await goTo(ctx, searchThread(title));
  },
);

step("the diff panel of {string} still compares Uncommitted", async (ctx: World, title: string) => {
  const screen = await settle(ctx);
  expect(diffState(ctx)).toMatchObject({
    open: true,
    status: "ready",
    scopeLabel: "uncommitted",
  });
  expect(screen).toContain("shared/config.json");
  // The files as they are now, of this thread's own checkout.
  expect(readsOf(ctx)).toEqual(Array(3).fill("/workspace/shop"));
  // Closed by the user it stays closed, over the same trip.
  ctx.host!.dispatch("diff.close");
  await goTo(ctx, OTHER);
  await goTo(ctx, searchThread(title));
  expect(diffState(ctx).open).toBe(false);
});
