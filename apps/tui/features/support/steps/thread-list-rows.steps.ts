// What the thread list shows of a thread as it is made, opened, deleted and renamed
// (threads/sidebar-list.feature, archive-delete.feature and menu-actions.feature).
import { expect } from "bun:test";
import { createComputed, createRoot } from "opentui-qml";

import { threadKey } from "../../../src/host/sidebarState.ts";
import { step } from "../../steps.ts";
import { addThread, change, flush, threadNamed, ui } from "../environment.ts";
import {
  chooseCommand,
  listedRow,
  listedTitles,
  openWorking,
  rename,
  runCommand,
  selectThread,
  sidebar,
} from "../threadUi.ts";
import { recorded } from "../threadWorld.ts";
import { findObject, pressKey, settle, type World } from "../world.ts";
import { typeIntoPrompt } from "./composer.steps.ts";

interface RowsWorld extends World {
  /** What the list showed of a new thread, one entry per change. */
  shown?: string[];
  /** The list's rows on screen before a thread was opened, each with the line it drew. */
  drawn?: ReturnType<typeof drawnRows>;
  /** The thread that was open after each way of getting to the project. */
  opened?: (string | null)[];
}

// --- A new thread ----------------------------------------------------------

step("the user is connected to the environment", async (ctx: RowsWorld) => {
  addThread(ctx, "Fix login");
  addThread(ctx, "Already running", { session: { status: "running" } });
  // The Working section is open, so what goes into it is seen.
  await openWorking(ctx);
});

step("the user sends the first message of a new thread", async (ctx: RowsWorld) => {
  const before = new Set(listedTitles(ctx));
  const shown: string[] = (ctx.shown = []);
  const look = () => {
    const now = sidebar(ctx)
      .rows.flatMap((row) => {
        if (row.kind === "draft") return ["draft"];
        if (row.kind !== "thread" || before.has(row.thread.title)) return [];
        return [row.thread.section];
      })
      .join(" and ");
    if (now !== shown.at(-1)) shown.push(now);
  };
  // The MC lists the thread with its first run, and answers once its agent is started.
  const { promise: started, resolve: start } = Promise.withResolvers<void>();
  ctx.cleanups.push(start);
  ctx.fake!.override("createThread", async (input) => {
    change(ctx, () => {
      addThread(ctx, input.title, { id: input.threadId!, session: { status: "starting" } });
    });
    await started;
    return input.threadId!;
  });
  await pressKey(ctx, "Ctrl+N");
  await settle(ctx);
  await typeIntoPrompt(ctx, "Sort the invoices");
  ctx.cleanups.push(
    createRoot((dispose) => {
      createComputed(look);
      return dispose;
    }),
  );
  await pressKey(ctx, "Enter");
  await flush(ctx);
  expect(recorded(ctx, "createThread")).toHaveLength(1);
  start();
  await settle(ctx);
});

step("the thread moves from its draft row straight to Working", (ctx: RowsWorld) => {
  expect(ctx.shown).toEqual(["draft", "working"]);
  expect(sidebar(ctx).activeThreadKey).toBe(listedRow(ctx, "Sort the invoices")!.key);
});

step("it is not listed as idle or unsent on the way", (ctx: RowsWorld) => {
  expect(ctx.shown!.filter((row) => row !== "draft" && row !== "working")).toEqual([]);
  expect(sidebar(ctx).rows.filter(({ kind }) => kind === "draft")).toEqual([]);
});

// --- Opening a thread ------------------------------------------------------

/** The list's rows on screen, each with the line it has drawn. */
const drawnRows = (ctx: World) =>
  new Map(
    findObject(ctx, "sidebarList")
      .children.filter((item) => item.get("line"))
      .map((item) => [item, item.get("line") as { readonly key: string }]),
  );

