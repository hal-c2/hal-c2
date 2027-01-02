// What goes with a deleted thread, and what opens in its place (threads/archive-delete.feature).
import { expect } from "bun:test";

import type { TuiComposerState } from "../../../src/host/composerState.ts";
import { threadKey } from "../../../src/host/sidebarState.ts";
import type { TuiTerminalState } from "../../../src/host/terminalState.ts";
import { step } from "../../steps.ts";
import { addThread, change, env, flush, threadNamed, ui } from "../environment.ts";
import { thread } from "../fakeClient.ts";
import { chooseCommand, fromMenu, listedTitles, runCommand, selectThread } from "../threadUi.ts";
import { hostState, recorded } from "../threadWorld.ts";
import { pressKey, settle, snapshot, typeText, type World } from "../world.ts";
import { chooseInPicker, select } from "./controls.steps.ts";
import { chooseArchived, openArchive } from "./slice-threads.steps.ts";
import type { ThreadsWorld } from "./threads.steps.ts";

interface DeletionWorld extends ThreadsWorld {
  /** The thread a scenario left something in. */
  wroteIn?: ReturnType<typeof threadNamed>;
}

const composer = (ctx: World) => hostState(ctx, "composer") as TuiComposerState;
const terminal = (ctx: World) => hostState(ctx, "terminal") as TuiTerminalState;

/** Type a message in the open thread, and stage a file that has reached the MC. */
async function writeDraft(ctx: DeletionWorld, title: string) {
  const { id } = threadNamed(ctx, title);
  ctx.fake!.emitThread({ ...thread(), id, title } as never);
  await settle(ctx);
  await typeText(ctx, "half a thought");
  await chooseCommand(ctx, "Attach a file…");
  await typeText(ctx, "/tmp/design.pdf");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(composer(ctx).text).toBe("half a thought");
  expect(composer(ctx).attachments.map(({ name }) => name)).toEqual(["design.pdf"]);
  expect(recorded(ctx, "uploadFile")).toHaveLength(1);
  ctx.wroteIn = threadNamed(ctx, title);
  ctx.saysYes = true;
}

function prepare(ctx: World) {
  const openLocalFile = async () => {
    const bytes = Buffer.from("contents of design.pdf");
    return {
      sizeBytes: bytes.byteLength,
      mimeType: "application/pdf",
      read: async () => new Uint8Array(bytes),
    };
  };
  ctx.hostOptions = { ...ctx.hostOptions, openLocalFile };
}

/** The deleted thread listed once more, as by a list from before: it shows what is left of it. */
async function listAgain(ctx: DeletionWorld) {
  const deleted = ctx.wroteIn!;
  expect(env(ctx).threads).not.toContain(deleted);
  change(ctx, (environment) => {
    environment.threads.push({ ...deleted, archivedAt: null, lineage: undefined } as never);
  });
  await settle(ctx);
  await selectThread(ctx, deleted.title);
}

step(
  "{string} has unsent text, a staged attachment and an open terminal",
  async (ctx: DeletionWorld, title: string) => {
    prepare(ctx);
    await ui(ctx);
    await selectThread(ctx, title);
    await writeDraft(ctx, title);
    ctx.host!.dispatch("terminal.toggle");
    ctx.host!.dispatch("terminal.new");
    await settle(ctx);
    expect(terminal(ctx)).toMatchObject({ open: true, activeId: "term-2" });
    await pressKey(ctx, "Ctrl+P");
  },
);

step(
  "the user deletes {string} from the archived threads",
  async (ctx: DeletionWorld, title: string) => {
    await openArchive(ctx);
    await chooseArchived(ctx, title);
    await runCommand(ctx, "Delete thread");
    await pressKey(ctx, "y");
    await settle(ctx);
    expect(recorded(ctx, "deleteThread")).toEqual([[ctx.wroteIn!.id]]);
  },
);

step("its draft and its terminal state are cleared", async (ctx: DeletionWorld) => {
  await listAgain(ctx);
  const { text, attachments } = composer(ctx);
  expect({ text, attachments }).toEqual({ text: "", attachments: [] });
  ctx.host!.dispatch("terminal.toggle");
  await settle(ctx);
  expect(terminal(ctx).tabs.map(({ id }) => id)).toEqual(["term-1"]);
});

step(
  "{string} has a side chat with unsent text and a staged attachment",
  async (ctx: DeletionWorld, title: string) => {
    prepare(ctx);
    await ui(ctx);
    const parent = threadNamed(ctx, title);
    change(ctx, () => {
      const lineage = { rootThreadId: parent.id, parentThreadId: parent.id };
      // A fork of its own is not the thread's to take along.
      addThread(ctx, "Other way", { lineage: { ...lineage, relationshipToParent: "fork" } });
      addThread(ctx, "Why clamp?", {
        lineage: { ...lineage, relationshipToParent: "fork", sideChat: true },
      });
    });
    await flush(ctx);
    expect(listedTitles(ctx)).not.toContain("Why clamp?");
    await selectThread(ctx, "Other way");
    await typeText(ctx, "kept");
    ctx.host!.dispatch("thread.open", { key: threadKey(threadNamed(ctx, "Why clamp?").id) });
    await settle(ctx);
    await writeDraft(ctx, "Why clamp?");
  },
);

