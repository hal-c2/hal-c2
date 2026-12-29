// Thread list, selection and thread lifecycle from the sidebar:
// features/tui/threads.feature and the @tui scenarios of features/threads/.
import { expect } from "bun:test";
import { TextAttributes } from "@opentui/core";

import type { TuiAddProjectState } from "../../../src/host/addProjectState.ts";
import type {
  TuiComposerState,
  TuiNewThreadState,
  TuiSelectState,
} from "../../../src/host/composerState.ts";
import type { TuiOverlayState } from "../../../src/host/threadActions.ts";
import { ansi, THEME } from "../../../src/theme.ts";
import { step } from "../../steps.ts";
import { listedProjects, sectionState } from "../settingsWorld.ts";
import {
  block,
  cellAt,
  expectColour,
  expectRoundedFrame,
  objectRows,
  rectOf,
  regionRows,
  textWithin,
  type Rect,
} from "../design.ts";
import { focusPanel } from "../gitWorld.ts";
import { thread } from "../fakeClient.ts";
import { deferred } from "../threadWorld.ts";
import { hasMcPlugins, republish, turnedOff } from "../mcPluginWorld.ts";
import { listProjects, mark } from "../projectsWorld.ts";
import {
  ENVIRONMENT_ID,
  addProject,
  addThread,
  autoSettleSweep,
  change,
  env,
  flush,
  projectNamed,
  threadNamed,
  ui,
  type EnvThread,
} from "../environment.ts";
import {
  chooseCommand,
  chooseMenuItem,
  click,
  clickText,
  contextMenu,
  filterBy,
  findOnScreen,
  fromMenu,
  listedRow,
  openWorking,
  listedTitles,
  openMenu,
  palette,
  rename,
  rightClick,
  listOrigin,
  rowLineYs,
  rowPosition,
  runCommand,
  selectThread,
  scrollListToEnd,
  sidebar,
  statusText,
  threadRows,
} from "../threadUi.ts";
import {
  advance,
  findObject,
  geometry,
  paste,
  pressKey,
  resize,
  settle,
  snapshot,
  typeText,
  type World,
} from "../world.ts";
import type { TuiPluginTabsState } from "../../../src/host/pluginParts.ts";
import { select } from "./controls.steps.ts";

export interface ThreadsWorld extends World {
  /** The thread a scenario is about when a step does not name it. */
  subject?: string;
  /** The list order a scenario captured to compare against. */
  order?: string[];
  /** A scenario about a call that read the thread (timeline-tool-calls.steps.ts) archives or deletes it. */
  threadBecomes?: (state: string) => Promise<void>;
  /** A scenario about what a deletion does, not about its question: the user says yes to it. */
  saysYes?: boolean;
}

const HOUR_MS = 60 * 60_000;
const DAY_MS = 24 * HOUR_MS;
const iso = (ms: number) => new Date(ms).toISOString();
const now = (ctx: World) => ctx.nowMs!;
const statusKind = (ctx: World) => (ctx.host!.state.get("status") as { kind: string }).kind;
const overlay = (ctx: World) => ctx.host!.state.get("overlay") as TuiOverlayState;
const draft = (ctx: World) => ctx.host!.state.get("newThread") as TuiNewThreadState | null;
const callsTo = (ctx: World, method: string) =>
  ctx.fake!.calls.filter((call) => call.method === method);

function snoozeFields(ctx: World, untilMs = now(ctx) + DAY_MS): Partial<EnvThread> {
  return { snoozedUntil: iso(untilMs), snoozedAt: iso(now(ctx) - HOUR_MS) };
}
function settledFields(ctx: World, agoMs = HOUR_MS): Partial<EnvThread> {
  return { settledOverride: "settled", settledAt: iso(now(ctx) - agoMs) };
}

async function expectListed(ctx: World, title: string, listed = true): Promise<void> {
  await ui(ctx);
  if (listed) {
    expect(listedTitles(ctx)).toContain(title);
    expect(await snapshot(ctx)).toContain(title);
  } else {
    expect(listedTitles(ctx)).not.toContain(title);
  }
}

async function expectSection(ctx: World, title: string, section: string): Promise<void> {
  await ui(ctx);
  expect(listedRow(ctx, title)?.thread.section as string | undefined).toBe(section);
}

// --- Environments -----------------------------------------------------------

step("the terminal client is connected to an environment with several threads", (ctx: World) => {
  addProject(ctx, "shop");
  addProject(ctx, "docs");
  addThread(ctx, "Alpha", {
    project: "shop",
    branch: "feature/alpha",
    worktreePath: "/work/shop/.worktrees/alpha",
  });
  addThread(ctx, "Beta", { project: "shop", branch: "main" });
  addThread(ctx, "Gamma", { project: "shop" });
  addThread(ctx, "Fix login redirect", { project: "shop" });
  addThread(ctx, "Login docs", { project: "docs" });
  addThread(ctx, "Write guide", { project: "docs" });
});

step("a connected environment with the projects {string} and {string}", (ctx: World, a, b) => {
  addProject(ctx, a);
  addProject(ctx, b);
  addThread(ctx, `Tune ${a}`, { project: a });
  addThread(ctx, `Draft ${b}`, { project: b });
});

step(
  "a connected environment with the thread {string} on the branch {string} in the project {string}",
  (ctx: ThreadsWorld, title: string, branch: string, project: string) => {
    addThread(ctx, title, { project, branch });
    ctx.subject = title;
  },
);

step(
  "a connected environment with the idle thread {string} in the project {string}",
  (ctx: ThreadsWorld, title: string, project: string) => {
    addThread(ctx, title, { project });
    ctx.subject = title;
  },
);

step(
  "a connected environment with the thread {string} in the project {string}",
  (ctx: ThreadsWorld, title: string, project: string) => {
    addThread(ctx, title, { project });
    ctx.subject = title;
  },
);

step(
  "a connected environment with the threads {string} and {string} in the project {string}",
  (ctx: World, a: string, b: string, project: string) => {
    addThread(ctx, a, { project });
    addThread(ctx, b, { project });
  },
);

step("the project {string} has the thread {string}", (ctx: World, project: string, title) => {
  addThread(ctx, title, { project });
});

// --- Looking at the list ----------------------------------------------------

step("the user looks at the thread list", async (ctx: World) => {
  await ui(ctx);
});

step("the first snapshot arrives", async (ctx: World) => {
  await ui(ctx);
});

step("the first thread in the list is selected and open", async (ctx: World) => {
  const first = threadRows(ctx)[0]!;
  expect(first.selected).toBe(true);
  expect(sidebar(ctx).activeThreadKey).toBe(first.key);
  expect(ctx.host!.state.get("page")).toMatchObject({ kind: "thread", key: first.key });
});

step("the status line reports how many projects were loaded", async (ctx: World) => {
  const count = env(ctx).projects.length;
  expect(statusText(ctx)).toContain(`${count} project(s)`);
  expect(await snapshot(ctx)).toContain(`${count} project(s)`);
});

step(
  "threads were created in the order {string}, {string}, {string}",
  async (ctx: ThreadsWorld, a: string, b: string, c: string) => {
    const created = [a, b, c].map((title) => threadNamed(ctx, title).createdAt);
    expect(created).toEqual(created.toSorted());
    await ui(ctx);
    ctx.order = listedTitles(ctx);
  },
);

step("{string} receives a new message", async (ctx: World, title: string) => {
  await ui(ctx);
  change(ctx, () => {
    const thread = threadNamed(ctx, title);
    thread.latestUserMessageAt = iso(now(ctx));
    thread.updatedAt = iso(now(ctx));
    thread.session = { status: "running" };
  });
  await flush(ctx);
});

step("the thread list order does not change", (ctx: ThreadsWorld) => {
  expect(listedTitles(ctx)).toEqual(ctx.order!);
});

step("{string} was created before {string}", (ctx: World, first: string, second: string) => {
  addThread(ctx, first);
  addThread(ctx, second);
});

step("{string} is listed above {string}", async (ctx: World, upper: string, lower: string) => {
  const titles = listedTitles(ctx);
  expect(titles.indexOf(upper)).toBeGreaterThanOrEqual(0);
  expect(titles.indexOf(upper)).toBeLessThan(titles.indexOf(lower));
  const top = await findOnScreen(ctx, upper);
  const bottom = await findOnScreen(ctx, lower);
  expect(top!.y).toBeLessThan(bottom!.y);
});

// --- Shelves ----------------------------------------------------------------

step("active, snoozed and settled threads", (ctx: World) => {
  addThread(ctx, "Nap time", snoozeFields(ctx));
  addThread(ctx, "Shipped", settledFields(ctx));
});

step(
  "the list shows the active threads, then the snoozed shelf, then the settled shelf",
  async (ctx: World) => {
    await ui(ctx);
    const order = sidebar(ctx).rows.map((row) =>
      row.kind === "thread"
        ? row.thread.section
        : `${row.kind}:${"section" in row ? row.section : ""}`,
    );
    const firstShelf = order.indexOf("section:snoozed");
    expect(order.slice(0, firstShelf).every((entry) => entry === "active")).toBe(true);
    expect(firstShelf).toBeGreaterThan(0);
    expect(order.indexOf("section:settled")).toBeGreaterThan(firstShelf);
    const screen = await snapshot(ctx);
    expect(screen.indexOf("Gamma")).toBeLessThan(screen.indexOf("Snoozed"));
    expect(screen.indexOf("Snoozed")).toBeLessThan(screen.indexOf("Settled"));
  },
);

step(
  /^the (snoozed|settled) (?:shelf|section) is (collapsed|expanded)$/,
  async (ctx: World, section, wanted) => {
    // "Searching opens collapsed shelves" looks for the snoozed "cart" thread.
    const title = section === "snoozed" ? "Fix cart totals" : "Settled away";
    if (!env(ctx).threads.some((thread) => thread.title === title)) {
      addThread(ctx, title, section === "snoozed" ? snoozeFields(ctx) : settledFields(ctx));
    }
    await ui(ctx);
    const header = sidebar(ctx).rows.find(
      (row) => row.kind === "section" && row.section === section,
    );
    if (header?.kind === "section" && header.expanded !== (wanted === "expanded")) {
      ctx.host!.dispatch("sidebar.section.toggle", { section });
      await flush(ctx);
    }
  },
);

step("the selected thread is snoozed", async (ctx: ThreadsWorld) => {
  await selectThread(ctx, "Beta");
  change(ctx, () => Object.assign(threadNamed(ctx, "Beta"), snoozeFields(ctx)));
  await flush(ctx);
  ctx.subject = "Beta";
});

step("the selected thread is still shown in the list", async (ctx: ThreadsWorld) => {
  const row = listedRow(ctx, ctx.subject!);
  expect(row?.selected).toBe(true);
  expect(await snapshot(ctx)).toContain(ctx.subject!);
});

step(/^the user (collapses|expands) the settled section$/, async (ctx: World, verb: string) => {
  await ui(ctx);
  await clickText(ctx, verb === "collapses" ? "▾ Settled" : "▸ Settled");
});

step("its threads are hidden", async (ctx: World) => {
  const screen = await snapshot(ctx);
  expect(screen).not.toContain("Settled away");
});

