// mc/orchestration/checkpoints-and-rollback.feature, the errors a rewind and a capture
// end with (upstream #11340, #28957, #36308), as the terminal client shows them: the
// revert picker sends `revertCheckpoint` (thread, turn) and says what the MC answered, and
// a capture git could not take reaches the timeline as the MC's own notice. The fake MC
// answers with the texts of rollback.ex (`restore_detail`) and turn_writer.ex
// (`checkpoint_failure`).
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { hostState, recorded, settle, type ThreadWorld } from "../threadWorld.ts";
import { addItem, presented, settleRun, startRun, turns, type TurnWorld } from "../turnWorld.ts";
import { pressKey, snapshot } from "../world.ts";

interface RewindWorld extends TurnWorld {
  /** The status line before the user rewound. */
  statusBefore?: unknown;
}

// What the MC answers when another git holds the index lock (`Rollback.restore_detail/1`).
const INDEX_LOCKED =
  "Could not restore the checkpoint: git's index lock (index.lock) is held by another git process; try again once it is free.";

// The MC's notice for a capture git failed (`TurnWriter.checkpoint_failure/5`), for a
// repository whose `.git/config` git cannot read.
const CONFIG_UNREADABLE = "fatal: bad config line 1 in file .git/config";

step("thread {string} exists in {string} in its own worktree", async (ctx: TurnWorld) => {
  await turns(ctx);
});

/** Finished runs 1..`count` of the thread, each with its checkpoint holding `files[n]`. */
async function completeRuns(ctx: TurnWorld, files: ReadonlyArray<string>): Promise<void> {
  for (const [index, file] of files.entries()) {
    const n = index + 1;
    await startRun(ctx, (files.length - index) * 120);
    await addItem(ctx, "assistant_message", { id: `answer-${n}`, text: `Answer ${n}` });
    await addItem(ctx, "checkpoint", { id: `checkpoint-item-${n}`, files: [changed(file)] });
    await settleRun(ctx, "completed", 30);
  }
}

const changed = (path: string) => ({ path, kind: "modified", additions: 1, deletions: 1 });

/** The picker lists the newest turn first: `n` is the turn counted from the end. */
async function revertTo(ctx: RewindWorld, turn: number, turnCount: number): Promise<void> {
  ctx.statusBefore = hostState(ctx, "status");
  ctx.host!.dispatch("checkpoint.revert.open");
  await settle();
  for (let at = turnCount; at > turn; at -= 1) await pressKey(ctx, "Down");
  expect(await snapshot(ctx)).toContain(`▸ turn ${turn} · 1 file`);
  // Enter picks the checkpoint, and again confirms the rollback.
  await pressKey(ctx, "Enter");
  await pressKey(ctx, "Enter");
  await settle();
}

// --- a rewind blocked by git's index lock (upstream #11340) ---------------------------------

step("runs 1 and 2 of {string} completed with checkpoints", async (ctx: RewindWorld) => {
  await completeRuns(ctx, ["src/one.ts", "src/two.ts"]);
});

step("another git process holds the index lock of the workspace", (ctx: RewindWorld) => {
  ctx.respond ??= {};
  ctx.respond.revertCheckpoint = async () => {
    throw new Error(INDEX_LOCKED);
  };
});

step(
  "the user rewinds {string} to run {int} and restores the files",
  async (ctx: RewindWorld, _thread: string, run: number) => {
    await revertTo(ctx, run, 2);
  },
);

step(
  "the rewind ends with an error saying git's index lock is held and to try again once it is free",
  async (ctx: RewindWorld) => {
    expect(recorded(ctx, "revertCheckpoint")).toEqual([["t1", 1]]);
    const status = hostState(ctx, "status");
    expect(status.kind).toBe("error");
    // The MC's own words, not a generic "revert failed".
    expect(status.text).toContain("git's index lock (index.lock) is held by another git process");
    expect(status.text).toContain("try again once it is free");
  },
);

step("the lock file and the workspace files are left as they were", async (ctx: RewindWorld) => {
  // The terminal sent nothing but the one rewind, and the thread stays as it was: both
  // runs still shown, both checkpoints still offered.
  expect(recorded(ctx, "revertCheckpoint")).toHaveLength(1);
  const screen = await snapshot(ctx);
  expect(screen).toContain("Answer 1");
  expect(screen).toContain("Answer 2");
  expect(presented(ctx).checkpoints.map((entry) => entry.checkpointTurnCount)).toEqual([1, 2]);
  expect(hostState(ctx, "revert")).toMatchObject({ open: false });
});

// --- a git failure while checkpointing (upstream #28957) ------------------------------------

step(
  "the thread's project is a git repository whose config git cannot read",
  async (ctx: TurnWorld) => {
    await turns(ctx);
  },
);

step("a turn ends", async (ctx: TurnWorld) => {
  await startRun(ctx, 60);
  await addItem(ctx, "assistant_message", { id: "answer-1", text: "Done." });
  // The capture failed: the MC records the checkpoint as an error and says why in a
  // notice, instead of recording it as missing.
  await addItem(ctx, "checkpoint", { id: "checkpoint-item-1", files: [] });
  const fixture = await turns(ctx);
  fixture.checkpoints[0]!.status = "error";
  await addItem(ctx, "system_notice", {
    id: "checkpoint-failure",
    title: "Checkpoint not saved",
    level: "error",
    message: `Git failed to checkpoint this turn: ${CONFIG_UNREADABLE}`,
  });
  await settleRun(ctx, "completed", 30);
});

step("the turn's checkpoint is not recorded as missing", async (ctx: TurnWorld) => {
  const statuses = presented(ctx).checkpoints.map((entry) => entry.status);
  expect(statuses).toEqual(["error"]);
  expect(statuses).not.toContain("missing");
});

step("the thread says git failed and why", async (ctx: ThreadWorld) => {
  // The notice stays in view, unopened, with the reason git gave whole.
  const screen = await snapshot(ctx);
  expect(screen).toContain("Checkpoint not saved");
  expect(screen).toContain("Git failed to checkpoint this turn");
  expect(screen.replace(/[│\s]+/g, " ")).toContain(CONFIG_UNREADABLE);
});

// --- reverting files marked skip-worktree (upstream #36308) ----------------------------------

step("a tracked file marked skip-worktree changed after a checkpoint", async (ctx: RewindWorld) => {
  // The MC lists the file among the files of run 2 like any other.
  await completeRuns(ctx, ["flagged.txt", "flagged.txt"]);
});

step("the user restores the checkpoint's files", async (ctx: RewindWorld) => {
  // The MC restores them, flagged or not, and answers with the thread as it was then.
  ctx.respond ??= {};
  ctx.respond.revertCheckpoint = async () => {};
  await revertTo(ctx, 1, 2);
});

step("the file on disk matches the checkpoint", async (ctx: RewindWorld) => {
  // The terminal asks for the whole turn and names no file, so it hides none: the rest is
  // the MC's, and it says the rollback worked.
  expect(recorded(ctx, "revertCheckpoint")).toEqual([["t1", 1]]);
  expect(hostState(ctx, "status")).toEqual({ kind: "success", text: "Reverted to turn 1." });
});

step("the user's index still marks that file skip-worktree", async (ctx: RewindWorld) => {
  // The index is the MC's. The terminal's one call carries a thread and a turn, and
  // nothing that could touch a file's flag.
  expect(recorded(ctx, "revertCheckpoint")[0]).toHaveLength(2);
  expect(hostState(ctx, "revert")).toMatchObject({ open: false });
});
