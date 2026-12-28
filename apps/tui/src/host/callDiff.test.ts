import { expect, it } from "bun:test";

import { hostState, plain, settle } from "../../features/support/threadWorld.ts";
import {
  addFileChange,
  addItem,
  lastOf,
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
