// The thread list grouped into a folder per project (threads/sidebar-list.feature), as a user
// works it: turned on in the palette, folders closed with the mouse, by their menu and by keys.
import { expect } from "bun:test";

import type { TuiNewThreadState } from "../../../src/host/composerState.ts";
import { projectKey } from "../../../src/host/sidebarState.ts";
import { step } from "../../steps.ts";
import {
  addProject,
  addThread,
  change,
  env,
  projectNamed,
  threadNamed,
  ui,
} from "../environment.ts";
import { projectsMc } from "../projectsWorld.ts";
import { sectionState } from "../settingsWorld.ts";
import {
  chooseCommand,
  chooseMenuItem,
  clickText,
  findOnScreen,
  listedTitles,
  openWorking,
  palette,
  rightClick,
  selectThread,
  sidebar,
  threadRows,
} from "../threadUi.ts";
import { pressKey, settle, snapshot, typeText, type World } from "../world.ts";
import { chooseInPicker, runPaletteCommand, select } from "./controls.steps.ts";
import { addToFilter, openFilter, restart } from "./project-filter.steps.ts";

const settled = { settledOverride: "settled", settledAt: "2026-07-15T11:00:00.000Z" } as const;
/** Later than every thread's creation, in minutes. */
const later = (minutes: number) =>
  new Date(Date.UTC(2026, 6, 15, 11) + minutes * 60_000).toISOString();

const folderRows = (ctx: World) =>
  sidebar(ctx).rows.flatMap((row) => (row.kind === "folder" ? [row] : []));
const folders = (ctx: World) => folderRows(ctx).map((row) => row.title);
/** The threads listed in the folder of `project`, top to bottom. */
const inFolder = (ctx: World, project: string) =>
  threadRows(ctx)
    .filter((row) => row.thread.folder === projectKey(projectNamed(ctx, project).id))
    .map((row) => row.thread.title);

/** The list as the user reads it, top to bottom: folders, shelves and threads. */
const outline = (ctx: World) =>
  sidebar(ctx).rows.map((row) => {
    if (row.kind === "thread") return row.thread.title;
    return "title" in row ? `[${row.title}]` : row.kind;
  });

async function grouped(ctx: World): Promise<void> {
  projectsMc(ctx);
  await ui(ctx);
  await chooseCommand(ctx, "Turn on Boring sidebar (group by project)");
  await settle(ctx);
}

/** Two threads in "shop" and one in "docs", listed in folders; the one of "docs" is open. */
async function groupedThreads(ctx: World): Promise<void> {
  await grouped(ctx);
  change(ctx, (environment) => {
    environment.threads = [];
    addThread(ctx, "Fix cart", { project: "shop" });
    addThread(ctx, "Fix login", { project: "shop" });
    addThread(ctx, "Fix docs", { project: "docs" });
  });
  await settle(ctx);
  await selectThread(ctx, "Fix docs");
}

step("the user groups the thread list by project", groupedThreads);

// --- Their order ------------------------------------------------------------------------------

/** What each order lists, by its name in the picker. */
const ORDERS = {
  "Last message": ["shop", "docs"],
  "Newest thread": ["docs", "shop"],
};

step("the user picks a Project order in General settings", async (ctx: World) => {
  await grouped(ctx);
  change(ctx, (environment) => {
    environment.threads = [];
    addThread(ctx, "Fix cart", { project: "shop", latestUserMessageAt: later(5) });
    addThread(ctx, "Fix docs", { project: "docs" });
  });
  await settle(ctx);
  await runPaletteCommand(ctx, "Change project order…");
  // The projects' own order is what is chosen until then.
  expect(select(ctx).options[select(ctx).index]?.label).toBe("My own order");
  await chooseInPicker(ctx, "Newest thread");
});