step("the section shows how many threads it holds", async (ctx: World) => {
  const count = env(ctx).threads.filter((thread) => thread.settledOverride === "settled").length;
  expect(await snapshot(ctx)).toContain(`Settled (${count})`);
});

step("its threads are shown again", async (ctx: World & { hidden?: string[] }) => {
  // The settled shelf's thread, or those a step says a closed folder hid.
  const screen = await snapshot(ctx);
  for (const title of ctx.hidden ?? ["Settled away"]) expect(screen).toContain(title);
});

step("the user has selected a settled thread", async (ctx: ThreadsWorld) => {
  addThread(ctx, "Settled away", settledFields(ctx));
  addThread(ctx, "Settled picked", settledFields(ctx, 2 * HOUR_MS));
  await selectThread(ctx, "Settled picked");
  ctx.subject = "Settled picked";
});

step("the selected thread is still shown", async (ctx: ThreadsWorld) => {
  expect(await snapshot(ctx)).not.toContain("Settled away");
  const row = listedRow(ctx, ctx.subject!);
  expect(row?.selected).toBe(true);
  expect(await snapshot(ctx)).toContain(ctx.subject!);
});

function addSettled(ctx: World, count: number): void {
  for (let i = 1; i <= count; i += 1) {
    const title = `Settled ${String(i).padStart(2, "0")}`;
    addThread(ctx, title, settledFields(ctx, i * HOUR_MS));
  }
}

step("there are {int} settled threads", (ctx: World, count: number) => addSettled(ctx, count));
step("more settled threads than the shelf shows at first", (ctx: World) => addSettled(ctx, 15));

// Threads a plugin settles as it finishes them, as the code-review plugin does.
step("{int} settled threads a plugin started", (ctx: World, count: number) => {
  for (let i = 1; i <= count; i += 1) {
    addThread(ctx, `Review ${i}`, {
      ...settledFields(ctx, i * 30 * 60_000),
      plugin: { id: "code-review", kind: "review", listed: true },
    });
  }
});

const settledTitles = (ctx: World) =>
  threadRows(ctx)
    .filter((row) => row.thread.section === "settled")
    .map((row) => row.thread.title);

step("{int} settled threads are shown", async (ctx: World, count: number) => {
  await ui(ctx);
  expect(settledTitles(ctx)).toHaveLength(count);
});

step("the settled section counts {int} threads", async (ctx: World, count: number) => {
  // What its header reads once folded ("Settled (3)").
  await ui(ctx);
  const header = sidebar(ctx).rows.find(
    (row) => row.kind === "section" && row.section === "settled",
  );
  expect(header?.kind === "section" ? header.count : null).toBe(count);
});

step("{string} is among the settled threads", async (ctx: World, title: string) => {
  await ui(ctx);
  expect(settledTitles(ctx)).toContain(title);
  expect(await snapshot(ctx)).toContain(title);
});

step(/^the user turns (on|off) "Show plugin threads in Settled"$/, (ctx: World, turn) =>
  chooseCommand(
    ctx,
    turn === "on" ? "Show plugin threads in Settled" : "Hide plugin threads from Settled",
  ),
);

// Another client writes the MC's setting, and the MC pushes its settings to this one.
step(
  /^"Show plugin threads in Settled" is turned (on|off) on another device$/,
  async (ctx: World, turn) => {
    // The client is running and connected before another device changes anything.
    await ui(ctx);
    const fake = ctx.fake!;
    fake.server.settings = {
      ...fake.server.settings,
      sidebarShowSettledPluginThreads: turn === "on",
    };
    fake.settings.emitServerSettings(fake.server.settings);
  },
);

step("the user looks at the settled section", async (ctx: World) => {
  await ui(ctx);
});

step("the first {int} settled threads are shown", async (ctx: World, count: number) => {
  const settled = threadRows(ctx).filter((row) => row.thread.section === "settled");
  expect(settled.map((row) => row.thread.title)).toEqual(
    Array.from({ length: count }, (_, i) => `Settled ${String(i + 1).padStart(2, "0")}`),
  );
  expect(await snapshot(ctx)).not.toContain(`Settled ${String(count + 1).padStart(2, "0")}`);
});

step("the user shows more settled threads", async (ctx: World) => {
  // A page of 25 at a time, which the row says.
  await clickText(ctx, "Show 25 more");
});

step("the user selects a settled thread beyond the first page", async (ctx: ThreadsWorld) => {
  // Find it with the filter, then clear the filter: the selection stays.
  await filterBy(ctx, "Settled 13");
  expect(sidebar(ctx).activeThreadKey).toBe(listedRow(ctx, "Settled 13")!.key);
  await pressKey(ctx, "Esc");
  await flush(ctx);
  ctx.subject = "Settled 13";
});

step("the shelf shows enough pages to keep that thread visible", async (ctx: ThreadsWorld) => {
  expect(sidebar(ctx).filter).toBe("");
  expect(listedRow(ctx, ctx.subject!)?.selected).toBe(true);
  expect(await snapshot(ctx)).toContain(ctx.subject!);
});

step("a thread snoozed until 10:00", (ctx: ThreadsWorld) => {
  const wake = new Date(ctx.nowMs!);
  wake.setHours(10, 0, 0, 0);
  ctx.nowMs = wake.getTime() - 60_000;
  addThread(ctx, "Wake me", snoozeFields(ctx, wake.getTime()));
  ctx.subject = "Wake me";
});

step("the clock reaches 10:00", async (ctx: ThreadsWorld) => {
  await ui(ctx);
  // Still asleep (the snoozed shelf starts collapsed, so it may be unlisted).
  expect(listedRow(ctx, ctx.subject!)?.thread.section).not.toBe("active");
  ctx.nowMs = ctx.nowMs! + 60_000;
  await advance(ctx, 60_000);
  await flush(ctx);
});

step(
  "the thread moves to the active threads without the user doing anything",
  async (ctx: ThreadsWorld) => {
    await expectSection(ctx, ctx.subject!, "active");
    expect(ctx.fake!.calls).toEqual([]);
  },
);

// --- Scope and filter -------------------------------------------------------

step(
  /^the user scopes the thread list to (?:the project )?"([^"]*)"$/,
  async (ctx: World, project) => {
    await runCommand(ctx, `Show project ${project}`);
  },
);

step("the thread list is scoped to {string}", async (ctx: World, project: string) => {
  await runCommand(ctx, `Show project ${project}`);
});

step("the user scopes the thread list to all projects", async (ctx: World) => {
  await runCommand(ctx, "Show all projects");
});

async function expectOnlyFrom(ctx: World, project: string, match = ""): Promise<void> {
  const projectId = projectNamed(ctx, project).id;
  const expected = env(ctx)
    .threads.filter(
      (thread) =>
        thread.projectId === projectId && thread.title.toLowerCase().includes(match.toLowerCase()),
    )
    .map((thread) => thread.title);
  expect(expected.length).toBeGreaterThan(0);
  expect(listedTitles(ctx).toSorted()).toEqual(expected.toSorted());
  const screen = await snapshot(ctx);
  expect(screen).toContain(`Project ${project}`);
  for (const other of env(ctx).threads.filter((thread) => !expected.includes(thread.title))) {
    expect(screen).not.toContain(other.title);
  }
}

step(/^only threads (?:in|from) "([^"]*)" are listed$/, (ctx: World, project) =>
  expectOnlyFrom(ctx, project),
);

step(
  "only threads in {string} whose title matches {string} are listed",
  (ctx: World, project: string, query: string) => expectOnlyFrom(ctx, project, query),
);

step("threads from {string} and {string} are listed", async (ctx: World, a: string, b: string) => {
  const projects = new Set(threadRows(ctx).map((row) => row.thread.projectName));
  expect([...projects].toSorted()).toEqual([a, b].toSorted());
  expect(sidebar(ctx).scopeProjectKey).toBeNull();
});

step(
  /^the user (?:filters|is filtering) (?:the thread list|the list|threads) by "([^"]*)"$/,
  (ctx: World, query) => filterBy(ctx, query),
);

step("the thread list is filtered by {string}", async (ctx: World, query: string) => {
  await filterBy(ctx, query);
});

step("the user clears the filter", async (ctx: World) => {
  await pressKey(ctx, "Ctrl+F");
  await pressKey(ctx, "Esc");
  await flush(ctx);
});

step("the search shows the active query", async (ctx: World) => {
  expect(findObject(ctx, "sidebarFilter").get("text")).toBe(sidebar(ctx).filter);
  expect(await snapshot(ctx)).toContain(sidebar(ctx).filter);
});

step("the filter is cleared and every thread is listed again", async (ctx: World) => {
  expect(sidebar(ctx).filter).toBe("");
  expect(findObject(ctx, "sidebarFilter").get("text")).toBe("");
  expect(listedTitles(ctx).toSorted()).toEqual(
    env(ctx)
      .threads.map((t) => t.title)
      .toSorted(),
  );
});

/** The threads in the sidebar, or the projects of the Projects settings page open over it. */
step("only {string} is listed", async (ctx: World, title: string) => {
  if (sectionState(ctx).open) {
    expect(listedProjects(ctx).map((name) => name.split(" · ")[0]!)).toEqual([title]);
    return;
  }
  expect(listedTitles(ctx)).toEqual([title]);
});

/**
 * A thread in the sidebar, or a row of the palette, folder browser, picker (a branch) or settings
 * page open over it.
 */
step("{string} is listed", async (ctx: World, name: string) => {
  const picker = select(ctx);
  const folders = ctx.host!.state.get("addProject") as TuiAddProjectState;
  if (folders.open) {
    expect(folders.rows.map((row) => row.title)).toContain(name);
  } else if (palette(ctx).open) {
    expect(palette(ctx).commands.map((command) => command.title)).toContain(name);
  } else if (picker.open) {
    expect(picker.options.map((option) => option.label)).toContain(name);
  } else if (sectionState(ctx).open) {
    expect(sectionState(ctx).rows.some((row) => row.selectable && row.text.includes(name))).toBe(
      true,
    );
  } else return expectListed(ctx, name);
  expect(await snapshot(ctx)).toContain(name);
});

/** Threads in the sidebar, or rows of the open settings page. */
step("{string} and {string} are listed", async (ctx: World, a: string, b: string) => {
  const page = sectionState(ctx);
  if (page.open) {
    const screen = await settle(ctx);
    for (const name of [a, b]) {
      expect(page.rows.some((row) => row.selectable && row.text.includes(name))).toBe(true);
      expect(screen).toContain(name);
    }
    return;
  }
  await expectListed(ctx, a);
  await expectListed(ctx, b);
});

step("matching snoozed threads are shown", async (ctx: World) => {
  expect(listedRow(ctx, "Fix cart totals")?.thread.section).toBe("snoozed");
  expect(await snapshot(ctx)).toContain("Fix cart totals");
});

// The snoozed thread "Searching opens collapsed shelves" looks for.
step("the snoozed section holds {string}", (ctx: World, title: string) => {
  addThread(ctx, title, snoozeFields(ctx));
});

// --- Selection --------------------------------------------------------------