step("a draft is open beside four listed threads", async (ctx: RowsWorld) => {
  for (const title of ["Fix login", "Plan billing", "Tidy the docs", "Ship it"])
    addThread(ctx, title);
  await ui(ctx);
  await pressKey(ctx, "Ctrl+N");
  await settle(ctx);
  expect(ctx.host!.state.get("newThread")).not.toBeNull();
  expect(sidebar(ctx).activeThreadKey).toBeNull();
});

step("the user opens a listed thread", async (ctx: RowsWorld) => {
  await flush(ctx);
  ctx.drawn = drawnRows(ctx);
  expect(new Set([...ctx.drawn.values()].map(({ key }) => key)).size).toBeGreaterThanOrEqual(4);
  await selectThread(ctx, "Plan billing");
});

step("only the newly opened thread is redrawn in the list", (ctx: RowsWorld) => {
  const redrawn = [...drawnRows(ctx)].flatMap(([item, line]) =>
    ctx.drawn!.get(item) === line ? [] : [line.key],
  );
  expect(new Set(redrawn)).toEqual(new Set([listedRow(ctx, "Plan billing")!.key]));
});

// --- What opens in a project -----------------------------------------------

step(
  "a project has both ordinary user threads and a thread delegated from a linked environment",
  async (ctx: RowsWorld) => {
    addThread(ctx, "Fix login", { project: "shop" });
    addThread(ctx, "Plan billing", { project: "shop" });
    // The newest of the project, made for a thread on another machine's environment.
    addThread(ctx, "Delegated check", {
      project: "shop",
      lineage: {
        rootThreadId: "t-elsewhere",
        parentThreadId: "t-elsewhere",
        relationshipToParent: "subagent",
      } as never,
    });
    addThread(ctx, "Write the post", { project: "blog" });
    await ui(ctx);
  },
);

step(
  "the user opens the project from the command palette or deletes the currently open thread",
  async (ctx: RowsWorld) => {
    await selectThread(ctx, "Write the post");
    await chooseCommand(ctx, "Show project shop");
    await settle(ctx);
    ctx.opened = [sidebar(ctx).activeThreadKey];
    addThread(ctx, "Newest of all", { project: "shop" });
    change(ctx, () => {});
    await selectThread(ctx, "Newest of all");
    await runCommand(ctx, "Delete thread");
    await pressKey(ctx, "y");
    await settle(ctx);
    expect(recorded(ctx, "deleteThread")).toHaveLength(1);
    ctx.opened.push(sidebar(ctx).activeThreadKey);
  },
);

step(
  "the client selects the latest ordinary thread in that project and skips the delegated task thread",
  (ctx: RowsWorld) => {
    const latest = threadKey(threadNamed(ctx, "Plan billing").id);
    expect(ctx.opened).toEqual([latest, latest]);
    expect(listedTitles(ctx)).not.toContain("Delegated check");
  },
);

// --- An older thread's menu ------------------------------------------------

step(
  "a settled thread from last month that has not been opened since the app started",
  async (ctx: RowsWorld) => {
    const then = new Date(ctx.nowMs! - 31 * 24 * 60 * 60_000).toISOString();
    change(ctx, () => {
      addThread(ctx, "Old invoices", {
        projectId: "p1",
        createdAt: then,
        updatedAt: then,
        latestUserMessageAt: then,
        settledOverride: "settled",
        settledAt: then,
      });
    });
    await settle(ctx);
    if (!listedRow(ctx, "Old invoices")) {
      ctx.host!.dispatch("sidebar.section.toggle", { section: "settled" });
      await settle(ctx);
    }
  },
);

step("the user opens its menu and renames it", async (ctx: RowsWorld) => {
  await rename(ctx, "Old invoices", "Invoices of May");
  await settle(ctx);
});

step("the thread is renamed", (ctx: RowsWorld) => {
  const { id } = threadNamed(ctx, "Invoices of May");
  expect(recorded(ctx, "renameThread")).toEqual([[id, "Invoices of May"]]);
  expect(listedTitles(ctx)).toContain("Invoices of May");
  // Nothing opened it, or read its messages, on the way.
  expect(ctx.fake!.subscribedThreadIds).not.toContain(id);
});