step("the sidebar sorts projects that way", async (ctx: World) => {
  for (const [label, order] of Object.entries(ORDERS).toReversed()) {
    if (label !== "Newest thread") {
      await runPaletteCommand(ctx, "Change project order…");
      await chooseInPicker(ctx, label);
    }
    expect([label, folders(ctx)]).toEqual([label, order]);
    const screen = await snapshot(ctx);
    expect(screen).toContain(`Project order → ${label}`);
    expect(screen.indexOf(`▾ ${order[0]}`)).toBeLessThan(screen.indexOf(`▾ ${order[1]}`));
  }
  // A message to the other project moves it up at once.
  change(ctx, () => {
    threadNamed(ctx, "Fix docs").latestUserMessageAt = later(9);
  });
  await settle(ctx);
  expect(folders(ctx)).toEqual(["docs", "shop"]);
});

step("Restore defaults resets it", async (ctx: World) => {
  await runPaletteCommand(ctx, "Restore the default project order");
  expect(folders(ctx)).toEqual(["shop", "docs"]);
  // Nothing is left to restore.
  await pressKey(ctx, "Ctrl+K");
  const titles = palette(ctx).commands.map(({ title }) => title);
  expect(titles).toContain("Change project order…");
  expect(titles).not.toContain("Restore the default project order");
  await pressKey(ctx, "Esc");
});

// --- On and off -------------------------------------------------------------------------------

step(
  "{string} and {string} each have active threads and {string} has a pinned thread",
  async (ctx: World, first: string, second: string, pinned: string) => {
    projectsMc(ctx);
    env(ctx).threads = [];
    // "docs" was written to last, so by attention its thread is above those of "shop".
    addThread(ctx, "Fix cart", { project: first });
    addThread(ctx, "Pinned work", { project: pinned, pinnedAt: later(0) });
    addThread(ctx, "Write docs", { project: second });
    addThread(ctx, "Later", {
      project: first,
      snoozedAt: later(0),
      snoozedUntil: "2026-08-01T00:00:00.000Z",
    });
    addThread(ctx, "Done", { project: second, ...settled });
    await ui(ctx);
    (ctx as World & { ungrouped?: string[] }).ungrouped = outline(ctx);
  },
);

step('the user turns on "Boring sidebar (group by project)"', (ctx: World) =>
  chooseCommand(ctx, "Turn on Boring sidebar (group by project)"),
);

step("the pinned thread is listed first", (ctx: World) => {
  expect(outline(ctx)[0]).toBe("Pinned work");
});

step(
  "the active threads are listed in a folder for {string} and a folder for {string}, in project order",
  async (ctx: World, first: string, second: string) => {
    expect(folders(ctx)).toEqual([first, second]);
    expect(inFolder(ctx, first)).toEqual(["Fix cart"]);
    expect(inFolder(ctx, second)).toEqual(["Write docs"]);
    // Drawn so too: each folder with its thread under it.
    const screen = await snapshot(ctx);
    const drawn = ["Pinned work", `▾ ${first}`, "Fix cart", `▾ ${second}`, "Write docs"].map(
      (text) => screen.indexOf(text),
    );
    expect(drawn).not.toContain(-1);
    expect(drawn).toEqual(drawn.toSorted((a, b) => a - b));
  },
);

step("the snoozed and settled sections follow the folders", (ctx: World) => {
  const listed = outline(ctx).filter((entry) => entry.startsWith("["));
  expect(listed).toEqual(["[shop]", "[docs]", "[Snoozed]", "[Settled]"]);
});

step("the user turns it off", (ctx: World) =>
  chooseCommand(ctx, "Turn off Boring sidebar (group by project)"),
);

step("the thread list is grouped by attention again", (ctx: World & { ungrouped?: string[] }) => {
  expect(folders(ctx)).toEqual([]);
  expect(ctx.ungrouped).toContain("Write docs");
  expect(outline(ctx)).toEqual(ctx.ungrouped!);
});

// --- One folder -------------------------------------------------------------------------------