step("the thread {string} is selected", (ctx: World, title: string) => selectThread(ctx, title));

// A thread in the list, or one of the shell's tabs once a plugin adds a page
// (plugins/plugin-contributions.feature).
step("{string} is selected", (ctx: World, title: string) => {
  const tabs = ctx.host?.state.get("pluginTabs") as TuiPluginTabsState | undefined;
  if (
    tabs &&
    tabs.tabs.length > 0 &&
    (title === "Threads" || tabs.tabs.some((tab) => tab.title === title))
  ) {
    expect(tabs.tabs.find((tab) => tab.key === tabs.selected)?.title ?? "Threads").toBe(title);
    return;
  }
  expect(sidebar(ctx).activeThreadKey).toBe(listedRow(ctx, title)!.key);
});

step("more threads than fit on screen", (ctx: World) => {
  for (let i = 1; i <= 50; i += 1) addThread(ctx, `Backlog ${String(i).padStart(2, "0")}`);
});

step("the user moves to the next thread past the bottom edge", async (ctx: World) => {
  await ui(ctx);
  const visible = threadRows(ctx, sidebar(ctx).visibleRows).length;
  const firstSelected = threadRows(ctx).findIndex((row) => row.selected);
  for (let i = firstSelected; i < visible; i += 1) await pressKey(ctx, "Alt+Down");
  await flush(ctx);
});

step("the list scrolls to keep the selected thread in view", async (ctx: World) => {
  const state = sidebar(ctx);
  expect(state.scrollTop).toBeGreaterThan(0);
  const selected = state.visibleRows.findIndex((row) => "selected" in row && row.selected);
  expect(selected).toBe(state.visibleRows.length - 1);
  const title = (state.visibleRows[selected] as { thread: { title: string } }).thread.title;
  const { y } = rowPosition(ctx, title);
  expect((await snapshot(ctx)).split("\n")[y]).toContain(title);
});

step("the first project is expanded", async (ctx: World) => {
  // The list is flat: every project's threads are already listed.
  await ui(ctx);
  expect(sidebar(ctx).rows.some((row) => row.kind === "section")).toBe(false);
});

step("the second visible thread is selected", (ctx: World) => {
  const second = threadRows(ctx, sidebar(ctx).visibleRows)[1]!;
  expect(second.selected).toBe(true);
  expect(sidebar(ctx).activeThreadKey).toBe(second.key);
});

// --- Context menu -----------------------------------------------------------

const CONDITIONS: Record<string, (ctx: World) => Partial<EnvThread> | void> = {
  "has no workspace folder": (ctx) => {
    // A project the client knows no folder for.
    addProject(ctx, "scratch").workspaceRoot = "";
    return {};
  },
  "has a workspace folder": () => ({ worktreePath: "/work/shop/.worktrees/target" }),
  "has no branch": () => ({ branch: null }),
  'is on the branch "fix/login"': () => ({ branch: "fix/login" }),
  "is running a turn": () => ({ session: { status: "running" } }),
  "is idle": () => ({ session: null }),
  "is on a server without settlement": (ctx) => {
    env(ctx).settlement = false;
  },
};

const escapeRegExp = (text: string) => text.replace(/[.*+?^${}()|[\]\\/]/g, "\\$&");

step(
  new RegExp(`^a thread that (${Object.keys(CONDITIONS).map(escapeRegExp).join("|")})$`),
  (ctx: ThreadsWorld, condition: string) => {
    const apply = CONDITIONS[condition]!;
    const fields = apply(ctx) ?? {};
    addThread(ctx, "Target", {
      ...(condition === "has no workspace folder" ? { project: "scratch" } : {}),
      ...fields,
    });
    ctx.subject = "Target";
  },
);

step(/^the user opens (?:its context menu|the thread's menu)$/, async (ctx: ThreadsWorld) => {
  await openMenu(ctx, ctx.subject!);
});

step(/^the user (?:opens|opened) the menu for "([^"]*)"$/, async (ctx: World, title: string) => {
  await openMenu(ctx, title);
});

// search.feature: find works on the open thread only, never from the list's menu.
step("the user opens a thread's menu in the sidebar", async (ctx: World) => {
  await openMenu(ctx, "Fix OAuth loop");
});

step("it does not offer {string}", async (ctx: World, label: string) => {
  const menu = contextMenu(ctx)!;
  expect(menu.items.map((item) => item.label)).not.toContain(label);
  expect(await snapshot(ctx)).not.toContain(label);
});

// keymap.feature: the menu's keys, on a thread with or without a workspace folder.
async function openTargetMenu(ctx: ThreadsWorld, workspace: boolean): Promise<void> {
  if (!workspace) addProject(ctx, "scratch").workspaceRoot = "";
  addThread(ctx, "Target", workspace ? {} : { project: "scratch" });
  ctx.subject = "Target";
  await openMenu(ctx, "Target");
  expect(ctx.host!.state.get("mode")).toBe("contextMenu");
}
step("the thread context menu is open", (ctx: ThreadsWorld) => openTargetMenu(ctx, true));
step("the thread context menu is open for a thread with no workspace", (ctx: ThreadsWorld) =>
  openTargetMenu(ctx, false),
);

const highlighted = (ctx: World) => {
  const menu = contextMenu(ctx)!;
  const row = menu.rows.find((candidate) => candidate.kind === "item" && candidate.selected);
  expect(row && row.kind === "item" ? row.label : null).toBe(menu.items[menu.selectedIndex]!.label);
  return menu.items[menu.selectedIndex]!.label;
};

// The menu opens on "Settle thread": the next enabled item is "Auto-settle
// behavior…", and the previous one wraps to "Delete" at the bottom.
step(/^the (next|previous) enabled item is highlighted$/, async (ctx: World, which: string) => {
  await flush(ctx);
  expect(highlighted(ctx)).toBe(which === "next" ? "Auto-settle behavior…" : "Delete");
});

step(
  "the user moves down past the last item",
  async (ctx: ThreadsWorld & { highlights?: string[] }) => {
    const last = contextMenu(ctx)!.items.length - 1;
    ctx.highlights = [highlighted(ctx)];
    for (let guard = 0; guard <= last && contextMenu(ctx)!.selectedIndex !== last; guard += 1) {
      await pressKey(ctx, "Down");
      ctx.highlights.push(highlighted(ctx));
    }
    expect(contextMenu(ctx)!.selectedIndex).toBe(last);
    await pressKey(ctx, "Down");
    ctx.highlights.push(highlighted(ctx));
  },
);

step("the highlight wraps to the first item", (ctx: World) => {
  expect(contextMenu(ctx)!.selectedIndex).toBe(0);
  expect(highlighted(ctx)).toBe(contextMenu(ctx)!.items[0]!.label);
});

step(
  "{string} is never highlighted",
  (ctx: ThreadsWorld & { highlights?: string[] }, label: string) => {
    expect(contextMenu(ctx)!.items.map((item) => item.label)).toContain(label);
    expect(ctx.highlights).toContain("Delete");
    expect(ctx.highlights).not.toContain(label);
  },
);

step(/^"([^"]*)" is (enabled|disabled|absent)$/, async (ctx: World, label, availability) => {
  // "code-review" is disabled: a plugin of the MC (plugins/plugin-contributions.feature).
  if (availability === "disabled" && hasMcPlugins(ctx)) {
    turnedOff(ctx, label);
    return republish(ctx);
  }
  const item = contextMenu(ctx)!.items.find((candidate) => candidate.label === label);
  const screen = await snapshot(ctx);
  if (availability === "absent") {
    expect(item).toBeUndefined();
    expect(screen).not.toContain(label);
    return;
  }
  expect(item).toBeDefined();
  expect(item!.disabled === true).toBe(availability === "disabled");
  expect(screen).toContain(label);
});

step("a thread near the bottom right of the terminal", async (ctx: ThreadsWorld) => {
  for (let i = 1; i <= 40; i += 1) addThread(ctx, `Filler ${String(i).padStart(2, "0")}`);
  await resize(ctx, 70, 30);
  await ui(ctx);
  // On a narrow terminal the list opens across the whole width.
  await pressKey(ctx, "Ctrl+F");
  // The last thread whose title line is on screen (a card may be cut at the bottom).
  const onScreen = new Set(sidebar(ctx).lines.map((line) => line.key));
  // Every card's title is its first line.
  const rows = threadRows(ctx, sidebar(ctx).visibleRows).filter((row) =>
    sidebar(ctx).lines.some((line) => line.key === row.key && line.part === 0),
  );
  const last = rows.at(-1);
  if (!last || !onScreen.has(last.key)) throw new Error("no thread is on screen");
  ctx.subject = last.thread.title;
});

step("the user opens its context menu at the bottom right", async (ctx: ThreadsWorld) => {
  const { y } = rowPosition(ctx, ctx.subject!);
  await rightClick(ctx, { x: ctx.columns! - 2, y });
});

step("the whole menu is drawn inside the terminal", async (ctx: World) => {
  const menu = contextMenu(ctx)!;
  expect(menu).not.toBeNull();
  expect(menu.x).toBeGreaterThanOrEqual(0);
  expect(menu.y).toBeGreaterThanOrEqual(0);
  expect(menu.x + menu.width).toBeLessThanOrEqual(ctx.columns!);
  expect(menu.y + menu.height).toBeLessThanOrEqual(ctx.rows!);
  const box = geometry(findObject(ctx, "contextMenu"));
  expect(box).toMatchObject({ visible: true, width: menu.width, height: menu.height });
  const screen = (await snapshot(ctx)).split("\n");
  expect(screen.findIndex((line) => line.includes("Delete"))).toBe(menu.y + menu.height - 2);
});

step("the user long-presses {string}", async (ctx: World, title: string) => {
  await ui(ctx);
  const at = rowPosition(ctx, title);
  await ctx.app!.mockMouse.pressDown(at.x, at.y);
  await ctx.app!.renderOnce();
  await advance(ctx, 500);
  await ctx.app!.mockMouse.release(at.x, at.y);
  await flush(ctx);
});

step(
  /^the (?:menu for|actions for) "([^"]*)" (?:opens|are offered)$/,
  async (ctx: World, title) => {
    const menu = contextMenu(ctx);
    expect(menu?.threadKey).toBe(listedRow(ctx, title)!.key);
    const screen = await snapshot(ctx);
    for (const label of [
      "Rename thread",
      "Copy path",
      "Copy thread ID",
      "Archive thread",
      "Delete",
    ]) {
      expect(menu!.items.map((item) => item.label)).toContain(label);
      expect(screen).toContain(label);
    }
  },
);

step("{string} has no workspace path", (ctx: World, title: string) => {
  const thread = threadNamed(ctx, title);
  thread.worktreePath = null;
  env(ctx).projects.find((project) => project.id === thread.projectId)!.workspaceRoot = "";
});

step("copying the path is unavailable", (ctx: World) => {
  expect(contextMenu(ctx)!.items.find((item) => item.label === "Copy path")?.disabled).toBe(true);
});

step(/^archiving is unavailable$/, (ctx: World) => {
  expect(contextMenu(ctx)!.items.find((item) => item.id === "archive")?.disabled).toBe(true);
});

