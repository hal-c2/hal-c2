import { afterEach, describe, expect, it } from "bun:test";

import { shell } from "../../features/support/fakeClient.ts";
import {
  changes,
  gitState,
  runFromPanel,
  setCheckout,
  settle,
  vcsStatus,
} from "../../features/support/gitWorld.ts";
import { pressKey, typeText, type World } from "../../features/support/world.ts";

const LONG = "apps/server-ex/lib/hal_c2/orchestration/very_long_module_name.ex";

const worlds: World[] = [];
afterEach(async () => {
  for (const world of worlds.splice(0)) for (const cleanup of world.cleanups) await cleanup();
});

/** A terminal of this size on a checkout with these changed files. */
function open(paths: ReadonlyArray<string>, columns = 80, rows = 24): World {
  const ctx = { columns, rows, cleanups: [], tags: [] } as unknown as World;
  worlds.push(ctx);
  setCheckout(ctx, vcsStatus(changes(...paths)));
  return ctx;
}

function twoThreads() {
  const [first] = shell().threads;
  return shell([
    first!,
    { ...first!, id: "t2", title: "Thread two", updatedAt: "2026-07-12T00:00:00.000Z" },
  ] as never);
}

async function openFiles(ctx: World): Promise<string> {
  await pressKey(ctx, "Ctrl+F");
  return settle(ctx);
}

/** Leave the first file out and go back to the message prompt. */
async function leaveFirstOut(ctx: World): Promise<void> {
  await openFiles(ctx);
  await pressKey(ctx, "Enter");
  await pressKey(ctx, "Esc");
  await settle(ctx);
}

