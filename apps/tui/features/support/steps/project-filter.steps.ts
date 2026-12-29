// The thread list's project filter when it holds several projects, and settling the open
// thread from the list (threads/sidebar-list.feature).
import { expect } from "bun:test";
import * as NodeFS from "node:fs";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";

import { fileProjectFilter } from "../../../src/host/projectFilterSetting.ts";
import {
  addProject,
  addThread,
  env,
  flush,
  projectNamed,
  threadNamed,
  ui,
  type EnvThread,
} from "../environment.ts";
import { step } from "../../steps.ts";
import {
  chooseCommand,
  click,
  filterBy,
  fromMenu,
  listedRow,
  listedTitles,
  rowPosition,
  selectThread,
  sidebar,
  threadRows,
} from "../threadUi.ts";
import { findObject, pressKey, settle, snapshot, typeText, type World } from "../world.ts";
import { chooseInPicker, select } from "./controls.steps.ts";

const settled = { settledOverride: "settled", settledAt: "2026-07-15T11:00:00.000Z" } as const;

export async function openFilter(ctx: World): Promise<void> {
  await ui(ctx);
  const { renderable } = findObject(ctx, "sidebarProjectScope") as unknown as {
    renderable: { x: number; y: number };
  };
  await click(ctx, { x: renderable.x + 1, y: renderable.y });
  expect(select(ctx)).toMatchObject({ open: true, kind: "project-scope" });
}

/** Space on each project, as the picker's hint says. */
export async function addToFilter(ctx: World, ...projects: string[]): Promise<void> {
  expect(select(ctx).hint).toContain("Space add/remove");
  for (const project of projects) {
    const target = select(ctx).options.findIndex((option) => option.label === project);
    expect(target).toBeGreaterThan(0);
    while (select(ctx).index !== target) {
      await pressKey(ctx, select(ctx).index < target ? "Down" : "Up");
    }
    await pressKey(ctx, "Space");
    await settle(ctx);
  }
}

/** The list holds every thread of these projects that `matches`, and no other. */
async function expectFrom(
  ctx: World,
  projects: string[],
  matches: (thread: EnvThread) => boolean = () => true,
): Promise<void> {
  const ids = new Set(projects.map((project) => projectNamed(ctx, project).id));
  const expected = env(ctx).threads.filter(
    (thread) => ids.has(thread.projectId) && matches(thread),
  );
  expect(new Set(expected.map((thread) => thread.projectId)).size).toBe(projects.length);
  expect(listedTitles(ctx).toSorted()).toEqual(expected.map(({ title }) => title).toSorted());
  const screen = await snapshot(ctx);
  for (const { title } of expected) expect(screen).toContain(title);
}

step("the environment also has the project {string}", (ctx: World, title: string) => {
  addProject(ctx, title);
  addThread(ctx, `Patch ${title}`, { project: title });
});

step("the user opens the project filter", openFilter);

step("the user adds {string} and {string} to the filter", (ctx: World, a: string, b: string) =>
  addToFilter(ctx, a, b),
);

step("the filter is still open", async (ctx: World) => {
  expect(select(ctx).open).toBe(true);
  const checked = select(ctx).options.filter((option) => option.checked);
  expect(checked.map((option) => option.label)).toEqual(["docs", "infra"]);
  const screen = await snapshot(ctx);
  expect(screen).toContain("✓ docs");
  expect(screen).toContain("✓ infra");
  expect(screen).not.toContain("✓ shop");
  expect(screen).not.toContain("✓ All projects");
});

step("only threads from {string} and {string} are listed", (ctx: World, a: string, b: string) =>
  expectFrom(ctx, [a, b]),
);

step("the user chooses only {string}", (ctx: World, project: string) =>
  chooseInPicker(ctx, project),
);

step("the filter closes", (ctx: World) => {
  expect(select(ctx).open).toBe(false);
});

step("the user chooses all projects", async (ctx: World) => {
  await openFilter(ctx);
  await chooseInPicker(ctx, "All projects");
});

step(
  "threads from {string}, {string} and {string} are listed",
  (ctx: World, a: string, b: string, c: string) => expectFrom(ctx, [a, b, c]),
);

// --- One project on several machines (tui/files.feature) --------------------

step("the project {string} exists on two environments", (ctx: World, title: string) => {
  for (const machine of ["laptop", "server"]) {
    const project = addProject(ctx, title, machine);
    project.repositoryIdentity = { canonicalKey: `github.com/acme/${title}` };
    addThread(ctx, `Fix on ${machine}`, { projectId: project.id });
  }
  addProject(ctx, "docs", "laptop");
  addThread(ctx, "Write docs", { projectId: projectNamed(ctx, "docs").id });
});