step("the side chat's draft is cleared", async (ctx: DeletionWorld) => {
  // The MC deletes the side chat with its thread.
  change(ctx, (environment) => {
    environment.threads = environment.threads.filter((thread) => thread.id !== ctx.wroteIn!.id);
  });
  await listAgain(ctx);
  const { text, attachments } = composer(ctx);
  expect({ text, attachments }).toEqual({ text: "", attachments: [] });
  await selectThread(ctx, "Other way");
  expect(composer(ctx).text).toBe("kept");
});

step("its staged attachment is released", (ctx: World) => {
  expect(recorded(ctx, "discardUpload").map(([, id]) => id)).toEqual(["pending-1"]);
});

// --- its worktree -----------------------------------------------------------------------------

step("only a thread and its side chats occupy a worktree", async (ctx: DeletionWorld) => {
  await ui(ctx);
  const tree = { worktreePath: "/work/trees/spike", branch: "spike" };
  change(ctx, () => {
    const { id } = addThread(ctx, "Old spike", tree);
    const lineage = { rootThreadId: id, parentThreadId: id, relationshipToParent: "fork" } as const;
    addThread(ctx, "Why clamp?", { ...tree, lineage: { ...lineage, sideChat: true } });
    // A fork is a thread of its own: it keeps the worktree it shares.
    addThread(ctx, "Other way", { ...tree, worktreePath: "/work/trees/spike/", lineage });
    addThread(ctx, "Next idea", { worktreePath: "/work/trees/idea" });
    addThread(ctx, "Last idea", { worktreePath: "/work/trees/last" });
    addThread(ctx, "Docs");
  });
  await flush(ctx);
});

const deleteFromMenu = async (ctx: World, title: string) => {
  await fromMenu(ctx, title, "Delete");
  await pressKey(ctx, "y");
  await flush(ctx);
};

step("the user deletes the parent thread", async (ctx: DeletionWorld) => {
  // While the fork works there nothing is asked, though it writes the folder another way.
  await deleteFromMenu(ctx, "Other way");
  expect(select(ctx).open).toBe(false);
  // Nor by a client whose MC removes such worktrees itself, in every project or in this one.
  const { settings } = await ctx.fake!.client.getServerConfig();
  const [project] = env(ctx).projects;
  const rules = { ...settings.storageCleanup, worktreeOnDelete: true };
  const own = { worktreeCleanup: { mode: "custom", rules } };
  const asked: unknown[][] = [];
  const read = ctx.fake!.override("getServerConfig", async (...args) => {
    asked.push(args);
    return { settings: { ...settings, storageCleanup: rules } } as never;
  });
  await deleteFromMenu(ctx, "Next idea");
  expect(select(ctx).open).toBe(false);
  ctx.fake!.override("getServerConfig", async (...args) => {
    asked.push(args);
    return { settings: { ...settings, projectSettingsOverrides: { [project!.id]: own } } } as never;
  });
  await deleteFromMenu(ctx, "Last idea");
  expect(select(ctx).open).toBe(false);
  // The project's own machine is asked, whichever one this is.
  const theirs = [project!.workspaceRoot, project!.id];
  expect(asked).toEqual([theirs, theirs]);
  ctx.fake!.override("getServerConfig", read);
  await deleteFromMenu(ctx, "Old spike");
});

step("the user can choose whether to remove the worktree", async (ctx: DeletionWorld) => {
  expect(select(ctx)).toMatchObject({ open: true, title: "Remove its worktree too?", index: 0 });
  expect(await snapshot(ctx)).toContain("/work/trees/spike");
  expect(select(ctx).options.map(({ label }) => label)).toEqual([
    "Keep the worktree",
    "Remove the worktree",
  ]);
  expect(recorded(ctx, "removeWorktree")).toEqual([]);
  await chooseInPicker(ctx, "Remove the worktree");
  const [project] = env(ctx).projects;
  expect(recorded(ctx, "removeWorktree")).toEqual([
    [project!.workspaceRoot, "/work/trees/spike", project!.id],
  ]);
});

// --- What opens in its place ----------------------------------------------------------------

step("the user is viewing {string}", async (ctx: DeletionWorld, title: string) => {
  await ui(ctx);
  await selectThread(ctx, title);
  expect(hostState(ctx, "page")).toMatchObject({ kind: "thread", title });
  ctx.saysYes = true;
});

step(
  "the newest other threads in {string} are a side chat and a subagent run, then {string}",
  async (ctx: World, project: string, title: string) => {
    const parent = env(ctx).threads.find((thread) => thread.title === "Old spike")!;
    const lineage = { rootThreadId: parent.id, parentThreadId: parent.id };
    change(ctx, () => {
      addThread(ctx, "Older cart", { project });
      addThread(ctx, title, { project });
      addThread(ctx, "Count the carts", {
        project,
        lineage: { ...lineage, relationshipToParent: "subagent" },
      });
      addThread(ctx, "Why clamp?", {
        project,
        lineage: { ...lineage, relationshipToParent: "fork", sideChat: true },
      });
      // Newer than all of them, and first in the list.
      addThread(ctx, "Write docs", { project: "docs" });
    });
    await flush(ctx);
    expect(listedTitles(ctx)).toEqual(["Write docs", title, "Older cart", "Old spike"]);
  },
);

/** What "{string} opens" (file-links.steps.ts) says once a thread was deleted. */
export function threadOpens(ctx: World, title: string): void {
  expect(env(ctx).threads.map((thread) => thread.title)).not.toContain("Old spike");
  expect(hostState(ctx, "page")).toMatchObject({ kind: "thread", title });
}