describe("choosing the files of a commit", () => {
  for (const columns of [80, 40]) {
    it(`lists the files over the source-control panel at ${columns}x24`, async () => {
      const paths = Array.from({ length: 30 }, (_, i) => `src/file${i}.ts`);
      const ctx = open(paths, columns);
      await runFromPanel(ctx, "Commit");
      let screen = await openFiles(ctx);
      expect(screen).toContain("Commit 30 of 30 files");
      expect(screen).toContain("▸ [x] src/file0.ts");
      for (let i = 0; i < 25; i += 1) await pressKey(ctx, "Down");
      screen = await settle(ctx);
      expect(screen).toContain("▸ [x] src/file25.ts");
    });
  }

  it("draws a repository's file names without their control characters", async () => {
    const ctx = open(["evil\u001b[31m\u0007\nna\u0085me.ts", LONG], 40);
    await runFromPanel(ctx, "Commit");
    const screen = await openFiles(ctx);
    expect(screen).toContain("[x] evilname.ts");
    // A long path keeps both ends, the file's own name among them.
    expect(screen).toContain("name.ex");
    const labels = (ctx.host!.state.get("select") as { options: Array<{ label: string }> }).options;
    // eslint-disable-next-line no-control-regex
    expect(labels.every((row) => !/[\u0000-\u001f\u007f-\u009f]/.test(row.label))).toBe(true);
  });

  for (const action of ["commit_push", "commit_push_pr"] as const) {
    it(`sends the chosen paths with ${action} started outside the panel`, async () => {
      const ctx = open(["src/cart.ts", "src/tax.ts"]);
      await runFromPanel(ctx, "Commit");
      await pressKey(ctx, "Esc");
      // As the palette and the menu start it.
      ctx.host!.dispatch("git.run", { action, label: action });
      await settle(ctx);
      await leaveFirstOut(ctx);
      await typeText(ctx, "Tax");
      await pressKey(ctx, "Enter");
      await settle(ctx);
      expect(ctx.fake!.gitCalls).toMatchObject([{ action, filePaths: ["src/tax.ts"] }]);
    });
  }

  it("sends the chosen paths when the writer model writes the message", async () => {
    const ctx = open(["src/cart.ts", "src/tax.ts"]);
    await runFromPanel(ctx, "Commit");
    await leaveFirstOut(ctx);
    await pressKey(ctx, "Tab");
    await settle(ctx);
    expect(ctx.fake!.gitCalls).toMatchObject([{ filePaths: ["src/tax.ts"] }]);
  });

  for (const [phase, kept] of [
    ["commit", "Add tax"],
    // The commit was made, and only the push was refused.
    ["push", ""],
  ] as const) {
    it(`starts the next prompt with "${kept}" after a failed ${phase}`, async () => {
      const ctx = open(["src/cart.ts"]);
      ctx.fake!.override("runGitStackedAction", async (input, onProgress) => {
        const base = { actionId: "a1", cwd: input.cwd, action: input.action };
        onProgress?.({ ...base, kind: "phase_started", phase, label: phase } as never);
        throw new Error("refused");
      });
      await runFromPanel(ctx, "Commit, push & PR");
      await typeText(ctx, "Add tax");
      await pressKey(ctx, "Enter");
      await settle(ctx);
      await runFromPanel(ctx, "Commit, push & PR");
      expect(gitState(ctx).commitPrompt?.message).toBe(kept);
    });
  }

  it("keeps the keys that commit and choose files at 40 columns", async () => {
    const ctx = open(["src/cart.ts", "src/tax.ts"], 40);
    await runFromPanel(ctx, "Commit");
    await settle(ctx);
    expect(gitState(ctx).commitPrompt?.hint).toBe("Enter commit · ^F files: 2 of 2");
  });

  /** Leave the first of `before` out, then commit once the changes are `after`. */
  async function commitAfter(
    before: ReadonlyArray<string>,
    after: ReturnType<typeof changes>,
    toggled?: number,
  ): Promise<World> {
    const ctx = open(before);
    await runFromPanel(ctx, "Commit");
    await leaveFirstOut(ctx);
    setCheckout(ctx, vcsStatus(after));
    await settle(ctx);
    if (toggled !== undefined) {
      await openFiles(ctx);
      for (let i = 0; i < toggled; i += 1) await pressKey(ctx, "Down");
      await pressKey(ctx, "Enter");
      await pressKey(ctx, "Esc");
      await settle(ctx);
    }
    await typeText(ctx, "Tax");
    await pressKey(ctx, "Enter");
    await settle(ctx);
    return ctx;
  }

  // The MC lists a folder of untracked files as `new/` when they are too many to list.
  it("keeps a file out when its folder is listed as one row", async () => {
    const ctx = await commitAfter(["new/key.pem", "src/tax.ts"], changes("new/", "src/tax.ts"));
    expect(ctx.fake!.gitCalls).toMatchObject([{ filePaths: ["src/tax.ts"] }]);
  });

  it("keeps a folder's files out when they are listed one by one", async () => {
    const after = changes("new/a.ts", "new/key.pem", "src/tax.ts");
    const ctx = await commitAfter(["new/", "src/tax.ts"], after);
    expect(ctx.fake!.gitCalls).toMatchObject([{ filePaths: ["src/tax.ts"] }]);
  });

  it("puts one file of a folder that was left out back", async () => {
    const after = changes("new/a.ts", "new/key.pem", "src/tax.ts");
    const ctx = await commitAfter(["new/", "src/tax.ts"], after, 0);
    expect(ctx.fake!.gitCalls).toMatchObject([{ filePaths: ["new/a.ts", "src/tax.ts"] }]);
  });

  it("puts a folder back with the file that was left out of it", async () => {
    const after = changes("new/", "src/tax.ts");
    const ctx = await commitAfter(["new/key.pem", "src/tax.ts"], after, 0);
    expect(ctx.fake!.gitCalls).toHaveLength(1);
    expect(ctx.fake!.gitCalls[0]).not.toHaveProperty("filePaths");
  });

  it("keeps a file out when it is renamed", async () => {
    const after = changes("src/basket.ts", "src/tax.ts");
    Object.assign(after.workingTree!.files[0]!, { previousPath: "src/cart.ts" });
    const ctx = await commitAfter(["src/cart.ts", "src/tax.ts"], after);
    expect(ctx.fake!.gitCalls).toMatchObject([{ filePaths: ["src/tax.ts"] }]);
  });

  // It could change again before the MC stages the files.
  it("names the files when the one left out is no longer changed", async () => {
    const ctx = await commitAfter(["src/cart.ts", "src/tax.ts"], changes("src/tax.ts"));
    expect(ctx.fake!.gitCalls).toMatchObject([{ filePaths: ["src/tax.ts"] }]);
  });

  it("closes the list with the prompt when the thread is switched under it", async () => {
    const ctx = open(["src/cart.ts", "src/tax.ts"]);
    await runFromPanel(ctx, "Commit");
    await openFiles(ctx);
    ctx.fake!.emitShell(twoThreads());
    await settle(ctx);
    ctx.host!.dispatch("thread.next", {});
    await settle(ctx);
    expect((ctx.host!.state.get("select") as { open: boolean }).open).toBe(false);
    expect(gitState(ctx).commitPrompt).toBeNull();
    expect(ctx.host!.state.get("mode")).not.toBe("commit");
  });
});