step("the thread list groups both under one {string}", async (ctx: World, title: string) => {
  await openFilter(ctx);
  expect(select(ctx).options.map(({ label, description }) => [label, description])).toEqual([
    ["All projects", "Show threads from every project."],
    [title, "On laptop, server"],
    [`${title} · laptop`, `/work/laptop/${title}`],
    [`${title} · server`, `/work/server/${title}`],
    ["docs · laptop", "/work/laptop/docs"],
  ]);
  await chooseInPicker(ctx, title);
  await flush(ctx);
  // Both machines' threads, and no other project's.
  expect(listedTitles(ctx).toSorted()).toEqual(["Fix on laptop", "Fix on server"]);
  const screen = await snapshot(ctx);
  expect(screen).toMatch(new RegExp(`Project ${title} +▾`));
  expect(screen).toContain(`Project → ${title}`);
  expect(screen).not.toContain("Write docs");
  // One machine's checkout can still be listed alone, and taken out of the two.
  await openFilter(ctx);
  expect(select(ctx).options.filter(({ checked }) => checked)).toHaveLength(3);
  await addToFilter(ctx, `${title} · server`);
  expect(listedTitles(ctx)).toEqual(["Fix on laptop"]);
  await pressKey(ctx, "Esc");
  expect(await snapshot(ctx)).toContain(`Project ${title} · laptop`);
  // The palette offers the two as one as well.
  await chooseCommand(ctx, `Show project ${title}`);
  await flush(ctx);
  expect(listedTitles(ctx).toSorted()).toEqual(["Fix on laptop", "Fix on server"]);
});

// --- Several projects: search, shelves, drafts, restart ---------------------

step("the user scoped the list to {string} and {string}", async (ctx: World, a, b) => {
  for (const title of ["shop", a, b]) {
    addThread(ctx, `Mend ${title} cart`, { project: title });
    addThread(ctx, `Old ${title} work`, { project: title, ...settled });
  }
  const dir = NodeFS.mkdtempSync(NodePath.join(NodeOS.tmpdir(), "tui-project-filter-"));
  ctx.hostOptions = {
    ...ctx.hostOptions,
    projectFilter: fileProjectFilter(NodePath.join(dir, "filter.json"), "env-local"),
  };
  await openFilter(ctx);
  await addToFilter(ctx, a, b);
  await pressKey(ctx, "Esc");
});

step("the user searches threads for {string}", (ctx: World, query: string) => filterBy(ctx, query));

// --- Searching by branch ----------------------------------------------------------------

interface BranchWorld extends World {
  /** What each search of the last step listed, by what was typed. */
  foundBy?: Record<string, string[]>;
}

step(
  "a thread {string} in project {string} runs on the flat temporary branch {string}",
  async (ctx: World, title: string, project: string, branch: string) => {
    const { threads } = env(ctx);
    addProject(ctx, project);
    addThread(ctx, title, { project, branch });
    // One that names what is typed, so a search is seen to work.
    addThread(ctx, "Leave t3", { project, branch: "main" });
    expect(threads.length).toBeGreaterThan(1);
    await ui(ctx);
  },
);

for (const words of ["searches threads for", "searches for"])
  step(`the user ${words} {string} or {string}`, async (ctx: BranchWorld, ...queries: string[]) => {
    ctx.foundBy = {};
    for (const query of queries) {
      if (sidebar(ctx).filter !== "") await pressKey(ctx, "Esc");
      await filterBy(ctx, query);
      expect(sidebar(ctx).filter).toBe(query);
      ctx.foundBy[query] = listedTitles(ctx);
    }
  });

step("{string} is not matched by its temporary branch prefix", (ctx: BranchWorld) => {
  expect(Object.values(ctx.foundBy!)).toEqual([["Leave t3"], ["Leave t3"]]);
});

step("{string} is found by the hex part of its branch", async (ctx: BranchWorld, title: string) => {
  expect(Object.values(ctx.foundBy!)).toEqual([[title], [title]]);
  expect(await snapshot(ctx)).toContain(title);
});

step("only matching threads from {string} and {string} are found", (ctx: World, a, b) =>
  expectFrom(ctx, [a, b], (thread) => thread.title.includes("cart")),
);