step("a thread in {string} is waiting for an approval", async (ctx: World, project: string) => {
  expect(inFolder(ctx, project)).toContain("Fix cart");
  change(ctx, () => {
    threadNamed(ctx, "Fix cart").hasPendingApprovals = true;
  });
  await settle(ctx);
});

step("the user closes the folder for {string}", (ctx: World, project: string) =>
  clickText(ctx, `▾ ${project}`),
);

step("the user opens the folder for {string}", (ctx: World, project: string) =>
  clickText(ctx, `▸ ${project}`),
);

step("the folder's threads are hidden", async (ctx: World & { hidden?: string[] }) => {
  ctx.hidden = ["Fix cart", "Fix login"];
  // Only that folder's: the other one is open.
  expect(listedTitles(ctx)).toEqual(["Fix docs"]);
  // The sidebar's own columns: a toast may still name the thread that waits.
  const sidebar = (await snapshot(ctx)).split("\n").map((line) => line.slice(0, 34));
  expect(sidebar.join("\n")).not.toMatch(/Fix (cart|login)/);
});

step(
  "the folder shows how many threads it holds and that one needs the user",
  async (ctx: World) => {
    expect(await snapshot(ctx)).toMatch(/▸ shop \(2\) +(◆ )?Needs approval /);
  },
);

step(
  "the user chooses {string} from the folder for {string}",
  async (ctx: World, action: string, project: string) => {
    // A thread of the other project is open, so only the folder can say which one is meant.
    await selectThread(ctx, "Fix cart");
    const at = await findOnScreen(ctx, `▾ ${project}`);
    if (!at) throw new Error(`no folder for "${project}" on screen:\n${await snapshot(ctx)}`);
    await rightClick(ctx, { x: at.x + 2, y: at.y });
    await chooseMenuItem(ctx, action);
    await settle(ctx);
  },
);

step("a new thread starts in {string}", (ctx: World, project: string) => {
  const draft = ctx.host!.state.get("newThread") as TuiNewThreadState | null;
  expect(draft?.projectName).toBe(project);
});

step("the folder of {string} is on the clipboard", (ctx: World, project: string) => {
  expect(ctx.clipboard).toEqual([projectNamed(ctx, project).workspaceRoot]);
});

step("the settings for {string} open", (ctx: World, project: string) => {
  expect(sectionState(ctx)).toMatchObject({ open: true, title: `project · ${project}` });
});

// --- Keys -------------------------------------------------------------------------------------

/** What has the list's keys: a folder, or the open thread while no folder has them. */
function focused(ctx: World): string {
  expect(ctx.host!.state.get("mode")).toBe("list");
  const folder = folderRows(ctx).find((row) => row.selected);
  if (folder) return `the ${folder.expanded ? "open" : "closed"} folder for "${folder.title}"`;
  const { activeThreadKey } = sidebar(ctx);
  return threadRows(ctx).find((row) => row.key === activeThreadKey)!.thread.title;
}

step(
  /^the thread list has keyboard focus on (the open folder|the closed folder|the first thread) (?:for|of) "([^"]+)"$/,
  async (ctx: World, place: string, project: string) => {
    await selectThread(ctx, inFolder(ctx, project)[0]!);
    await chooseCommand(ctx, "Go to the thread list");
    const keys = { "the first thread": 0, "the open folder": 1, "the closed folder": 2 }[place]!;
    for (let i = 0; i < keys; i += 1) await pressKey(ctx, "Left");
    await settle(ctx);
    expect(focused(ctx)).toBe(
      keys === 0 ? inFolder(ctx, project)[0]! : `${place} for "${project}"`,
    );
  },
);

step(/^the user presses (Left|Right)$/, async (ctx: World, key: string) => {
  await pressKey(ctx, key);
  await settle(ctx);
});

step("the folder for {string} closes", async (ctx: World, project: string) => {
  expect(focused(ctx)).toBe(`the closed folder for "${project}"`);
  expect(await snapshot(ctx)).toContain(`▸ ${project} (2)`);
});

