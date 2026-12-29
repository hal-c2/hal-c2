// The thread list grouped by project, as the terminal shows it: its keys, mouse and menu.
import { afterEach, describe, expect, it } from "bun:test";

import {
  addProject,
  addThread,
  change,
  threadNamed,
  ui,
} from "../../features/support/environment.ts";
import { mark, projectsMc } from "../../features/support/projectsWorld.ts";
import { sectionState } from "../../features/support/settingsWorld.ts";
import {
  chooseCommand,
  chooseMenuItem,
  clickText,
  contextMenu,
  findOnScreen,
  fromMenu,
  listedTitles,
  rightClick,
  selectThread,
  sidebar,
} from "../../features/support/threadUi.ts";
import { pressKey, settle, snapshot, type World } from "../../features/support/world.ts";
import type { TuiNewThreadState } from "./composerState.ts";
import { memoryProjectFolders } from "./projectFoldersSetting.ts";

const TURN_ON = "Turn on Boring sidebar (group by project)";
const TURN_OFF = "Turn off Boring sidebar (group by project)";

const worlds: World[] = [];
afterEach(async () => {
  for (const ctx of worlds.splice(0))
    for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
});

/** "shop" with two threads and "docs" with one, "Fix cart" open. */
async function twoProjects(kept = memoryProjectFolders()): Promise<World> {
  const ctx = { tags: [], cleanups: [] } as unknown as World;
  worlds.push(ctx);
  ctx.hostOptions = { projectFolders: kept };
  projectsMc(ctx);
  addProject(ctx, "shop");
  addProject(ctx, "docs");
  addThread(ctx, "Tidy", { project: "shop" });
  addThread(ctx, "Fix cart", { project: "shop" });
  addThread(ctx, "Write", { project: "docs" });
  await ui(ctx);
  await selectThread(ctx, "Fix cart");
  return ctx;
}

/** The folders as listed: "shop" open, "shop (2)" closed; the one with the keys has a "›". */
const folders = (ctx: World) =>
  sidebar(ctx).rows.flatMap((row) =>
    row.kind === "folder"
      ? [`${row.selected ? "›" : ""}${row.title}${row.expanded ? "" : ` (${row.count})`}`]
      : [],
  );
const openThread = (ctx: World) =>
  sidebar(ctx).rows.flatMap((row) =>
    row.kind === "thread" && row.key === sidebar(ctx).activeThreadKey ? [row.thread.title] : [],
  )[0];
async function press(ctx: World, ...keys: string[]): Promise<void> {
  for (const key of keys) await pressKey(ctx, key);
  await settle(ctx);
}