// --- Copy -------------------------------------------------------------------

step("the user chooses {string} for a thread", async (ctx: ThreadsWorld, item: string) => {
  ctx.subject = "Alpha";
  await fromMenu(ctx, "Alpha", item);
});

const COPY_ITEMS: Record<string, string> = {
  path: "Copy path",
  branch: "Copy branch",
  "thread id": "Copy thread ID",
  "thread ID": "Copy thread ID",
};

step(
  /^the user copies the (path|branch|thread id|thread ID) of "([^"]*)"$/,
  async (ctx: ThreadsWorld, detail, title) => {
    ctx.subject = title;
    await fromMenu(ctx, title, COPY_ITEMS[detail]!);
  },
);

function workspaceOf(ctx: World, thread: EnvThread): string {
  return (
    thread.worktreePath ??
    env(ctx).projects.find((project) => project.id === thread.projectId)!.workspaceRoot
  );
}

async function expectClipboard(ctx: World, value: string): Promise<void> {
  expect(ctx.clipboard!.at(-1)).toBe(value);
  expect(statusKind(ctx)).toBe("success");
}

step(
  /^the clipboard holds the thread's (workspace folder|workspace path|branch name|thread id)$/,
  (ctx: ThreadsWorld, fact: string) => {
    const thread = threadNamed(ctx, ctx.subject!);
    const value =
      fact === "branch name"
        ? thread.branch!
        : fact === "thread id"
          ? thread.id
          : workspaceOf(ctx, thread);
    return expectClipboard(ctx, value);
  },
);

step('the user runs "Copy thread link" for {string}', async (ctx: ThreadsWorld, title: string) => {
  ctx.subject = title;
  await fromMenu(ctx, title, "Copy thread link");
});

step(
  "the clipboard holds the link to {string} by its environment and id",
  (ctx: World, title: string) =>
    expectClipboard(ctx, `hal-c2://thread/${ENVIRONMENT_ID}/${threadNamed(ctx, title).id}`),
);

step("the clipboard holds the id of {string}", (ctx: World, title: string) =>
  expectClipboard(ctx, threadNamed(ctx, title).id),
);

step("the clipboard holds {string}", (ctx: World, value: string) => expectClipboard(ctx, value));

// --- Copying a thread as a reference ------------------------------------------

const PR_URL = "https://github.com/acme/shop/pull/42";
const referenceTo = (ctx: World, title: string) =>
  `[${title}](hal-c2://thread/${ENVIRONMENT_ID}/${threadNamed(ctx, title).id})`;

step("the user copies the thread {string} from its menu", async (ctx: World, title: string) => {
  await fromMenu(ctx, title, "Copy thread");
  await expectClipboard(ctx, referenceTo(ctx, title));
});

step("the user pastes into a draft", async (ctx: World) => {
  await pressKey(ctx, "Ctrl+N");
  await settle(ctx);
  await typeText(ctx, "Do the same here");
  await paste(ctx, ctx.clipboard!.at(-1)!);
  await settle(ctx);
});

step("the draft references {string}", async (ctx: World, title: string) => {
  const { id } = threadNamed(ctx, title);
  const record = { kind: "thread", environmentId: ENVIRONMENT_ID, threadId: id, title };
  const chips = () =>
    (ctx.host!.state.get("composer") as TuiComposerState).contexts.map(({ label }) => label);
  // It is the message's context, not text, and the agent gets it with the message.
  expect(chips()).toEqual([title]);
  expect(await snapshot(ctx)).toContain(title);
  expect(findObject(ctx, "composerInput").get("text")).toBe("Do the same here");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(callsTo(ctx, "createThread").at(-1)?.args[0]).toMatchObject({
    title: "Do the same here",
    firstMessage: expect.stringMatching(/^Do the same here\n\n\[.*Tidy logs.*\]\(/),
    context: { version: 1, records: [record] },
  });

  // A reply takes one the same way, once however often it is pasted.
  addThread(ctx, "Fix checkout");
  change(ctx, () => {});
  await flush(ctx);
  await selectThread(ctx, "Fix checkout");
  const { id: open, projectId } = threadNamed(ctx, "Fix checkout");
  ctx.fake!.emitThread({ ...thread(), id: open, projectId, title: "Fix checkout" } as never);
  await settle(ctx);
  for (let i = 0; i < 2; i += 1) await paste(ctx, referenceTo(ctx, title));
  await settle(ctx);
  expect(chips()).toEqual([title]);
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(JSON.stringify(callsTo(ctx, "sendReply").at(-1)?.args)).toContain(`"threadId":"${id}"`);
});

step("the user is looking at {string}, which has no pull request", async (ctx: World, title) => {
  await selectThread(ctx, title);
  await settle(ctx);
});

step("the user is looking at {string}, which links a pull request", async (ctx: World, title) => {
  const link = (url: string, source: string) => ({
    ...{ host: "github.com", repository: "acme/shop", number: 42, url, source },
    ...{ linkedAt: "2026-01-01T00:00:00.000Z", stack: null, snapshot: null, notify: [] },
  });
  // One the user dismissed is not the thread's any more.
  Object.assign(threadNamed(ctx, title), {
    pullRequests: [link(PR_URL, "agent"), link(`${PR_URL}3`, "stack-dismissed")],
  });
  change(ctx, () => {});
  await selectThread(ctx, title);
  await settle(ctx);
});

step("the user presses the copy-thread key", async (ctx: World) => {
  await pressKey(ctx, "Alt+c");
  await settle(ctx);
});

step('the user runs "Copy thread" from the palette', (ctx: World) =>
  chooseCommand(ctx, "Copy thread"),
);

step("the clipboard holds a reference to {string}", (ctx: World, title: string) =>
  expectClipboard(ctx, referenceTo(ctx, title)),
);

step("the clipboard holds the pull request's link", (ctx: World) => expectClipboard(ctx, PR_URL));

// --- Rename -----------------------------------------------------------------

step(/^the user renames (?:the thread )?"([^"]*)" to "([^"]*)"$/, (ctx: World, title, next) =>
  rename(ctx, title, next),
);

step("the user renames {string} to an empty title", (ctx: World, title: string) =>
  rename(ctx, title, ""),
);

step("the thread is listed as {string}", async (ctx: World, title: string) => {
  await expectListed(ctx, title);
});

step("every connected client shows the new title", (ctx: ThreadsWorld) => {
  const [call] = callsTo(ctx, "renameThread");
  expect(call).toBeDefined();
  // The environment holds the new title, so every client's snapshot carries it.
  const renamed = env(ctx).threads.find((thread) => thread.id === call!.args[0]);
  expect(renamed?.title).toBe(call!.args[1] as string);
});

step("the user is renaming the thread {string}", async (ctx: World, title: string) => {
  await fromMenu(ctx, title, "Rename thread");
  expect(overlay(ctx)).toMatchObject({ kind: "rename", title });
  expect(findObject(ctx, "renameInput").get("text")).toBe(title);
});

step(/^the (?:thread is still called|title stays) "([^"]*)"$/, async (ctx: World, title) => {
  expect(overlay(ctx)).toBeNull();
  expect(callsTo(ctx, "renameThread")).toEqual([]);
  await expectListed(ctx, title);
});

step("the user started renaming {string} in the header", async (ctx: World, title: string) => {
  addThread(ctx, title);
  addThread(ctx, "Other work");
  await ui(ctx);
  await selectThread(ctx, title);
  // The header stands once the thread's own snapshot is in.
  const { id, projectId } = threadNamed(ctx, title);
  ctx.fake!.emitThread({ ...thread(), id, projectId, title } as never);
  await flush(ctx);
  const header = rectOf(ctx, "conversationTitle");
  await click(ctx, { x: header.x + 1, y: header.y });
  await chooseMenuItem(ctx, "Rename thread");
  expect(findObject(ctx, "renameInput").get("text")).toBe(title);
});

step("the thread was renamed to {string} on another device", async (ctx: World, title: string) => {
  const open = (overlay(ctx) as { title: string }).title;
  change(ctx, () => Object.assign(threadNamed(ctx, open), { title }));
  await flush(ctx);
});

step(/^the user (clicks away|presses Enter) without typing$/, async (ctx: World, leaves) => {
  if (leaves === "clicks away") await selectThread(ctx, "Other work");
  else await pressKey(ctx, "Enter");
  await flush(ctx);
});

step("the thread keeps the title {string}", async (ctx: World, title: string) => {
  // The prompt is gone, and it wrote nothing on its way out.
  expect(findObject(ctx, "renameInput").get("visible")).toBe(false);
  expect(callsTo(ctx, "renameThread")).toEqual([]);
  await expectListed(ctx, title);
});

// --- Settle -----------------------------------------------------------------

step("the server supports settling threads", (ctx: World) => {
  env(ctx).settlement = true;
});

step(/^the user settles (?:the thread )?"([^"]*)"$/, (ctx: World, title) =>
  fromMenu(ctx, title, "Settle thread"),
);

step("the user un-settles {string}", (ctx: World, title: string) =>
  fromMenu(ctx, title, "Un-settle thread"),
);

step("the user settles {string} from the command palette", async (ctx: World, title: string) => {
  await selectThread(ctx, title);
  await runCommand(ctx, "Settle thread");
});

step(/^(?:the thread )?"([^"]*)" is settled$/, (ctx: World, title) => {
  Object.assign(threadNamed(ctx, title), settledFields(ctx));
});

step(/^"([^"]*)" moves to the settled (?:shelf|section)$/, async (ctx: World, title) => {
  expect(callsTo(ctx, "settleThread")).toHaveLength(1);
  await expectSection(ctx, title, "settled");
});

step(/^"([^"]*)" returns to (?:the top of )?the active threads$/, async (ctx: World, title) => {
  await expectSection(ctx, title, "active");
  expect(callsTo(ctx, "unsettleThread")).toHaveLength(1);
  expect(threadRows(ctx)[0]?.thread.title).toBe(
    threadRows(ctx).find((row) => row.thread.section === "active")!.thread.title,
  );
});

step("the thread {string} is waiting on an approval", (ctx: World, title: string) => {
  threadNamed(ctx, title).hasPendingApprovals = true;
});

step("the environment rejects the settle", (ctx: World) => {
  env(ctx).settleError = "Thread has unfinished work";
});

step("{string} stays active", async (ctx: World, title: string) => {
  await expectSection(ctx, title, "active");
});

step("the status line shows the server's reason as an error", (ctx: World) => {
  expect(statusKind(ctx)).toBe("error");
  expect(statusText(ctx)).toContain("Thread needs attention before it can be settled");
});

step("the status line reports that the settle failed and why", async (ctx: World) => {
  expect(statusKind(ctx)).toBe("error");
  expect(statusText(ctx)).toBe("Settle failed: Thread has unfinished work");
  expect(await snapshot(ctx)).toContain("Settle failed");
});

step("{string} is linked to a pull request", (ctx: World, title: string) => {
  threadNamed(ctx, title).linkedPullRequest = {
    number: 42,
    url: "https://github.com/acme/shop/pull/42",
    state: "open",
  };
});