step("the folder for {string} opens", async (ctx: World, project: string) => {
  expect(focused(ctx)).toBe(`the open folder for "${project}"`);
  expect(inFolder(ctx, project)).toHaveLength(2);
  expect(await snapshot(ctx)).toContain(`▾ ${project}`);
});

step("the first thread of {string} is focused", (ctx: World, project: string) => {
  expect(focused(ctx)).toBe(inFolder(ctx, project)[0]!);
});

step("the folder for {string} is focused", (ctx: World, project: string) => {
  expect(focused(ctx)).toBe(`the open folder for "${project}"`);
});

// --- Which projects have a folder --------------------------------------------------------------

step(
  "the user scopes the thread list to {string} and {string}",
  async (ctx: World, first: string, second: string) => {
    // A third project with an active thread, which the filter leaves out.
    change(ctx, () => addThread(ctx, "Patch infra", { project: "infra" }));
    await settle(ctx);
    expect(folders(ctx)).toEqual([first, second, "infra"]);
    await openFilter(ctx);
    await addToFilter(ctx, first, second);
    await pressKey(ctx, "Esc");
    await settle(ctx);
  },
);

step(
  "the list shows a folder for {string} and a folder for {string} and no other",
  async (ctx: World, first: string, second: string) => {
    expect(folders(ctx)).toEqual([first, second]);
    const screen = await snapshot(ctx);
    for (const project of [first, second]) expect(screen).toContain(`▾ ${project}`);
    expect(screen).not.toMatch(/[▾▸] infra/);
  },
);

step("{string} has only settled threads", async (ctx: World, project: string) => {
  const { id } = projectNamed(ctx, project);
  change(ctx, ({ threads }) => {
    for (const thread of threads) if (thread.projectId === id) Object.assign(thread, settled);
  });
  await settle(ctx);
});

step("there is no folder for {string}", async (ctx: World, project: string) => {
  // The other project keeps its own, so the list is still grouped.
  expect(folders(ctx)).toEqual(["shop"]);
  expect(await snapshot(ctx)).not.toMatch(new RegExp(`[▾▸] ${project}`));
});

step("the list shows an empty folder for {string}", async (ctx: World, project: string) => {
  expect(folders(ctx)).toEqual([project]);
  expect(inFolder(ctx, project)).toEqual([]);
  expect(await snapshot(ctx)).toMatch(new RegExp(`▾ ${project} +\\+`));
});

step(
  "{string} is the only active thread in {string}",
  (ctx: World, title: string, project: string) => {
    expect(folders(ctx)).toEqual(["shop", project]);
    expect(inFolder(ctx, project)).toEqual([title]);
  },
);

// --- Order in a folder -------------------------------------------------------------------------

step(
  "{string}, {string} and {string} in {string} were started in that order",
  async (ctx: World, first: string, second: string, third: string, project: string) => {
    const { id } = projectNamed(ctx, project);
    change(ctx, (environment) => {
      environment.threads = environment.threads.filter((thread) => thread.projectId !== id);
      for (const [i, title] of [first, second, third].entries()) {
        addThread(ctx, title, {
          project,
          createdAt: later(i),
          latestUserMessageAt: later(i),
          latestUserAuthoredMessageAt: later(i),
        });
      }
    });
    await openWorking(ctx);
    expect(inFolder(ctx, project)).toEqual([third, second, first]);
  },
);

step("the user sends a message to {string}", async (ctx: World, title: string) => {
  // As the MC's row has it once the message is stored.
  change(ctx, () => {
    Object.assign(threadNamed(ctx, title), {
      latestUserMessageAt: later(10),
      latestUserAuthoredMessageAt: later(10),
    });
  });
  await settle(ctx);
});

step("the agent in {string} wakes and replies", async (ctx: World, title: string) => {
  // A wake is stored under the user role, but the user did not write it.
  change(ctx, () => {
    Object.assign(threadNamed(ctx, title), {
      latestUserMessageAt: later(20),
      updatedAt: later(21),
      session: { status: "ready" },
    });
  });
  await settle(ctx);
});

