// Steps for choosing which files go into a commit
// (source-control/commit-and-generated-messages.feature): the commit prompt's
// ^F opens the changed files in the picker, and Enter takes one out or puts it back.
import { expect } from "bun:test";

import type { TuiSelectState } from "../../../src/host/composerState.ts";
import { step } from "../../steps.ts";
import {
  changes,
  gitState,
  hostMode,
  runFromPanel,
  scm,
  serverResult,
  setCheckout,
  settle,
  statusText,
  vcsStatus,
} from "../gitWorld.ts";
import { findObject, pressKey, typeText, type World } from "../world.ts";
import { shell } from "../fakeClient.ts";

type CommitWorld = World & { indexLocked?: boolean };

const MESSAGE = "Add tax to the cart";
const RESET_ERROR =
  "git reset failed: fatal: Unable to create '/workspace/shop/.git/index.lock': Permission denied";

const select = (ctx: World) => ctx.host!.state.get("select") as TuiSelectState;
const changedPaths = (ctx: World) => scm(ctx).status!.workingTree.files.map((file) => file.path);

async function startCommit(ctx: World, message: string): Promise<void> {
  await runFromPanel(ctx, "Commit");
  expect(hostMode(ctx)).toBe("commit");
  await typeText(ctx, message);
}

async function openFiles(ctx: World): Promise<string> {
  await pressKey(ctx, "Ctrl+F");
  const screen = await settle(ctx);
  expect(select(ctx).open).toBe(true);
  return screen;
}

/** Take the file out, or put it back, and return the frame with the picker still open. */
async function toggle(ctx: World, path: string): Promise<string> {
  const row = select(ctx).options.findIndex((option) => option.label.includes(` ${path}  +`));
  expect(row).toBeGreaterThanOrEqual(0);
  while (select(ctx).index !== row) await pressKey(ctx, "Down");
  await pressKey(ctx, "Enter");
  const screen = await settle(ctx);
  expect(select(ctx).index).toBe(row);
  return screen;
}

/** Back to the message prompt, which says how many files will be committed. */
async function closeFiles(ctx: World, chosen: number): Promise<void> {
  await pressKey(ctx, "Esc");
  const screen = await settle(ctx);
  expect(select(ctx).open).toBe(false);
  expect(hostMode(ctx)).toBe("commit");
  expect(screen).toContain(`^F files: ${chosen} of ${changedPaths(ctx).length}`);
}

async function leaveOut(ctx: World, path: string): Promise<void> {
  const total = changedPaths(ctx).length;
  await openFiles(ctx);
  const screen = await toggle(ctx, path);
  expect(screen).toContain(`[ ] ${path}`);
  expect(screen).toContain(`Commit ${total - 1} of ${total} files`);
  await closeFiles(ctx, total - 1);
}

async function submit(ctx: World): Promise<void> {
  await pressKey(ctx, "Enter");
  await settle(ctx);
}

step("the index of {string} cannot be rewritten", (ctx: CommitWorld) => {
  ctx.indexLocked = true;
  ctx.fake!.setGitOutcome({ kind: "fail", message: RESET_ERROR });
});

step(
  "the user leaves {string} out of the commit and commits",
  async (ctx: CommitWorld, path: string) => {
    if (!ctx.indexLocked) {
      ctx.fake!.setGitOutcome({
        kind: "succeed",
        result: serverResult("commit", { subject: MESSAGE }),
      });
    }
    await startCommit(ctx, MESSAGE);
    await leaveOut(ctx, path);
    await submit(ctx);
    // What the MC reports next: the paths it was given are committed, the rest stay changed.
    const call = ctx.fake!.gitCalls[0];
    if (!ctx.indexLocked && call?.method === "runGitStackedAction") {
      const committed = call.filePaths ?? changedPaths(ctx);
      const left = changedPaths(ctx).filter((file) => !committed.includes(file));
      setCheckout(ctx, vcsStatus(changes(...left)));
      await settle(ctx);
    }
  },
);

step("the commit holds only {string}", async (ctx: World, path: string) => {
  await settle(ctx);
  expect(ctx.fake!.gitCalls).toEqual([
    {
      method: "runGitStackedAction",
      cwd: "/workspace/shop",
      action: "commit",
      commitMessage: MESSAGE,
      filePaths: [path],
    },
  ]);
});

step("{string} is still changed in the working tree", async (ctx: World, path: string) => {
  const screen = await settle(ctx);
  expect(changedPaths(ctx)).toEqual([path]);
  expect(gitState(ctx).changesLine).toBe("1 file · +3 -1");
  expect(screen).toContain("1 file · +3 -1");
});

step("the commit fails with the error of resetting the index", async (ctx: World) => {
  const screen = await settle(ctx);
  expect(gitState(ctx).failed).toBe(true);
  expect(statusText(ctx)).toContain("git reset failed");
  expect(screen).toContain("git reset failed");
});

// The TUI has no index of its own: what it can leave staged it leaves by asking for
// nothing more after the refusal, with the file still among the changes.
step("{string} is still staged", async (ctx: World, path: string) => {
  const screen = await settle(ctx);
  expect(ctx.fake!.gitCalls).toHaveLength(1);
  expect(changedPaths(ctx)).toContain(path);
  expect(screen).toContain("2 files · +6 -2");
});

step(
  "the user leaves {string} out of the commit and puts it back",
  async (ctx: World, path: string) => {
    await startCommit(ctx, MESSAGE);
    await leaveOut(ctx, path);
    await openFiles(ctx);
    const screen = await toggle(ctx, path);
    expect(screen).toContain(`[x] ${path}`);
    expect(screen).toContain("Commit 2 of 2 files");
    await closeFiles(ctx, 2);
  },
);