describe("threads in a folder per project", () => {
  it("is off until turned on, and leaves the list as it was once off again", async () => {
    const ctx = await twoProjects();
    const before = await snapshot(ctx);
    expect(folders(ctx)).toEqual([]);
    await chooseCommand(ctx, TURN_ON);
    expect(folders(ctx)).toEqual(["shop", "docs"]);
    expect(await snapshot(ctx)).toMatch(/▾ shop +\+/);
    await chooseCommand(ctx, TURN_OFF);
    const list = (screen: string) => screen.split("\n").filter((line) => /Tidy|Write/.test(line));
    expect(folders(ctx)).toEqual([]);
    expect(list(await snapshot(ctx))).toEqual(list(before));
  });

  it("is moved through, closed and opened with the list's keys", async () => {
    const ctx = await twoProjects();
    await chooseCommand(ctx, TURN_ON);
    await chooseCommand(ctx, "Go to the thread list");
    await press(ctx, "Left");
    expect(folders(ctx)).toEqual(["›shop", "docs"]);
    expect(openThread(ctx)).toBe("Fix cart");
    await press(ctx, "Left");
    // The open thread stays in sight under its closed folder.
    expect(folders(ctx)).toEqual(["›shop (2)", "docs"]);
    expect(listedTitles(ctx)).toEqual(["Fix cart", "Write"]);
    await press(ctx, "Down", "Down");
    expect(folders(ctx)).toEqual(["shop (2)", "›docs"]);
    await press(ctx, "Right");
    expect(openThread(ctx)).toBe("Write");
    expect(listedTitles(ctx)).toEqual(["Write"]);
    await press(ctx, "Up", "Up", "Right");
    expect(folders(ctx)).toEqual(["›shop", "docs"]);
    await press(ctx, "Esc");
    expect(folders(ctx)).toEqual(["shop", "docs"]);
    expect(ctx.host!.state.get("mode")).toBe("compose");
  });

  it("closes on a click, says what it hides, and stays closed in the next run", async () => {
    const kept = memoryProjectFolders();
    const ctx = await twoProjects(kept);
    await chooseCommand(ctx, TURN_ON);
    await clickText(ctx, "▾ docs");
    expect(folders(ctx)).toEqual(["shop", "docs (1)"]);
    change(ctx, () => {
      threadNamed(ctx, "Write").hasPendingApprovals = true;
    });
    await settle(ctx);
    expect(await snapshot(ctx)).toMatch(/▸ docs \(1\) +Needs approval \+/);

    const next = await twoProjects(kept);
    expect(folders(next)).toEqual(["shop", "docs (1)"]);
    await clickText(next, "▸ docs");
    expect(folders(next)).toEqual(["shop", "docs"]);
  });

  it("cuts a closed folder's long title rather than what it says is waiting", async () => {
    const ctx = await twoProjects();
    addThread(ctx, "Port", { project: "checkout-service", hasPendingUserInput: true });
    addThread(ctx, "Run", { project: "web", session: { status: "error" } });
    change(ctx, () => {});
    await chooseCommand(ctx, TURN_ON);
    for (const title of ["checkout-service", "web"]) await clickText(ctx, `▾ ${title}`);
    const screen = await snapshot(ctx);
    expect(screen).toMatch(/▸ checko… \(1\) Needs answer \+/);
    expect(screen).toMatch(/▸ web \(1\) +✕ Failed \+/);
  });

  it("starts a thread in its project with its +, and leaves the folder open", async () => {
    const ctx = await twoProjects();
    await chooseCommand(ctx, TURN_ON);
    const docs = (await findOnScreen(ctx, "▾ docs"))!;
    const line = (await snapshot(ctx)).split("\n")[docs.y]!;
    await ctx.app!.click(line.indexOf("+", docs.x), docs.y);
    await settle(ctx);
    expect(folders(ctx)).toEqual(["shop", "docs"]);
    const draft = ctx.host!.state.get("newThread") as TuiNewThreadState | null;
    expect(draft?.projectName).toBe("docs");
  });

  it("has a menu for its project, by mouse and by key", async () => {
    const ctx = await twoProjects();
    await chooseCommand(ctx, TURN_ON);
    const items = () =>
      contextMenu(ctx)?.rows.flatMap((row) => (row.kind === "item" ? [row.label] : []));
    const docs = (await findOnScreen(ctx, "▾ docs"))!;
    await rightClick(ctx, { x: docs.x + 2, y: docs.y });
    expect(items()).toEqual(["New thread", "Copy path", "Pin", "Project settings"]);
    await chooseMenuItem(ctx, "Copy path");
    expect(ctx.clipboard).toEqual(["/work/docs"]);

    await chooseCommand(ctx, "Go to the thread list");
    await press(ctx, "Left", "m");
    expect(items()).toEqual(["New thread", "Copy path", "Pin", "Project settings"]);
    await chooseMenuItem(ctx, "Project settings");
    await settle(ctx);
    expect(sectionState(ctx)).toMatchObject({ open: true, title: "project · shop" });
  });

  it("loses its folder with its last active thread, unless it is pinned", async () => {
    const ctx = await twoProjects();
    await chooseCommand(ctx, TURN_ON);
    const settleWrite = () =>
      change(ctx, () => {
        threadNamed(ctx, "Write").settledOverride = "settled";
      });
    settleWrite();
    await settle(ctx);
    expect(folders(ctx)).toEqual(["shop"]);
    change(ctx, ({ projects }) => mark(projects[1]!, "pinnedAt", true));
    await settle(ctx);
    expect(folders(ctx)).toEqual(["docs", "shop"]);
  });

  it("keeps a settled thread's place when the settle is undone, among pinned ones too", async () => {
    const ctx = await twoProjects();
    await chooseCommand(ctx, TURN_ON);
    change(ctx, () => {
      ["Write", "Tidy"].forEach((title, index) => {
        Object.assign(threadNamed(ctx, title), {
          pinnedAt: threadNamed(ctx, title).createdAt,
          pinOrderKey: `a${index}`,
        });
      });
      addThread(ctx, "Test cart", { project: "shop" });
    });
    await settle(ctx);
    const listed = ["Write", "Tidy", "Test cart", "Fix cart"];
    expect(listedTitles(ctx)).toEqual(listed);
    for (const title of ["Write", "Test cart"]) {
      await fromMenu(ctx, title, "Settle thread");
      expect(listedTitles(ctx)).not.toEqual(listed);
      await chooseCommand(ctx, `Undo settle: ${title}`);
      await settle(ctx);
      expect(listedTitles(ctx)).toEqual(listed);
      expect(openThread(ctx)).toBe(title);
    }
  });
});
