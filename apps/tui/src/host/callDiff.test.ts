import { expect, it } from "bun:test";

import { project, shell } from "../../features/support/fakeClient.ts";
import { hostState, plain, recorded, settle } from "../../features/support/threadWorld.ts";
import {
  addFileChange,
  addItem,
  lastOf,
  setItem,
  setThread,
  startRun,
  type TurnWorld,
} from "../../features/support/turnWorld.ts";

const DIFF = [
  "diff --git a/src/cart.ts b/src/cart.ts",
  "--- a/src/cart.ts",
  "+++ b/src/cart.ts",
  "@@ -1 +1,2 @@",
  "-const total = net;",
  "+const tax = net * 0.25;",
  "+const total = net + tax;",
].join("\n");

/** A running turn; `run` adds the file changes under test. */
async function inTurn(run: (ctx: TurnWorld) => Promise<void>) {
  const ctx = { tags: [], cleanups: [] } as unknown as TurnWorld;
  try {
    await startRun(ctx);
    await run(ctx);
  } finally {
    for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
  }
}

/** The MC's answers to `getFileChangeDiff`, held until the test gives them. */
function heldReplies(ctx: TurnWorld) {
  const replies: Record<string, PromiseWithResolvers<string>> = {};
  ctx.fake!.override("getFileChangeDiff", (_thread, item) => {
    replies[item] = Promise.withResolvers<string>();
    return replies[item].promise;
  });
  return replies;
}

const open = (ctx: TurnWorld, id: string) => ctx.host!.dispatch("diff.item", { id });
/** What the viewer shows, with the files by name. */
const diff = (ctx: TurnWorld) => {
  const { open, status, title, message, files } = hostState(ctx, "diff");
  return { open, status, title, message, files: files.map((file: { path: string }) => file.path) };
};
const callRows = (ctx: TurnWorld) =>
  lastOf(ctx, "work").lines.map((row) => ({ text: plain(row.text), action: row.action }));

it("says how much a call changed, and asks for the lines only once it is opened", () =>
  inTurn(async (ctx) => {
    await addFileChange(ctx, DIFF, { id: "call", fileName: "src/cart.ts" });
    expect(callRows(ctx).at(-1)).toMatchObject({
      text: expect.stringContaining("+2 -1"),
      action: "diff.item",
    });
    const replies = heldReplies(ctx);
    await settle();
    expect(replies).toEqual({});

    open(ctx, "call");
    expect(diff(ctx)).toMatchObject({ open: true, status: "loading", message: "loading…" });
    replies.call!.resolve(DIFF);
    await settle();
    expect(diff(ctx)).toMatchObject({ status: "ready", files: ["src/cart.ts"] });
  }));

// Codex's changes were kept without counts before the MC counted them (hal-c2#4346).
it("does not say how much a call changed when the MC did not count it, and still opens it", () =>
  inTurn(async (ctx) => {
    const uncounted = { additions: undefined, deletions: undefined };
    await addFileChange(ctx, DIFF, { id: "call", fileName: "src/cart.ts", ...uncounted });
    const row = callRows(ctx).at(-1)!;
    expect(row.text).toContain("src/cart.ts");
    expect(row.text).not.toMatch(/[+-]\d/);
    expect(row.action).toBe("diff.item");

    const replies = heldReplies(ctx);
    open(ctx, "call");
    replies.call!.resolve(DIFF);
    await settle();
    expect(diff(ctx)).toMatchObject({ status: "ready", files: ["src/cart.ts"] });
  }));

it("says why the MC could not give the diff", () =>
  inTurn(async (ctx) => {
    await addFileChange(ctx, DIFF, { id: "call", fileName: "src/cart.ts" });
    const replies = heldReplies(ctx);
    open(ctx, "call");
    replies.call!.reject(new Error("That tool call has no diff in this thread."));
    await settle();
    expect(diff(ctx)).toMatchObject({
      status: "error",
      message: "failed to load diff: That tool call has no diff in this thread.",
      files: [],
    });
  }));

it("drops a reply that arrives after the viewer closed", () =>
  inTurn(async (ctx) => {
    await addFileChange(ctx, DIFF, { id: "call", fileName: "src/cart.ts" });
    const replies = heldReplies(ctx);
    open(ctx, "call");
    ctx.host!.dispatch("diff.close");
    replies.call!.resolve(DIFF);
    await settle();
    expect(diff(ctx)).toMatchObject({ open: false, files: [] });
    expect(hostState(ctx, "mode")).toBe("compose");
  }));

it("drops a reply for the call opened before this one", () =>
  inTurn(async (ctx) => {
    await addFileChange(ctx, DIFF, { id: "first", fileName: "src/cart.ts" });
    await addFileChange(ctx, DIFF, { id: "second", fileName: "src/tax.ts" });
    const replies = heldReplies(ctx);
    open(ctx, "first");
    open(ctx, "second");
    replies.second!.resolve(DIFF.replaceAll("cart.ts", "tax.ts"));
    await settle();
    replies.first!.resolve(DIFF);
    await settle();
    expect(diff(ctx)).toMatchObject({
      title: "diff · one tool call · src/tax.ts",
      files: ["src/tax.ts"],
    });
  }));

it("does not open a change still being made that has no diff yet", () =>
  inTurn(async (ctx) => {
    await addItem(ctx, "file_change", { id: "call", fileName: "src/cart.ts", status: "running" });
    expect(callRows(ctx).map((row) => row.action)).not.toContain("diff.item");
  }));