step("the user finishes the commit", submit);

step("the user leaves every file out of the commit", async (ctx: World) => {
  await startCommit(ctx, MESSAGE);
  await openFiles(ctx);
  for (const path of changedPaths(ctx)) await toggle(ctx, path);
  await closeFiles(ctx, 0);
});

// Both ways out of the prompt that commit: the written message, and Tab's generated one.
step("the user asks to commit anyway", async (ctx: World) => {
  await submit(ctx);
  expect(ctx.fake!.gitCalls).toEqual([]);
  ctx.host!.dispatch("status.dismiss", {});
  await pressKey(ctx, "Tab");
  await settle(ctx);
});

step("the user is told every file is left out", async (ctx: World) => {
  const screen = await settle(ctx);
  const told = "Every file is left out.";
  expect(statusText(ctx)).toBe(told);
  expect(screen).toContain(told);
  expect(hostMode(ctx)).toBe("commit");
});

/** Leave the first prompt behind, the way the example says. */
const MOVES: Record<string, (ctx: World) => Promise<void>> = {
  "cancels it": async (ctx) => {
    await pressKey(ctx, "Esc");
    await settle(ctx);
  },
  "commits it": async (ctx) => {
    await submit(ctx);
    expect(ctx.fake!.gitCalls).toMatchObject([{ filePaths: ["src/cart.ts"] }]);
  },
  "switches to another thread and back": async (ctx) => {
    const [first] = shell().threads;
    ctx.fake!.emitShell(
      shell([
        first!,
        { ...first!, id: "t2", title: "Thread two", updatedAt: "2026-07-12T00:00:00.000Z" },
      ] as never),
    );
    await settle(ctx);
    ctx.host!.dispatch("thread.next", {});
    await settle(ctx);
    expect(gitState(ctx).commitPrompt).toBeNull();
    expect(hostMode(ctx)).not.toBe("commit");
    ctx.host!.dispatch("thread.previous", {});
    await settle(ctx);
    expect(gitState(ctx).commitPrompt).toBeNull();
    expect(ctx.fake!.gitCalls).toEqual([]);
  },
};

step(
  /^the user leaves "([^"]*)" out of a commit and then (cancels it|commits it|switches to another thread and back)$/,
  async (ctx: World, path: string, move: string) => {
    await startCommit(ctx, MESSAGE);
    await leaveOut(ctx, path);
    await MOVES[move]!(ctx);
  },
);

step("the next commit holds every changed file", async (ctx: World) => {
  const before = ctx.fake!.gitCalls.length;
  await startCommit(ctx, "Next");
  const screen = await settle(ctx);
  expect(screen).toContain("^F files: 2 of 2");
  await submit(ctx);
  expect(ctx.fake!.gitCalls.slice(before)).toEqual([
    {
      method: "runGitStackedAction",
      cwd: "/workspace/shop",
      action: "commit",
      commitMessage: "Next",
    },
  ]);
});

step(
  "the user leaves {string} out of the commit and {string} changes",
  async (ctx: World, out: string, arrived: string) => {
    await startCommit(ctx, MESSAGE);
    await leaveOut(ctx, out);
    await openFiles(ctx);
    setCheckout(ctx, vcsStatus(changes("src/cart.ts", "src/tax.ts", arrived)));
    const screen = await settle(ctx);
    expect(screen).toContain(`[x] ${arrived}`);
    expect(screen).toContain(`[ ] ${out}`);
    expect(screen).toContain("Commit 2 of 3 files");
    await closeFiles(ctx, 2);
  },
);

step(
  "the user leaves {string} out of the commit and {string} is listed as one row",
  async (ctx: World, out: string, folder: string) => {
    setCheckout(ctx, vcsStatus(changes(out, "src/cart.ts", "src/tax.ts")));
    await startCommit(ctx, MESSAGE);
    await leaveOut(ctx, out);
    setCheckout(ctx, vcsStatus(changes(folder, "src/cart.ts", "src/tax.ts")));
    const screen = await openFiles(ctx);
    expect(screen).toContain(`[ ] ${folder}`);
    await closeFiles(ctx, 2);
  },
);

step(
  "the commit holds {string} and {string}",
  async (ctx: World, first: string, second: string) => {
    await settle(ctx);
    expect(ctx.fake!.gitCalls).toMatchObject([{ filePaths: [first, second] }]);
  },
);

// --- a commit a hook rejects ---

step("a hook rejects the user's commit", async (ctx: World) => {
  setCheckout(ctx, vcsStatus(changes("src/cart.ts")));
  ctx.fake!.setGitOutcome({ kind: "fail", message: "pre-commit hook: lint failed" });
  await startCommit(ctx, MESSAGE);
  await submit(ctx);
  expect(gitState(ctx).failed).toBe(true);
  expect(statusText(ctx)).toContain("lint failed");
});

step("the user tries to commit again", async (ctx: World) => {
  await runFromPanel(ctx, "Commit");
  expect(hostMode(ctx)).toBe("commit");
});

step("the message they wrote is still available", async (ctx: World) => {
  expect(findObject(ctx, "commitMessage").get("text")).toBe(MESSAGE);
  expect(await settle(ctx)).toContain(MESSAGE);
  // It is the commit's again as it stands, and a commit that lands forgets it.
  ctx.fake!.setGitOutcome({
    kind: "succeed",
    result: serverResult("commit", { subject: MESSAGE }),
  });
  await submit(ctx);
  expect(ctx.fake!.gitCalls.map((call) => "commitMessage" in call && call.commitMessage)).toEqual([
    MESSAGE,
    MESSAGE,
  ]);
  await runFromPanel(ctx, "Commit");
  expect(findObject(ctx, "commitMessage").get("text")).toBe("");
});
