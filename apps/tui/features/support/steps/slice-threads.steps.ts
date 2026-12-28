// tui/threads.feature: the archive (archived threads listed in a searchable
// picker, sorted by archive date; one opens to be unarchived or deleted), and
// threads/archive-delete.feature's archive scenarios.
import { expect } from "bun:test";

import type { TuiSelectState } from "../../../src/host/composerState.ts";
import { step } from "../../steps.ts";
import { objectRows } from "../design.ts";
import { addThread, change, DEFAULT_NOW_MS, env, flush, threadNamed, ui } from "../environment.ts";
import { chooseCommand, fromMenu, listedTitles, selectThread, statusText } from "../threadUi.ts";
import { pressKey, typeText, type World } from "../world.ts";

const DAY_MS = 24 * 60 * 60_000;
const select = (ctx: World) => ctx.host!.state.get("select") as TuiSelectState;
const listed = (ctx: World) => select(ctx).options.map((option) => option.label);

/** A thread archived `days` ago. */
function archived(ctx: World, title: string, days: number, project = "shop") {
  addThread(ctx, title, {
    project,
    archivedAt: new Date(DEFAULT_NOW_MS - days * DAY_MS).toISOString(),
  });
}

export async function openArchive(ctx: World) {
  await ui(ctx);
  await chooseCommand(ctx, "Open archived threads");
  expect(select(ctx)).toMatchObject({ open: true, title: "archive", searchable: true });
}

/** Move the highlight to `label` and press Enter. */
export async function chooseArchived(ctx: World, label: string) {
  const index = listed(ctx).indexOf(label);
  expect(index, `"${label}" is not in the picker`).toBeGreaterThanOrEqual(0);
  const moves = index - select(ctx).index;
  for (let i = 0; i < Math.abs(moves); i += 1) await pressKey(ctx, moves > 0 ? "Down" : "Up");
  await pressKey(ctx, "Enter");
  await flush(ctx);
}

step("the user opens archived threads", async (ctx: World) => {
  archived(ctx, "Old spike", 3);
  archived(ctx, "Tax rounding", 1);
  archived(ctx, "Spike the docs search", 9, "docs");
  await openArchive(ctx);
});

step("archived threads are listed with search and sort by date", async (ctx: World) => {
  // Newest archived first; none of them is in the thread list.
  expect(listed(ctx)).toEqual([
    "Sort: newest first",
    "Tax rounding",
    "Old spike",
    "Spike the docs search",
  ]);
  expect(select(ctx).options[1]!.description).toBe("shop · archived 1d");
  const rows = (await objectRows(ctx, "selectOverlay")).join("\n");
  expect(rows).toContain("Tax rounding");
  expect(rows).toContain("shop · archived 1d");
  for (const title of ["Tax rounding", "Old spike", "Spike the docs search"]) {
    expect(env(ctx).threads.find((thread) => thread.title === title)?.archivedAt).not.toBeNull();
  }

  // Search: by title, and by the project in the description.
  await typeText(ctx, "spike");
  await flush(ctx);
  expect(listed(ctx)).toEqual(["Old spike", "Spike the docs search"]);
  for (let i = 0; i < "spike".length; i += 1) await pressKey(ctx, "Backspace");
  await typeText(ctx, "docs");
  await flush(ctx);
  expect(listed(ctx)).toEqual(["Spike the docs search"]);
  for (let i = 0; i < "docs".length; i += 1) await pressKey(ctx, "Backspace");
  await flush(ctx);
  expect(listed(ctx)).toHaveLength(4);

  // Sort: the first row switches the order.
  await chooseArchived(ctx, "Sort: newest first");
  expect(listed(ctx)).toEqual([
    "Sort: oldest first",
    "Spike the docs search",
    "Old spike",
    "Tax rounding",
  ]);
});

// Opening it from the archive is how the palette's thread actions reach it:
// "the user unarchives …" (threads.steps.ts) runs "Unarchive thread" on the open thread.
step("the archive lists the thread {string}", async (ctx: World, title: string) => {
  archived(ctx, title, 3);
  await openArchive(ctx);
  expect(listed(ctx)).toContain(title);
  await chooseArchived(ctx, title);
  expect(select(ctx).open).toBe(false);
  expect(ctx.host!.state.get("page")).toMatchObject({ kind: "thread", title });
});

// threads/archive-delete.feature: archiving waits for the thread's delegated
// work, and an open archive follows what other devices archive and delete.

step("an idle thread has a running task delegated through the MC", (ctx: World) => {
  change(ctx, (environment) => {
    environment.delegating.push(threadNamed(ctx, "Old spike").id);
  });
});

step("the user tries to archive the thread", async (ctx: World) => {
  await selectThread(ctx, "Old spike");
  await fromMenu(ctx, "Old spike", "Archive thread");
  await flush(ctx);
});

step("the MC refuses and leaves the thread available to receive the result", async (ctx: World) => {
  await ui(ctx);
  // The refusal says why, and nothing moved: still listed, still open, not archived.
  expect(statusText(ctx)).toBe(
    "Archive failed: Old spike has delegated tasks still working. Wait for them or stop them before archiving.",
  );
  expect((ctx.host!.state.get("status") as { kind: string }).kind).toBe("error");
  expect(listedTitles(ctx)).toContain("Old spike");
  expect(ctx.host!.state.get("page")).toMatchObject({ kind: "thread", title: "Old spike" });
  expect(threadNamed(ctx, "Old spike").archivedAt).toBeNull();
});

step("the user is viewing archived threads", async (ctx: World) => {
  archived(ctx, "Older spike", 3);
  await openArchive(ctx);
  expect(listed(ctx)).toEqual(["Sort: newest first", "Older spike"]);
});

step("another device archives a thread", async (ctx: World) => {
  change(ctx, () => {
    threadNamed(ctx, "Old spike").archivedAt = new Date(DEFAULT_NOW_MS).toISOString();
  });
  await flush(ctx);
});

step("another device deletes one of those threads", async (ctx: World) => {
  change(ctx, (environment) => {
    environment.threads = environment.threads.filter((thread) => thread.title !== "Older spike");
  });
  await flush(ctx);
});

step("the thread appears in the open archive without reopening it", async (ctx: World) => {
  expect(select(ctx)).toMatchObject({ open: true, title: "archive" });
  expect(listed(ctx)).toEqual(["Sort: newest first", "Old spike", "Older spike"]);
  const rows = (await objectRows(ctx, "selectOverlay")).join("\n");
  expect(rows).toContain("Old spike");
});

step("it disappears from the open archive", async (ctx: World) => {
  expect(select(ctx)).toMatchObject({ open: true, title: "archive" });
  expect(listed(ctx)).toEqual(["Sort: newest first"]);
  const rows = (await objectRows(ctx, "selectOverlay")).join("\n");
  expect(rows).not.toContain("Older spike");
});