step("the pull request is merged on GitHub", async (ctx: ThreadsWorld) => {
  await ui(ctx);
  // The server projects auto-settle into the snapshot.
  change(ctx, () => Object.assign(threadNamed(ctx, ctx.subject!), settledFields(ctx, 0)));
  await flush(ctx);
});

step(
  "{string} moves to the settled section without the user settling it",
  async (ctx: World, title: string) => {
    await expectSection(ctx, title, "settled");
    expect(callsTo(ctx, "settleThread")).toEqual([]);
  },
);

// --- Auto-settle ------------------------------------------------------------

/** The auto-settle submenu's option `name` ("Enabled", "Disabled") and whether it is checked. */
function autoSettleOption(ctx: World, name: string): { label: string; checked: boolean } {
  const row = contextMenu(ctx)?.rows.find(
    (candidate) => candidate.kind === "item" && candidate.label.slice(2) === name,
  );
  if (!row || row.kind !== "item") throw new Error(`the menu has no auto-settle "${name}"`);
  return { label: row.label, checked: row.label.startsWith("✓") };
}

async function chooseAutoSettle(ctx: World, title: string, name: string): Promise<void> {
  await fromMenu(ctx, title, "Auto-settle behavior…");
  await chooseMenuItem(ctx, autoSettleOption(ctx, name).label);
  await flush(ctx);
}

/** The thread's menu shows `name` as its auto-settle setting; the menu closes again. */
async function expectAutoSettle(ctx: World, title: string, name: string): Promise<void> {
  await fromMenu(ctx, title, "Auto-settle behavior…");
  expect(autoSettleOption(ctx, name).checked).toBe(true);
  await pressKey(ctx, "Escape");
  await flush(ctx);
}

step(
  /^the user turns auto-settle (off|on) for "([^"]*)"$/,
  async (ctx: ThreadsWorld, turn, title) => {
    ctx.subject = title;
    await chooseAutoSettle(ctx, title, turn === "off" ? "Disabled" : "Enabled");
    expect(statusKind(ctx)).toBe("success");
    expect(statusText(ctx)).toBe(
      turn === "off" ? "Auto-settle turned off." : "Auto-settle turned on.",
    );
  },
);

step("{string} has auto-settle turned off", (ctx: World, title: string) => {
  change(ctx, () => {
    threadNamed(ctx, title).autoSettleDisabledAt = iso(now(ctx) - DAY_MS);
  });
});

step("{string} stays out of automatic settling", async (ctx: World, title: string) => {
  expect(threadNamed(ctx, title).autoSettleDisabledAt).toBeTruthy();
  await expectAutoSettle(ctx, title, "Disabled");
  autoSettleSweep(ctx);
  await expectSection(ctx, title, "active");
});

step(
  "{string} settles automatically again after a quiet spell",
  async (ctx: World, title: string) => {
    await expectAutoSettle(ctx, title, "Enabled");
    autoSettleSweep(ctx);
    await expectSection(ctx, title, "settled");
    expect(callsTo(ctx, "settleThread")).toEqual([]);
  },
);

// --- Archive ----------------------------------------------------------------

step(/^the user archives (?:the open thread )?"([^"]*)"$/, async (ctx: World, title) => {
  await selectThread(ctx, title);
  await fromMenu(ctx, title, "Archive thread");
});

step(
  /^(?:the user archived the open thread "([^"]*)" and it is still open|"([^"]*)" is archived)$/,
  async (ctx: ThreadsWorld, a?: string, b?: string) => {
    const title = (a ?? b)!;
    if (ctx.threadBecomes) return ctx.threadBecomes("archived");
    // Of a project (settings/projects.feature): no thread has the name.
    if (!env(ctx).threads.some((thread) => thread.title === title)) {
      listProjects(ctx, "shop", title);
      change(ctx, () => mark(projectNamed(ctx, title), "archivedAt", true));
      return;
    }
    await selectThread(ctx, title);
    await fromMenu(ctx, title, "Archive thread");
    expect(listedRow(ctx, title)).toBeUndefined();
    expect(ctx.host!.state.get("page")).toMatchObject({ kind: "thread", title });
  },
);

step(/^the user unarchives (?:it from the command palette|"([^"]*)")$/, (ctx: World) =>
  runCommand(ctx, "Unarchive thread"),
);

step(
  /^"([^"]*)" (?:leaves the thread list|is no longer in the thread list)$/,
  async (ctx: World, title) => {
    await expectListed(ctx, title, false);
    expect(env(ctx).threads.find((thread) => thread.title === title)?.archivedAt).not.toBeNull();
  },
);

step(/^"([^"]*)" (?:returns to the thread list|is back in the thread list)$/, (ctx: World, title) =>
  expectListed(ctx, title),
);

// --- Delete -----------------------------------------------------------------

step(/^the user deletes (?:the thread )?"([^"]*)"$/, async (ctx: ThreadsWorld, title) => {
  await fromMenu(ctx, title, "Delete");
  if (!ctx.saysYes) return;
  expect(overlay(ctx)).toMatchObject({ kind: "confirmDelete", title });
  await pressKey(ctx, "y");
  await settle(ctx);
});

step(
  /^the (?:client is asking|user was asked) to confirm deleting "([^"]*)"$/,
  async (ctx: World, title) => {
    await fromMenu(ctx, title, "Delete");
    expect(overlay(ctx)).toMatchObject({ kind: "confirmDelete", title });
  },
);

step(
  "the client warns and asks to confirm with {string} or {string}",
  async (ctx: World, yes, no) => {
    expect(overlay(ctx)?.kind).toBe("confirmDelete");
    const screen = await snapshot(ctx);
    expect(screen).toContain("this can't be undone");
    expect(screen).toContain(`${yes} delete · ${no} / Esc cancel`);
  },
);

step("the user is warned that this can't be undone", async (ctx: World) => {
  expect(overlay(ctx)?.kind).toBe("confirmDelete");
  expect(await snapshot(ctx)).toContain("this can't be undone");
});

step("{string} is kept until the user confirms", async (ctx: World, title: string) => {
  expect(callsTo(ctx, "deleteThread")).toEqual([]);
  await expectListed(ctx, title);
});

step("the user confirms", async (ctx: World) => {
  await pressKey(ctx, "y");
  await flush(ctx);
});

step("the user cancels", async (ctx: World) => {
  await pressKey(ctx, "Esc");
  await flush(ctx);
});

step(/^"([^"]*)" is deleted(?: and leaves the list)?$/, async (ctx: ThreadsWorld, title) => {
  if (ctx.threadBecomes) return ctx.threadBecomes("deleted");
  expect(callsTo(ctx, "deleteThread")).toHaveLength(1);
  expect(env(ctx).threads.some((thread) => thread.title === title)).toBe(false);
  await expectListed(ctx, title, false);
  expect(statusText(ctx)).toBe("Deleted.");
});

step(/^"([^"]*)" is still (?:listed|in the thread list)$/, async (ctx: World, title) => {
  await flush(ctx);
  expect(overlay(ctx)).toBeNull();
  expect(callsTo(ctx, "deleteThread")).toEqual([]);
  await expectListed(ctx, title);
});

// --- Stop -------------------------------------------------------------------

step("the open thread is running a turn", async (ctx: ThreadsWorld) => {
  threadNamed(ctx, "Alpha").session = { status: "running" };
  await selectThread(ctx, "Alpha");
  expect(listedRow(ctx, "Alpha")?.thread.statusLabel).toBe("Working");
  ctx.subject = "Alpha";
});

step("the user stops the session from the command palette", (ctx: World) =>
  runCommand(ctx, "Stop session"),
);

// A thread from the list (the palette's "Stop session"): its session stops.
// Otherwise (Esc twice in the composer): the open thread's turn is interrupted.
step("the turn stops", async (ctx: ThreadsWorld) => {
  if (ctx.subject === undefined) {
    await settle(ctx);
    const page = ctx.host!.state.get("page") as { threadId: string | null };
    const interrupted = callsTo(ctx, "interrupt").map((call) => String(call.args[0]));
    expect(interrupted).toEqual([String(page.threadId)]);
    return;
  }
  const thread = threadNamed(ctx, ctx.subject!);
  expect(callsTo(ctx, "stopSession").map((call) => call.args[0])).toEqual([thread.id]);
  expect(listedRow(ctx, ctx.subject!)?.thread.statusLabel).not.toBe("Working");
});

// --- Palette ----------------------------------------------------------------

async function openPalette(ctx: World) {
  await ui(ctx);
  await pressKey(ctx, "Ctrl+K");
  expect(palette(ctx).open).toBe(true);
  expect(geometry(findObject(ctx, "commandPalette")).visible).toBe(true);
}
// Given: open it. Then: it is open, drawn, and keys go to it.
step("the command palette is open", async (ctx: World) => {
  if (ctx.stepType !== "Outcome") return openPalette(ctx);
  await settle(ctx);
  expect(palette(ctx).open).toBe(true);
  expect(ctx.host!.state.get("mode")).toBe("command");
  expect(geometry(findObject(ctx, "commandPalette")).visible).toBe(true);
});
step("the user opens the command palette", openPalette);

step(
  /^"([^"]*)" is listed (first|as a fuzzy subsequence match|through its keywords)$/,
  async (ctx: World, command, rank) => {
    const titles = palette(ctx).commands.map((item) => item.title);
    if (rank === "first") expect(titles[0]).toBe(command);
    else expect(titles).toContain(command);
    if (rank === "through its keywords") {
      expect(command.toLowerCase()).not.toContain(palette(ctx).query.toLowerCase());
    }
    expect(await snapshot(ctx)).toContain(command);
  },
);

// In an open picker (model, access, effort) or thread menu (machines to move to): among its
// choices; otherwise a palette command.
step("{string} is offered", async (ctx: World, label: string) => {
  const picker = ctx.host!.state.get("select") as TuiSelectState;
  const menu = contextMenu(ctx);
  if (menu) {
    await settle(ctx);
    const item = contextMenu(ctx)!.rows.find((row) => row.kind === "item" && row.label === label);
    expect(item).toMatchObject({ disabled: false });
  } else if (picker.open) {
    await settle(ctx);
    const options = (ctx.host!.state.get("select") as TuiSelectState).options;
    expect(options.map((option) => option.label)).toContain(label);
  } else {
    expect(palette(ctx).commands.map((item) => item.title)).toContain(label);
  }
  expect(await snapshot(ctx)).toContain(label);
});

step("the user chooses {string} from the command palette", chooseCommand);

step("the palette shows that there are no matching commands", async (ctx: World) => {
  expect(palette(ctx).commands).toEqual([]);
  expect(await snapshot(ctx)).toContain("no matching command");
});

// --- Status -----------------------------------------------------------------

const STATES: Record<string, Partial<EnvThread>> = {
  "is waiting for an approval": { hasPendingApprovals: true },
  "is waiting for an answer to a question": { hasPendingUserInput: true },
  "has a plan ready to review": { hasActionableProposedPlan: true },
  "has an agent working": { session: { status: "running" } },
  "has a worktree being set up": { session: { status: "starting" }, startingAs: "preparing" },
  "has a turn queued behind others": { session: { status: "starting" }, startingAs: "queued" },
  "is starting its agent session": { session: { status: "starting" }, startingAs: "starting" },
  "had its last run fail": { session: { status: "error" } },
  "has hit a usage limit": { session: { status: "error" }, lastErrorClass: "usage_limit" },
  "finished work the user has not seen": { session: { status: "stopped" } },
};