step(
  "the settled section and the draft count hold only threads from {string} and {string}",
  async (ctx: World, a: string, b: string) => {
    await pressKey(ctx, "Esc");
    await flush(ctx);
    const shelf = threadRows(ctx).filter((row) => row.thread.section === "settled");
    expect(shelf.map((row) => row.thread.title).toSorted()).toEqual(
      [`Old ${a} work`, `Old ${b} work`].toSorted(),
    );
    expect(sidebar(ctx).settledTotal).toBe(2);

    // A draft in one of the filter's projects is counted, and still is once it is left; one of
    // another project is not.
    const counted = `local:${projectNamed(ctx, a).id}`;
    for (const project of [a, "shop"]) {
      const { id } = projectNamed(ctx, project);
      ctx.host!.dispatch("thread.new", { projectKey: `local:${id}` });
      await settle(ctx);
      await typeText(ctx, "Half written");
      await settle(ctx);
      expect(ctx.host!.state.get("newThread")).toMatchObject({ projectName: project });
      expect(sidebar(ctx).drafts.map((draft) => draft.projectKey)).toEqual([counted]);
      expect((await snapshot(ctx)).includes(`New thread · ${project}`)).toBe(project === a);
      ctx.host!.dispatch("newThread.cancel");
      await settle(ctx);
    }
  },
);

export async function restart(ctx: World): Promise<void> {
  for (const cleanup of ctx.cleanups.splice(0).toReversed()) await cleanup();
  delete ctx.app;
  delete ctx.host;
  delete ctx.fake;
  env(ctx).connected = false;
  await ui(ctx);
}

step("the user restarts the app", restart);

step("the list is scoped to {string} and {string}", (ctx: World, a: string, b: string) =>
  expectFrom(ctx, [a, b]),
);

step("the project filter names {string} and {string}", async (ctx: World, a, b) => {
  expect(await snapshot(ctx)).toContain(`Project ${a}, ${b}`);
});

// --- Settling from the list -------------------------------------------------

step(
  "the user is viewing {string} and {string} is active",
  async (ctx: World, open: string, other: string) => {
    // Newest first: the open thread is above the other, so a jump from it goes elsewhere.
    addThread(ctx, other);
    addThread(ctx, open);
    addThread(ctx, "Old work", settled);
    await selectThread(ctx, open);
  },
);

step("{string} leaves the active threads", (ctx: World, title: string) => {
  expect(threadNamed(ctx, title).settledOverride).toBe("settled");
  expect(listedTitles(ctx)).not.toContain(title);
});

step("the collapsed settled section counts one more thread", async (ctx: World) => {
  const before = env(ctx).threads.filter(
    ({ settledOverride, title }) => settledOverride === "settled" && title !== "Refactor cart",
  ).length;
  expect(before).toBeGreaterThan(0);
  expect(await snapshot(ctx)).toContain(`▸ Settled (${before + 1})`);
});

step("the user can still open and switch threads from the list", async (ctx: World) => {
  // The thread that was open stayed open, and the list still takes clicks and keys.
  const titles = listedTitles(ctx);
  const open = threadRows(ctx).findIndex((row) => row.selected);
  expect(titles[open]).toBe("Fix login");
  const other = titles.find((title) => title !== "Fix login")!;
  await selectThread(ctx, other);
  await pressKey(ctx, titles.indexOf(other) > open ? "Alt+Up" : "Alt+Down");
  await flush(ctx);
  expect(listedRow(ctx, "Fix login")!.selected).toBe(true);
});

step(
  "there are {int} active threads and the user is viewing {string} at the top of the list",
  async (ctx: World, count: number, first: string) => {
    env(ctx).threads = [];
    // The newest is listed first.
    for (let index = count; index >= 1; index -= 1) addThread(ctx, `Active ${index}`);
    addThread(ctx, "Old work", settled);
    await ui(ctx);
    expect(listedTitles(ctx).slice(0, 2)).toEqual([first, "Active 2"]);
    await selectThread(ctx, first);
  },
);

step("the user settles {string} from the thread list", (ctx: World, title: string) =>
  fromMenu(ctx, title, "Settle thread"),
);

step("the thread list stays at the top", (ctx: World) => {
  expect(threadNamed(ctx, "Active 1").settledOverride).toBe("settled");
  expect(sidebar(ctx).scrollTop).toBe(0);
});

step("the next thread is shown and in view", async (ctx: World) => {
  const next = listedRow(ctx, "Active 2")!;
  expect(ctx.host!.state.get("page")).toMatchObject({ kind: "thread", key: next.key });
  const { y } = rowPosition(ctx, "Active 2");
  expect((await snapshot(ctx)).split("\n")[y]).toContain("Active 2");
});