it("shows a failed change's reason whole, and still opens what it meant to change", () =>
  inTurn(async (ctx) => {
    const failure = `The edit was refused: ${"the file changed on disk since it was read, ".repeat(6)}so read it again.`;
    const fields = { fileName: "src/cart.ts", status: "failed", failure };
    await addItem(ctx, "file_change", { id: "bare", ...fields });
    const bare = callRows(ctx);
    expect(bare.map((row) => row.action)).not.toContain("diff.item");
    const shown = bare.map((row) => row.text.trim()).join(" ");
    expect(shown).toContain(failure);

    await addFileChange(ctx, DIFF, { id: "call", ...fields });
    expect(callRows(ctx).filter((row) => row.action === "diff.item")).toHaveLength(1);
  }));

/** The project's folder, as another MC or a move to one names it. */
const workAt = async (ctx: TurnWorld, workspaceRoot: string) => {
  ctx.fake!.emitShell(shell(undefined, [{ ...project, workspaceRoot }] as never));
  await settle();
};
/** The patch of an agent that names its file `path`, quoted as git does. */
const diffOf = (path: string) => {
  const [a, b] = [JSON.stringify(`a/${path}`), JSON.stringify(`b/${path}`)];
  return `diff --git ${a} ${b}\n--- ${a}\n+++ ${b}\n@@ -1 +1 @@\n-net\n+net + tax`;
};
const key = async (ctx: TurnWorld, action: string) => {
  ctx.host!.dispatch(action);
  await settle();
};

it.each([
  ["/repo", "/repo/src/a.ts", "src/a.ts"],
  ["/repo", "/repo/~notes.md", "~notes.md"],
  ["/repo", "/repo/src/..a.ts", "src/..a.ts"],
  // The MC reads these from the home folder.
  ["/repo", "~/notes.md", null],
  ["/repo", "/repo/~/notes.md", null],
  ["C:\\repo", "~\\notes.md", null],
  ["/repo", "/repo/../other/a.ts", null],
  ["/repo", "src/../../other/a.ts", null],
  ["C:\\repo", "C:\\repo\\src\\a.ts", "src/a.ts"],
  ["C:\\repo", "c:/Repo/src/a.ts", "src/a.ts"],
  ["C:\\repo", "C:\\repository\\a.ts", null],
  ["C:\\repo", "C:\\repo\\..\\other\\a.ts", null],
  ["C:\\repo", "D:\\repo\\a.ts", null],
])("in %s, the name %s opens %p", (root, path, opened) =>
  inTurn(async (ctx) => {
    await workAt(ctx, root);
    await addFileChange(ctx, diffOf(path), { id: "call", fileName: path });
    open(ctx, "call");
    await settle();
    expect(diff(ctx)).toMatchObject({ status: "ready", files: [path] });
    await key(ctx, "diff.openFile");
    expect(recorded(ctx, "readFile")).toEqual(opened === null ? [] : [[root, opened]]);
  }),
);

it("goes back to the diff from a file opened there, and to the files from one opened in them", () =>
  inTurn(async (ctx) => {
    await addFileChange(ctx, DIFF, { id: "call", fileName: "src/cart.ts" });
    open(ctx, "call");
    await settle();
    for (const leave of ["files.back", "files.up"]) {
      await key(ctx, "diff.openFile");
      expect(hostState(ctx, "files")).toMatchObject({
        open: true,
        viewer: { path: "src/cart.ts" },
      });
      await key(ctx, leave);
      expect(hostState(ctx, "files").open).toBe(false);
      expect(hostState(ctx, "mode")).toBe("diff");
      expect(diff(ctx)).toMatchObject({ open: true, files: ["src/cart.ts"] });
    }

    await key(ctx, "diff.close");
    ctx.host!.dispatch("files.view", { path: "src/cart.ts" });
    await settle();
    await key(ctx, "files.back");
    expect(hostState(ctx, "files")).toMatchObject({ open: true, viewer: null });
  }));

it("opens no file once the thread works in another folder, and does again when it is back", () =>
  inTurn(async (ctx) => {
    await addFileChange(ctx, DIFF, { id: "call", fileName: "src/cart.ts" });
    open(ctx, "call");
    await settle();
    expect(hostState(ctx, "diff").header).toContain("o open");

    await setThread(ctx, { worktreePath: "/elsewhere/shop" });
    expect(hostState(ctx, "diff").header).not.toContain("o open");
    await key(ctx, "diff.openFile");
    expect(recorded(ctx, "readFile")).toEqual([]);

    await setThread(ctx, { worktreePath: null });
    await key(ctx, "diff.openFile");
    expect(recorded(ctx, "readFile")).toHaveLength(1);
  }));

it.each([
  ["failed", "This edit failed and was not applied."],
  ["cancelled", "This edit was stopped and may not have been applied."],
  ["interrupted", "This edit was stopped and may not have been applied."],
  ["running", "This edit has not finished."],
  ["completed", ""],
])("says of a %s edit's diff: %p", (status, notice) =>
  inTurn(async (ctx) => {
    await addFileChange(ctx, DIFF, { id: "call", fileName: "src/cart.ts", status });
    open(ctx, "call");
    await settle();
    expect(diff(ctx)).toMatchObject({ status: "ready", files: ["src/cart.ts"] });
    expect(hostState(ctx, "diff").notice).toBe(notice);
  }),
);

it("says an edit failed when it does with its diff open", () =>
  inTurn(async (ctx) => {
    await addFileChange(ctx, DIFF, { id: "call", fileName: "src/cart.ts", status: "running" });
    open(ctx, "call");
    await settle();
    await setItem(ctx, "call", { status: "failed" });
    expect(hostState(ctx, "diff").notice).toBe("This edit failed and was not applied.");
  }));