step(
  new RegExp(`^"([^"]*)" (${Object.keys(STATES).join("|")})$`),
  (ctx: World, title: string, state: string) => {
    Object.assign(threadNamed(ctx, title), STATES[state]);
  },
);

step("the agent is working in {string}", (ctx: ThreadsWorld, title: string) => {
  threadNamed(ctx, title).session = { status: "running" };
  ctx.subject = title;
});

// The MC sends a question the agent does not wait on as a pending `user_input` request
// while its run goes on (upstream #28515).
step(
  "{string} has an agent working that asked a question it does not wait on",
  (ctx: ThreadsWorld, title: string) => {
    Object.assign(threadNamed(ctx, title), {
      session: { status: "running" },
      hasPendingUserInput: true,
    });
    ctx.subject = title;
  },
);

// The MC lists the call a turn is blocked on as awaited work and nothing else runs
// (`BackgroundWork.thread_waits/2`), which the adapter turns into `waitingOnBackground`.
step(
  "the agent of {string} is waiting on a task it delegated and doing nothing else",
  (ctx: ThreadsWorld, title: string) => {
    Object.assign(threadNamed(ctx, title), {
      session: { status: "running" },
      waitingOnBackground: true,
    });
    ctx.subject = title;
  },
);

step(
  "it reads {string} again once the task ends and the turn carries on",
  async (ctx: ThreadsWorld, label: string) => {
    const title = ctx.subject!;
    change(ctx, () => {
      threadNamed(ctx, title).waitingOnBackground = false;
    });
    await flush(ctx);
    await expectRowReads(ctx, title, label);
    // The turn waits on a task once more for what follows.
    change(ctx, () => {
      threadNamed(ctx, title).waitingOnBackground = true;
    });
    await flush(ctx);
  },
);

step("an approval or a question still wins over Waiting", async (ctx: ThreadsWorld) => {
  const title = ctx.subject!;
  await expectRowReads(ctx, title, "Waiting");
  const thread = threadNamed(ctx, title);
  for (const [flag, label] of [
    ["hasPendingApprovals", "Needs approval"],
    ["hasPendingUserInput", "Needs answer"],
  ] as const) {
    change(ctx, () => {
      thread.hasPendingApprovals = false;
      thread.hasPendingUserInput = false;
      thread[flag] = true;
    });
    await flush(ctx);
    await expectRowReads(ctx, title, label);
  }
});

export async function expectRowReads(ctx: World, title: string, label: string): Promise<void> {
  expect(listedRow(ctx, title)?.thread.statusLabel).toBe(label);
  const lines = (await snapshot(ctx)).split("\n");
  expect(
    rowLineYs(ctx, title)
      .map((y) => lines[y])
      .join("\n"),
  ).toContain(label);
}

step("{string} is shown as waiting for an answer", async (ctx: World, title: string) => {
  expect(listedRow(ctx, title)?.thread.statusLabel).toBe("Needs answer");
  const lines = (await snapshot(ctx)).split("\n");
  expect(
    rowLineYs(ctx, title)
      .map((y) => lines[y])
      .join("\n"),
  ).toContain("Needs answer");
});

// The terminal's list has no Working section; what would put a thread there is its row
// reading Working, which a question waiting for the user overrides.
step("it is not in the Working section", (ctx: ThreadsWorld) => {
  expect(listedRow(ctx, ctx.subject!)?.thread.statusLabel).not.toBe("Working");
});

step("the row for {string} reads {string}", async (ctx: World, title: string, label: string) => {
  // A running or connecting thread is in the Working section, which starts folded.
  await openWorking(ctx);
  expect(listedRow(ctx, title)?.thread.statusLabel).toBe(label);
  const lines = (await snapshot(ctx)).split("\n");
  expect(
    rowLineYs(ctx, title)
      .map((y) => lines[y])
      .join("\n"),
  ).toContain(label);
});

// --- New thread -------------------------------------------------------------

step("the user is looking at a thread in {string}", async (ctx: ThreadsWorld, project: string) => {
  // In a git world (source-control features) the thread is its checkout's; look at its panel.
  if ((ctx as World & { scm?: unknown }).scm) return focusPanel(ctx);
  // This environment starts new threads in a new worktree unless told otherwise.
  env(ctx).defaultThreadEnvMode = "worktree";
  addThread(ctx, "Current work", { project, branch: "main" });
  ctx.subject = "Current work";
});

step("the user starts a new thread", async (ctx: World) => {
  await ui(ctx);
  await pressKey(ctx, "Ctrl+N");
  await flush(ctx);
});

interface SettingUp extends World {
  worktreeReady?: () => void;
  sentDraft?: string;
}

// Upstream #14538: the worktree takes a while, and the MC answers once it is made.
step("the user sent a draft that is still creating its worktree", async (ctx: World) => {
  env(ctx).defaultThreadEnvMode = "worktree";
  addThread(ctx, "Current work", { branch: "main" });
  await ui(ctx);
  const made = deferred<void>();
  ctx.fake!.override("createThread", async (input) => {
    await made.promise;
    const thread = addThread(ctx, input.title, { session: { status: "starting" } });
    change(ctx, () => {});
    return thread.id as never;
  });
  (ctx as SettingUp).worktreeReady = () => made.resolve();
  await pressKey(ctx, "Ctrl+N");
  await flush(ctx);
  await typeText(ctx, "Build the cart");
  await pressKey(ctx, "Enter");
  await flush(ctx);
  expect(callsTo(ctx, "createThread")[0]?.args[0]).toMatchObject({ createWorktree: true });
  (ctx as SettingUp).sentDraft = draft(ctx)!.draftId;
});

step("a fresh draft opens", async (ctx: World) => {
  const fresh = ctx.host!.state.get("page") as { kind: string; draftId?: string };
  expect(fresh.kind).toBe("draft");
  expect(draft(ctx)!.draftId).not.toBe((ctx as SettingUp).sentDraft);
  expect(findObject(ctx, "composerInput").get("text")).toBe("");
  const screen = await snapshot(ctx);
  expect(screen).toContain("What should we build");
  expect(screen).not.toContain("Build the cart");
});

step(
  "the sent thread keeps setting up and starts when its worktree is ready",
  async (ctx: World) => {
    const freshId = draft(ctx)!.draftId;
    await typeText(ctx, "Then the tests");
    expect(await snapshot(ctx)).not.toContain("Working (1)");
    (ctx as SettingUp).worktreeReady!();
    await ctx.host!.settled();
    await flush(ctx);
    expect(callsTo(ctx, "createThread")).toHaveLength(1);
    // Made and started: it is listed among the working threads.
    expect(env(ctx).threads.map((thread) => thread.title)).toContain("Build the cart");
    expect(await snapshot(ctx)).toContain("Working (1)");
    // Its arrival leaves the user in the draft they moved on to, with what they typed.
    expect(draft(ctx)!.draftId).toBe(freshId);
    expect(findObject(ctx, "composerInput").get("text")).toBe("Then the tests");
  },
);

step("the user opens the new thread form", async (ctx: World) => {
  await ui(ctx);
  await pressKey(ctx, "Ctrl+N");
  await flush(ctx);
});

step("a draft thread opens in {string}", async (ctx: World, project: string) => {
  await ctx.host!.settled();
  await flush(ctx);
  expect(ctx.host!.state.get("page")).toMatchObject({ kind: "draft", projectTitle: project });
  expect(draft(ctx)?.projectName).toBe(project);
  // An empty draft has no row in the thread list; the prompt names its project.
  expect(await snapshot(ctx)).toContain(`What should we build in ${project}?`);
});

step("the draft is listed at the top of the thread list", async (ctx: World) => {
  const [first] = sidebar(ctx).rows;
  expect(first?.kind).toBe("draft");
  expect(sidebar(ctx).activeDraftId).toBe(draft(ctx)!.draftId);
  expect((await snapshot(ctx)).split("\n")[listOrigin(ctx).y]).toContain("+ New thread");
});

step("the current thread is on the branch {string}", (ctx: ThreadsWorld, branch: string) => {
  threadNamed(ctx, ctx.subject!).branch = branch;
});

step("a new worktree is preselected", async (ctx: World) => {
  expect(draft(ctx)?.workspaceMode).toBe("new-worktree");
  expect(await snapshot(ctx)).toContain("New worktree ▾");
});

step("{string} is offered as the base branch", async (ctx: World, branch: string) => {
  expect(draft(ctx)?.branch).toBe(branch);
  expect(await snapshot(ctx)).toContain(`branch ${branch} ▾`);
});

const worktreeFor = (branch: string) => `/work/shop/.worktrees/${branch.replace(/\//g, "-")}`;

step("the selected thread works in the worktree for {string}", (ctx: ThreadsWorld, branch) => {
  Object.assign(threadNamed(ctx, ctx.subject!), { branch, worktreePath: worktreeFor(branch) });
  env(ctx).refs.push({
    name: branch,
    current: false,
    isDefault: false,
    worktreePath: worktreeFor(branch),
  } as never);
});

step("the form targets the worktree for {string}", async (ctx: World, branch: string) => {
  expect(draft(ctx)).toMatchObject({
    workspaceMode: "current",
    branch,
    worktreePath: worktreeFor(branch),
  });
  const screen = await snapshot(ctx);
  expect(screen).toContain("Current worktree ▾");
  expect(screen).toContain(`branch ${branch} ▾`);
});

step("the branch {string} already has a worktree", (ctx: World, branch: string) => {
  env(ctx).refs.push({
    name: branch,
    current: false,
    isDefault: false,
    worktreePath: worktreeFor(branch),
  } as never);
});

step("the branch {string} exists but is not checked out", (ctx: World, branch: string) => {
  env(ctx).refs.push({
    name: branch,
    current: false,
    isDefault: false,
    worktreePath: null,
  } as never);
});

async function startThreadOn(ctx: World, branch: string): Promise<void> {
  await ui(ctx);
  await pressKey(ctx, "Ctrl+N");
  await flush(ctx);
  // Work in the current checkout (the project root here), on that branch,
  // picked from the workspace and branch under the composer.
  await click(ctx, await positionOf(ctx, "composerWorkspace"));
  await clickText(ctx, "Current checkout");
  await click(ctx, await positionOf(ctx, "composerBranch"));
  await clickText(ctx, `  ${branch}`);
  expect(draft(ctx)?.branch).toBe(branch);
  await typeText(ctx, `Continue on ${branch}`);
  await pressKey(ctx, "Enter");
  await flush(ctx);
}

async function positionOf(ctx: World, objectName: string): Promise<{ x: number; y: number }> {
  const text = String(findObject(ctx, objectName).get("text")).trim();
  const at = await findOnScreen(ctx, text);
  if (!at) throw new Error(`${objectName} ("${text}") is not on screen`);
  return { x: at.x + 1, y: at.y };
}