step(
  /^"([^"]+)" is (?:still )?listed first in the folder for "([^"]+)"$/,
  async (ctx: World, title: string, project: string) => {
    const [first, ...rest] = inFolder(ctx, project);
    expect(first).toBe(title);
    const screen = await snapshot(ctx);
    expect(screen.indexOf(title)).toBeGreaterThan(screen.indexOf(`▾ ${project}`));
    for (const other of rest) expect(screen.indexOf(other)).toBeGreaterThan(screen.indexOf(title));
  },
);

// --- Its name ----------------------------------------------------------------------------------

step(
  /^a group includes the repository root and its "([^"]+)" folder under different spellings of "([^"]+)" and "([^"]+)"$/,
  async (ctx: World, folder: string, first: string, second: string) => {
    change(ctx, (environment) => {
      environment.threads = [];
      environment.projects.length = 0;
      // The checkout of the folder is listed first, so its title is the one at hand.
      for (const [title, machine, name] of [
        [folder, "laptop", first],
        [first, "server", second],
      ] as const) {
        const project = addProject(ctx, title, machine);
        project.repositoryIdentity = {
          canonicalKey: "github.com/acme/app",
          displayName: `acme/${name}`,
          name,
        };
        addThread(ctx, `Work on ${machine}`, { projectId: project.id });
      }
    });
    await grouped(ctx);
  },
);

step("the user reads the group's threads", (ctx: World) => {
  expect(listedTitles(ctx).toSorted()).toEqual(["Work on laptop", "Work on server"]);
});

step(
  "the group bears the repository name instead of {string}",
  async (ctx: World, folder: string) => {
    expect(folders(ctx)).toEqual(["acme/App"]);
    const screen = await snapshot(ctx);
    expect(screen).toContain("▾ acme/App");
    expect(screen).not.toContain(`▾ ${folder}`);
    // The project filter names it the same, with the checkouts under it.
    await openFilter(ctx);
    expect(await snapshot(ctx)).toContain("acme/App");
    await pressKey(ctx, "Esc");
  },
);

// files/project-identity.feature: the title a user chose, though it is the repository's own name.

step("all checkouts of {string} are named {string}", async (ctx: World, repository, title) => {
  change(ctx, (environment) => {
    environment.threads = [];
    environment.projects.length = 0;
    for (const machine of ["laptop", "server"]) {
      const project = addProject(ctx, title, machine);
      project.repositoryIdentity = {
        canonicalKey: `github.com/${repository}`,
        displayName: repository,
        name: title,
      };
      addThread(ctx, `Work on ${machine}`, { projectId: project.id });
    }
  });
  await grouped(ctx);
});

step("the user renames the group to {string} and reopens it", async (ctx: World, title: string) => {
  // Away and back, so that both names are ones the user typed.
  for (const [from, name] of [
    [title, "storefront"],
    ["storefront", title],
  ] as const) {
    await chooseCommand(ctx, `Rename project ${from}…`);
    for (let i = 0; i < from.length; i += 1) await pressKey(ctx, "Backspace");
    await typeText(ctx, name);
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(env(ctx).projects.map((project) => project.title)).toEqual([name, name]);
    expect(folders(ctx)).toEqual([name]);
  }
  // A client that starts later knows only what the MCs kept.
  await restart(ctx);
  projectsMc(ctx);
  await chooseCommand(ctx, "Turn on Boring sidebar (group by project)");
  await settle(ctx);
});

step("the group is still called {string}", async (ctx: World, title: string) => {
  expect(folders(ctx)).toEqual([title]);
  expect(await snapshot(ctx)).toContain(`▾ ${title}`);
  await openFilter(ctx);
  expect(select(ctx).options.map(({ label }) => label)).toEqual([
    "All projects",
    title,
    `${title} · laptop`,
    `${title} · server`,
  ]);
  await pressKey(ctx, "Esc");
});