step(/^the user starts a new thread (?:in the project root )?on "([^"]*)"$/, (ctx: World, branch) =>
  startThreadOn(ctx, branch),
);

step("the thread works in the existing worktree for {string}", (ctx: World, branch: string) => {
  const [call] = callsTo(ctx, "createThread");
  expect(call?.args[0]).toMatchObject({ branch, worktreePath: worktreeFor(branch) });
  expect(statusText(ctx)).toBe("Thread created.");
});

step("no new worktree is created", (ctx: World) => {
  expect(callsTo(ctx, "createThread")[0]?.args[0]).toMatchObject({ createWorktree: false });
});

step("the project checkout switches to {string}", (ctx: World, branch: string) => {
  const root = projectNamed(ctx, "shop").workspaceRoot;
  expect(callsTo(ctx, "switchRef").map((call) => call.args)).toEqual([[root, branch]]);
  expect(callsTo(ctx, "createThread")[0]?.args[0]).toMatchObject({ branch, worktreePath: null });
});

step("the user chose a new worktree without a base branch", async (ctx: ThreadsWorld) => {
  threadNamed(ctx, ctx.subject!).branch = null;
  env(ctx).refs = [];
  await ui(ctx);
  await pressKey(ctx, "Ctrl+N");
  await flush(ctx);
  await click(ctx, await positionOf(ctx, "composerWorkspace"));
  await clickText(ctx, "New worktree");
  expect(draft(ctx)).toMatchObject({ workspaceMode: "new-worktree", branch: null });
});

step("the user tries to start the thread", async (ctx: World) => {
  await typeText(ctx, "Build the cart page");
  await pressKey(ctx, "Enter");
  await flush(ctx);
});

step("the user tries to start a thread with an empty first message", async (ctx: World) => {
  await ui(ctx);
  await pressKey(ctx, "Ctrl+N");
  await flush(ctx);
  await pressKey(ctx, "Enter");
  await flush(ctx);
});

step("the thread is not started", (ctx: World) => {
  expect(callsTo(ctx, "createThread")).toEqual([]);
  expect(draft(ctx)).not.toBeNull();
  expect(statusKind(ctx)).toBe("warning");
});

step("the user is told to pick a base branch", async (ctx: World) => {
  expect(statusText(ctx)).toBe("Select a base branch before creating a new worktree.");
  expect(await snapshot(ctx)).toContain("Select a base branch");
});

// --- The new thread's project picker ----------------------------------------------

const selectState = (ctx: World) => ctx.host!.state.get("select") as TuiSelectState;
const pickerLabels = (ctx: World) => selectState(ctx).options.map((option) => option.label);

step("the user has many projects and is writing a new thread", async (ctx: World) => {
  for (const title of ["docs", "api", "billing", "blog", "mobile"]) addProject(ctx, title);
  await ui(ctx);
  await pressKey(ctx, "Ctrl+N");
  await flush(ctx);
  expect(draft(ctx)?.projectName).toBe("shop");
});

step("the user is searching the new thread's project picker", async (ctx: World) => {
  addProject(ctx, "docs");
  await ui(ctx);
  await pressKey(ctx, "Ctrl+N");
  await flush(ctx);
  await openProjectPicker(ctx);
  await typeText(ctx, "zzz");
  await flush(ctx);
});

async function openProjectPicker(ctx: World): Promise<void> {
  await pressKey(ctx, "Ctrl+K");
  await typeText(ctx, "change project");
  await flush(ctx);
  await pressKey(ctx, "Enter");
  await flush(ctx);
  expect(selectState(ctx)).toMatchObject({ open: true, title: "project", searchable: true });
}

step("the user opens the draft's project picker", openProjectPicker);

step("every project is listed, with {string} last", (ctx: World, last: string) => {
  expect(pickerLabels(ctx)).toEqual(["shop", "docs", "api", "billing", "blog", "mobile", last]);
});

step(
  "the user opens the draft's project picker and types part of a project's name",
  async (ctx: World) => {
    await openProjectPicker(ctx);
    await typeText(ctx, "bl");
    await flush(ctx);
  },
);

step("only matching projects are listed", async (ctx: World) => {
  expect(pickerLabels(ctx)).toEqual(["blog"]);
  const rows = (await objectRows(ctx, "selectOverlay")).join("\n");
  expect(rows).toContain("blog");
  expect(rows).not.toContain("docs");
});

step("choosing one moves the draft into that project", async (ctx: World) => {
  await pressKey(ctx, "Enter");
  await flush(ctx);
  expect(draft(ctx)).toMatchObject({ projectName: "blog", workspaceMode: "new-worktree" });
  expect(await snapshot(ctx)).toContain("What should we build in blog?");
});

step("nothing matches the search", async (ctx: World) => {
  expect(selectState(ctx).options).toEqual([]);
});

step("the picker reads {string}", async (ctx: World, text: string) => {
  expect((await objectRows(ctx, "selectOverlay")).join("\n")).toContain(text);
});

step("{string} is not listed while searching", (ctx: World, label: string) => {
  expect(selectState(ctx).query).not.toBe("");
  expect(pickerLabels(ctx)).not.toContain(label);
});

// --- The OpenTUI client's look ---------------------------------------------

type Colour = keyof typeof THEME;
// A theme colour ("dim", "accent") or an ANSI one ("yellow", "blue").
const colour = (name: string) => THEME[name as Colour] ?? ansi(name);
const picker = (ctx: World) => ctx.host!.state.get("select") as TuiSelectState;

/** The thread list's rows inside its border. */
async function sidebarInner(ctx: World): Promise<string[]> {
  const rows = await objectRows(ctx, "sidebar");
  return rows.slice(1, -1).map((row) => [...row].slice(1, -1).join(""));
}

/** The region of `title`'s row on screen: a card's two lines, or one line. */
function rowRegion(ctx: World, title: string, lines?: number): Rect {
  const ys = rowLineYs(ctx, title);
  if (ys.length === 0) throw new Error(`"${title}" is not on screen in the thread list`);
  const list = rectOf(ctx, "sidebarList");
  const card = listedRow(ctx, title)?.thread.section === "active";
  return { x: list.x, y: ys[0]!, width: list.width, height: lines ?? (card ? 2 : 1) };
}

step("the top of the thread list reads:", async (ctx: World, expected: string) => {
  await ui(ctx);
  const inner = await sidebarInner(ctx);
  const heading = inner.findIndex((row) => row.trim() === "Threads");
  expect(heading).toBeGreaterThanOrEqual(0);
  expect(block(inner.slice(0, heading + 1))).toBe(block(expected.split("\n")));
});

async function expectRoundedBorder(ctx: World, rect: Rect, name: string): Promise<void> {
  await expectRoundedFrame(ctx, rect, colour(name));
}

step("the thread list has a rounded border in the faint colour", async (ctx: World) => {
  await expectRoundedBorder(ctx, rectOf(ctx, "sidebar"), "faint");
});

step(/^"([^"]*)" is bold in the (\w+) colour$/, async (ctx: World, text: string, name: string) => {
  const at = await textWithin(ctx, rectOf(ctx, "sidebar"), text);
  expectColour(at.span.fg, colour(name));
  expect(at.span.attributes & TextAttributes.BOLD).toBeTruthy();
});

step(
  /^the search box's border and "([^"]*)" are in the accent colour$/,
  async (ctx: World, glyph: string) => {
    await settle(ctx);
    const box = rectOf(ctx, "sidebarSearch");
    await expectRoundedBorder(ctx, box, "accent");
    expectColour((await textWithin(ctx, box, glyph)).span.fg, THEME.accent);
  },
);

step(
  /^the search field's placeholder reads "([^"]*)" in the dim colour$/,
  async (ctx: World, text: string) => {
    expectColour((await textWithin(ctx, rectOf(ctx, "sidebarFilter"), text)).span.fg, THEME.dim);
  },
);

step("the search field has the keys", async (ctx: World) => {
  expect(ctx.host!.state.get("mode")).toBe("filter");
  await typeText(ctx, "Al");
  await flush(ctx);
  expect(sidebar(ctx).filter).toBe("Al");
});

step(
  /^a "([^"]*)" picker offers "([^"]*)", "([^"]*)" and "([^"]*)"$/,
  async (ctx: World, title: string, ...labels: string[]) => {
    await settle(ctx);
    const select = picker(ctx);
    expect(select.open).toBe(true);
    expect(select.title).toBe(title);
    expect(select.options.map((option) => option.label)).toEqual(labels);
    const screen = await snapshot(ctx);
    for (const label of labels) expect(screen).toContain(label);
  },
);

step("{string} is described as {string}", async (ctx: World, label: string, text: string) => {
  expect(picker(ctx).options.find((option) => option.label === label)?.description).toBe(text);
  expect(await snapshot(ctx)).toContain(text);
});

step("the user chooses {string} in the picker", async (ctx: World, label: string) => {
  await settle(ctx);
  const select = picker(ctx);
  const index = select.options.findIndex((option) => option.label === label);
  expect(index, `no "${label}" in the picker`).toBeGreaterThanOrEqual(0);
  for (let i = select.index; i < index; i += 1) await pressKey(ctx, "Down");
  for (let i = select.index; i > index; i -= 1) await pressKey(ctx, "Up");
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

step(
  "the project row reads {string} with {string} in the accent colour",
  async (ctx: World, text: string, scope: string) => {
    const row = rectOf(ctx, "sidebarProjectRow");
    const [shown] = await regionRows(ctx, row);
    expect(shown!.replace(/\s+/g, " ")).toContain(text);
    const project = await textWithin(ctx, row, scope);
    expectColour(project.span.fg, THEME.accent);
  },
);

step("every thread is listed", async (ctx: World) => {
  await settle(ctx);
  expect(listedTitles(ctx).toSorted()).toEqual(
    env(ctx)
      .threads.filter((thread) => thread.archivedAt == null)
      .map((thread) => thread.title)
      .toSorted(),
  );
  expect(await snapshot(ctx)).toContain("Project All projects");
});

step('the user clicks the "+" on the project row', async (ctx: World) => {
  await ui(ctx);
  const add = rectOf(ctx, "sidebarAddProject");
  await click(ctx, { x: add.x, y: add.y });
  await settle(ctx);
});

step("the add project page opens", async (ctx: World) => {
  expect((ctx.host!.state.get("addProject") as { open: boolean }).open).toBe(true);
});

step(
  /^the thread "([^"]*)" was last active (\d+) minutes ago$/,
  (ctx: World, title: string, minutes: string) => {
    const at = iso(now(ctx) - Number(minutes) * 60_000);
    Object.assign(threadNamed(ctx, title), { updatedAt: at, latestUserMessageAt: at });
  },
);

step("the last message in {string} was 3 hours ago", async (ctx: World, title: string) => {
  await ui(ctx);
  change(ctx, () => {
    const at = iso(now(ctx) - 3 * 60 * 60_000);
    Object.assign(threadNamed(ctx, title), {
      createdAt: iso(now(ctx) - 5 * 60 * 60_000),
      latestUserMessageAt: at,
      updatedAt: at,
    });
  });
  await flush(ctx);
});

// As the MC's row after a pin: the update time moves with it.
step(
  "the environment records that {string} was pinned just now",
  async (ctx: World, title: string) => {
    change(ctx, () => {
      const at = iso(now(ctx));
      Object.assign(threadNamed(ctx, title), { pinnedAt: at, updatedAt: at });
    });
    await flush(ctx);
  },
);

step("the row for {string} counts its age from that message", async (ctx: World, title: string) => {
  expect(listedRow(ctx, title)?.thread).toMatchObject({ pinned: true, age: "3h" });
  const lines = (await snapshot(ctx)).split("\n");
  expect(
    rowLineYs(ctx, title)
      .map((y) => lines[y])
      .join("\n"),
  ).toContain("3h");
});

step("the card for {string} reads:", async (ctx: World, title: string, expected: string) => {
  await settle(ctx);
  const rows = await regionRows(ctx, rowRegion(ctx, title));
  expect(block(rows)).toBe(block(expected.split("\n")));
});

step("a blank line follows the card for {string}", async (ctx: World, title: string) => {
  const [line] = await regionRows(ctx, {
    ...rowRegion(ctx, title),
    y: rowRegion(ctx, title).y + 2,
    height: 1,
  });
  expect(line!.trim()).toBe("");
});

step(
  /^on the card for "([^"]*)" "([^"]*)" and "([^"]*)" are in the (\w+) colour$/,
  async (ctx: World, title: string, first: string, second: string, name: string) => {
    for (const text of [first, second]) {
      expectColour((await textWithin(ctx, rowRegion(ctx, title), text)).span.fg, colour(name));
    }
  },
);

step(
  /^on the card for "([^"]*)" "([^"]*)" is (bold )?in the (\w+) colour$/,
  async (ctx: World, title: string, text: string, bold: string | undefined, name: string) => {
    const at = await textWithin(ctx, rowRegion(ctx, title), text);
    expectColour(at.span.fg, colour(name));
    if (bold) expect(at.span.attributes & TextAttributes.BOLD).toBeTruthy();
  },
);

step(
  "the card for {string} starts with {string} in the accent colour",
  async (ctx: World, title: string, glyph: string) => {
    await settle(ctx);
    const region = rowRegion(ctx, title);
    const [first] = await regionRows(ctx, { ...region, height: 1 });
    expect(first!.trim().startsWith(glyph)).toBe(true);
    expectColour((await textWithin(ctx, region, glyph)).span.fg, THEME.accent);
  },
);

async function backgroundsOf(ctx: World, region: Rect) {
  const found = [];
  for (let y = region.y; y < region.y + region.height; y += 1) {
    for (let x = region.x; x < region.x + region.width; x += 1) {
      found.push((await cellAt(ctx, x, y)).span.bg);
    }
  }
  return found;
}

step(
  "the card for {string} has the selection background across the list",
  async (ctx: World, title: string) => {
    for (const bg of await backgroundsOf(ctx, rowRegion(ctx, title))) {
      expectColour(bg, THEME.selectedBg);
    }
  },
);

step("the card for {string} has no background", async (ctx: World, title: string) => {
  for (const bg of await backgroundsOf(ctx, rowRegion(ctx, title))) expectColour(bg, THEME.bg);
});

step(
  /^the first line of the card for "([^"]*)" ends with "([^"]*)" in (\w+)$/,
  async (ctx: World, title: string, text: string, name: string) => {
    // A busy thread is in the Working section, which starts folded.
    await openWorking(ctx);
    const region = { ...rowRegion(ctx, title), height: 1 };
    const [first] = await regionRows(ctx, region);
    expect(first!.trimEnd().endsWith(text)).toBe(true);
    expectColour((await textWithin(ctx, region, text)).span.fg, ansi(name));
  },
);

step(
  /^the row for "([^"]*)" is one line with its dot, its title and its age in the dim colour$/,
  async (ctx: World, title: string) => {
    await ui(ctx);
    const row = listedRow(ctx, title)!;
    expect(rowLineYs(ctx, title)).toHaveLength(1);
    const region = rowRegion(ctx, title);
    const [line] = await regionRows(ctx, region);
    const shown = line!.trim();
    expect(shown.startsWith(`${row.thread.glyph} ${title}`)).toBe(true);
    expect(shown.endsWith(row.thread.age)).toBe(true);
    const age = await textWithin(
      ctx,
      { ...region, x: region.x + region.width - row.thread.age.length - 2 },
      row.thread.age,
    );
    expectColour(age.span.fg, THEME.dim);
  },
);

async function expectShelfHeader(ctx: World, text: string, name: string): Promise<void> {
  await ui(ctx);
  const list = rectOf(ctx, "sidebarList");
  const at = await textWithin(ctx, list, text);
  expectColour(at.span.fg, colour(name));
}

step(
  /^the (?:settled|snoozed) shelf's header reads "([^"]*)" in the (\w+) colour$/,
  (ctx: World, text: string, name: string) => expectShelfHeader(ctx, text, name),
);

step("the list ends with {string} in the dim colour", async (ctx: World, text: string) => {
  await ui(ctx);
  expect(sidebar(ctx).rows.at(-1)?.kind).toBe("more");
  await scrollListToEnd(ctx);
  const list = rectOf(ctx, "sidebarList");
  const rows = await regionRows(ctx, list);
  const last = rows.map((row) => row.trim()).findLast((row) => row !== "");
  expect(last).toBe(text);
  expectColour((await textWithin(ctx, list, text)).span.fg, THEME.dim);
});

step("a thread titled {string}", (ctx: ThreadsWorld, title: string) => {
  addThread(ctx, title);
  ctx.subject = title;
});

step("its card shows {string}", async (ctx: ThreadsWorld, text: string) => {
  await ui(ctx);
  const [titleLine] = await regionRows(ctx, rowRegion(ctx, ctx.subject!));
  expect(titleLine).toContain(` ${text} `);
});

step("the list reads {string} in the dim colour", async (ctx: World, text: string) => {
  await settle(ctx);
  expect(sidebar(ctx).rows).toHaveLength(0);
  const at = await textWithin(ctx, rectOf(ctx, "sidebar"), text);
  expectColour(at.span.fg, THEME.dim);
});

// --- A row's two lines and its status word (threads/sidebar-list.feature) ----

step(
  "the thread {string} in {string} works on the branch {string}",
  (ctx: ThreadsWorld, title: string, project: string, branch: string) => {
    addThread(ctx, title, { project, branch });
    ctx.subject = title;
  },
);

step("the user looks at its row in the thread list", async (ctx: ThreadsWorld) => {
  await ui(ctx);
});

/** The row's screen lines without the selection bar, the dot's column and the trailing word. */
async function cardLines(ctx: World, title: string): Promise<string[]> {
  const rows = await regionRows(ctx, rowRegion(ctx, title));
  return rows.map((row) => row.trim());
}

step("the row's first line reads {string}", async (ctx: ThreadsWorld, text: string) => {
  const [first] = await cardLines(ctx, ctx.subject!);
  // "<selection bar> <dot> <title> <age or status>": the title comes first, the project is not on it.
  const afterDot = first!.replace(/^[▌\s]*\S\s+/, "");
  expect(afterDot.startsWith(text)).toBe(true);
  expect(afterDot).not.toContain("shop");
});

step("its second line reads {string}", async (ctx: ThreadsWorld, text: string) => {
  const [, second] = await cardLines(ctx, ctx.subject!);
  expect(second).toBe(text);
});

const STATUS_WORDS: Record<string, Partial<EnvThread>> = {
  Working: { session: { status: "running" } as never },
  "Needs answer": { hasPendingUserInput: true },
  "Needs approval": { hasPendingApprovals: true },
};

step("a screen reader reaches a thread's status marker", async (ctx: ThreadsWorld) => {
  for (const [word, fields] of Object.entries(STATUS_WORDS)) addThread(ctx, `Is ${word}`, fields);
  await ui(ctx);
});

step("it announces Working, Needs answer or Needs approval", async (ctx: ThreadsWorld) => {
  // A terminal screen reader reads the text on screen, so each word must sit on the row itself.
  // The working thread is in the Working section, which starts folded.
  await openWorking(ctx);
  for (const word of Object.keys(STATUS_WORDS)) {
    const [first] = await cardLines(ctx, `Is ${word}`);
    expect(first!.endsWith(word)).toBe(true);
  }
});

// --- A subagent's thread (threads/sidebar-list.feature) ----------------------

step(
  "thread {string} in project {string} has a subagent thread its provider started",
  async (ctx: World, title: string, project: string) => {
    // "shop" is below "docs", and has a thread after "Fix cart".
    env(ctx).projects.reverse();
    addThread(ctx, "Write guide", { project: "docs" });
    addThread(ctx, "Tidy footer", { project });
    const parent = addThread(ctx, title, { project });
    addThread(ctx, "Explore the cart", {
      project,
      lineage: {
        rootThreadId: parent.id,
        parentThreadId: parent.id,
        relationshipToParent: "subagent",
      },
    });
    await openWorking(ctx);
    ctx.host!.dispatch("thread.open", { key: listedRow(ctx, title)!.key });
    await flush(ctx);
  },
);

const projectTitles = (ctx: World) => sidebar(ctx).projects.map((project) => project.displayName);

step("the subagent works", async (ctx: World & { before?: string[][] }) => {
  ctx.before = [projectTitles(ctx), listedTitles(ctx)];
  const now = new Date(Date.parse(threadNamed(ctx, "Explore the cart").createdAt) + 60_000);
  change(ctx, () =>
    Object.assign(threadNamed(ctx, "Explore the cart"), {
      session: { status: "running" },
      latestTurn: { turnId: "turn-sub", state: "running", startedAt: now.toISOString() },
      latestUserMessageAt: now.toISOString(),
      updatedAt: now.toISOString(),
    }),
  );
  await flush(ctx);
});

step(
  "the sidebar lists {string} but not the subagent thread",
  async (ctx: World, title: string) => {
    expect(listedTitles(ctx)).toContain(title);
    expect(listedTitles(ctx)).not.toContain("Explore the cart");
    const drawn = await snapshot(ctx);
    expect(drawn).toContain(title);
    expect(drawn).not.toContain("Explore the cart");
  },
);

step(
  "{string} does not move up because of the subagent's activity",
  (ctx: World & { before?: string[][] }, project: string) => {
    expect(ctx.before![0]!.indexOf(project)).toBeGreaterThan(0);
    expect([projectTitles(ctx), listedTitles(ctx)]).toEqual(ctx.before!);
  },
);

step(
  "moving to the next thread from {string} skips the subagent thread",
  async (ctx: World, title: string) => {
    const titles = listedTitles(ctx);
    const next = titles[titles.indexOf(title) + 1]!;
    expect(sidebar(ctx).activeThreadKey).toBe(listedRow(ctx, title)!.key);
    await pressKey(ctx, "Alt+Down");
    await flush(ctx);
    expect(sidebar(ctx).activeThreadKey).toBe(listedRow(ctx, next)!.key);
    expect(threadNamed(ctx, next).lineage).toBeUndefined();
  },
);
