// settings/projects.feature (@tui), the Rule on pinned and archived projects: every
// picker of the terminal is opened and read, and the controls are the project's page
// in Settings. The MC behind them is projectsWorld.ts's: it keeps `pinnedAt` and
// `archivedAt` on the project's row, and unarchives one whose folder is added again.
// The feature's background has "shop" checked out on two machines; the other projects are
// on the first, and a picker lists one row per checkout.
import { expect } from "bun:test";

import type { TuiNewThreadState, TuiSelectState } from "../../../src/host/composerState.ts";
import { step } from "../../steps.ts";
import { addThread, change, env, projectNamed, ui, type EnvProject } from "../environment.ts";
import { listProjects, mark, projectsMc } from "../projectsWorld.ts";
import { chooseRow, sectionState } from "../settingsWorld.ts";
import {
  chooseCommand,
  chooseMenuItem,
  findOnScreen,
  listedTitles,
  palette,
  rightClick,
  selectThread,
  sidebar,
} from "../threadUi.ts";
import { pressKey, settle, snapshot, type World } from "../world.ts";
import { addLocalFolder } from "./projects.steps.ts";

interface PinsWorld extends World {
  /** Where the scenario pins from, as its examples name it. */
  place?: string;
  /** The project the scenario is about, as it was before the change. */
  before?: EnvProject;
}

/** The machine the terminal is connected to, where the projects are. */
const HERE = "laptop";
const select = (ctx: World) => ctx.host!.state.get("select") as TuiSelectState;
const newThread = (ctx: World) => ctx.host!.state.get("newThread") as TuiNewThreadState | null;

async function start(ctx: World): Promise<void> {
  projectsMc(ctx);
  await ui(ctx);
  await settle(ctx);
}

/** Settings > Projects, and there the page of `project` when one is named. */
async function openProjects(ctx: World, project?: string): Promise<void> {
  await start(ctx);
  if (sectionState(ctx).open) ctx.host!.dispatch("section.close");
  await chooseCommand(ctx, "Projects");
  await settle(ctx);
  if (project) {
    await chooseRow(ctx, `${project} · ${HERE}`);
    expect(sectionState(ctx).title).toBe(`project · ${project} · ${HERE}`);
  }
}

/** The rows of the open page that change a pin or an archive, by their labels. */
const controls = (ctx: World) =>
  sectionState(ctx).lines.flatMap(
    (line) => /^\W*(Pin|Unpin|Archive|Unarchive)\b(?! ·)/.exec(line)?.[1] ?? [],
  );

/** The project a picker's row names, whichever machine it adds. */
const titleOf = (label: string) => label.split(" · ")[0]!;

/** Without the line the filter and palette put above a project's machines, for all of them. */
const perMachine = (labels: string[]) =>
  labels.filter((label, index) => !labels[index + 1]?.startsWith(`${label} · `));

/** The projects each picker offers, top to bottom, opened and left as a user does. */
async function pickers(ctx: World): Promise<Record<string, string[]>> {
  await start(ctx);
  if (sectionState(ctx).open) ctx.host!.dispatch("section.close");
  const offered: Record<string, string[]> = {};

  ctx.host!.dispatch("sidebar.scopePicker.toggle");
  await settle(ctx);
  const [all, ...scopes] = select(ctx).options.map((option) => option.label);
  expect(all).toBe("All projects");
  offered.filter = perMachine(scopes).map(titleOf);
  await pressKey(ctx, "Esc");

  await chooseCommand(ctx, "New thread");
  await settle(ctx);
  await chooseCommand(ctx, "Change project");
  await settle(ctx);
  offered.newThread = select(ctx)
    .options.map((option) => option.label)
    .filter((label) => !label.startsWith("Add project"));
  await pressKey(ctx, "Esc");
  // An open draft would keep its project when the next one is started elsewhere.
  ctx.host!.dispatch("newThread.cancel");

  await pressKey(ctx, "Ctrl+K");
  offered.palette = perMachine(
    palette(ctx).commands.flatMap(({ title }) => /^Show project (.+)$/.exec(title)?.slice(1) ?? []),
  ).map(titleOf);
  await pressKey(ctx, "Esc");

  await chooseCommand(ctx, "Scheduled Tasks");
  await settle(ctx);
  await chooseRow(ctx, "New task");
  await chooseRow(ctx, "Project");
  offered.scheduledTasks = sectionState(ctx)
    .rows.map((row) => row.text.trim())
    .filter((text) => env(ctx).projects.some(({ title }) => text.startsWith(title)));
  ctx.host!.dispatch("section.close");
  await settle(ctx);
  return offered;
}

/**
 * A title given twice is a project on two machines. A scheduled task is made on this one, which
 * does not know the other's checkout, so there it is offered once.
 */
const inEveryPicker = (titles: string[]) => ({
  filter: titles,
  newThread: titles,
  palette: titles,
  scheduledTasks: [...new Set(titles)],
});

step(
  "the projects {string}, {string} and {string}",
  (ctx: World, first: string, second: string, third: string) =>
    listProjects(ctx, first, second, third),
);

step("the user pins {string}", async (ctx: World, title: string) => {
  expect(await pickers(ctx)).toEqual(inEveryPicker(["api", "shop", "shop", "web"]));
  await openProjects(ctx, title);
  expect(controls(ctx)).toEqual(["Pin", "Archive"]);
  await chooseRow(ctx, "Pin");
  // The way back is where the way in was.
  expect(controls(ctx)).toEqual(["Unpin", "Archive"]);
});

step(
  "{string} is listed first in the sidebar's project filter, the new thread's project choice, the command palette and scheduled tasks",
  async (ctx: World, title: string) => {
    for (const [picker, [first]] of Object.entries(await pickers(ctx))) {
      expect(first, picker).toBe(title);
    }
  },
);

step("the other projects keep the user's project order", async (ctx: World) => {
  expect(await pickers(ctx)).toEqual(inEveryPicker(["web", "api", "shop", "shop"]));
});

step("the user archives {string} in Settings > Projects", async (ctx: PinsWorld, title: string) => {
  listProjects(ctx, title, "shop");
  change(ctx, () => void addThread(ctx, "Fix login", { projectId: projectNamed(ctx, title).id }));
  expect(await pickers(ctx)).toEqual(inEveryPicker([title, "shop", "shop"]));
  ctx.before = { ...projectNamed(ctx, title) };
  await openProjects(ctx, title);
  await chooseRow(ctx, "Archive");
});

step("{string} is no longer offered in the project pickers", async (ctx: World, title: string) => {
  expect(projectNamed(ctx, title).archivedAt).toBeDefined();
  expect(await pickers(ctx)).toEqual(inEveryPicker(["shop", "shop"]));
});

step("its threads, settings and files are kept", (ctx: PinsWorld) => {
  // The archive is all the MC was asked for: nothing was removed or written.
  expect(projectsMc(ctx).mutations).toEqual([
    { type: "project.update", projectId: ctx.before!.id, archived: true },
  ]);
  const { archivedAt: _, ...kept } = projectNamed(ctx, ctx.before!.title);
  expect(kept).toEqual(ctx.before!);
  expect(listedTitles(ctx)).toEqual(["Fix login"]);
  expect(ctx.fake!.calls.map((call) => call.method)).not.toContainEqual(
    expect.stringMatching(/^(writeFile|deleteProject|deleteThread|archiveThread)$/),
  );
});

/** The project's row in Settings > Projects. */
const settingsRow = (ctx: World, title: string) =>
  sectionState(ctx).lines.find((line) => line.trim().startsWith(title));

step(
  "Settings lists {string} marked {string}, with {string} on its page",
  async (ctx: World, title: string, marked: string, back: string) => {
    await openProjects(ctx);
    expect(settingsRow(ctx, title)).toContain(` ${marked} · /work/${HERE}/${title}`);
    await openProjects(ctx, title);
    expect(controls(ctx)).toEqual(["Pin", back]);
    await chooseRow(ctx, back);
    expect(await pickers(ctx)).toEqual(inEveryPicker([title, "shop", "shop"]));
    // The command palette has both ways too, for the project of the open thread.
    await selectThread(ctx, "Fix login");
    await chooseCommand(ctx, `Archive project ${title}`);
    expect(await pickers(ctx)).toEqual(inEveryPicker(["shop", "shop"]));
    await selectThread(ctx, "Fix login");
    await chooseCommand(ctx, `${back} project ${title}`);
    expect(await pickers(ctx)).toEqual(inEveryPicker([title, "shop", "shop"]));
  },
);

step(
  "the user adds the folder of {string} as a project from the command palette, the phone or the desktop",
  async (ctx: World, title: string) => {
    expect(await pickers(ctx)).toEqual(inEveryPicker(["shop", "shop"]));
    await addLocalFolder(ctx, projectNamed(ctx, title).workspaceRoot, HERE);
  },
);

step("{string} is no longer archived", async (ctx: World, title: string) => {
  expect(projectNamed(ctx, title).archivedAt).toBeUndefined();
  // The draft opens in the project that has the folder; there is no second one.
  expect(newThread(ctx)?.projectName).toBe(title);
  expect(await pickers(ctx)).toEqual(inEveryPicker(["shop", "shop", title]));
});

step(
  "{string} has checkouts on {string} and {string}",
  (ctx: World, title: string, first: string, second: string) => {
    listProjects(ctx, "api", title);
    const machines = env(ctx).projects.flatMap((project) =>
      project.title === title ? [project.machine] : [],
    );
    expect(machines).toEqual([first, second]);
  },
);

step(
  "{string} has {string} pinned and archived but {string} has neither",
  (ctx: World, machine: string, title: string) => {
    const checkout = env(ctx).projects.find(
      (project) => project.title === title && project.machine === machine,
    )!;
    change(ctx, () => {
      mark(checkout, "pinnedAt", true);
      mark(checkout, "archivedAt", true);
    });
  },
);

step("the user looks at the project pickers", start);

step("{string} is listed, pinned", async (ctx: World, title: string) => {
  expect(await pickers(ctx)).toEqual(inEveryPicker([title, title, "api"]));
  ctx.host!.dispatch("sidebar.scopePicker.toggle");
  await settle(ctx);
  expect(
    select(ctx)
      .options.slice(1)
      .map((option) => option.description),
  ).toEqual([
    "Pinned · On laptop, server",
    `Pinned · /work/laptop/${title}`,
    `Pinned · /work/server/${title}`,
    "/work/laptop/api",
  ]);
});

step(
  "an agent updates {string} through the HAL-C2 project tool with pinned and archived set",
  async (ctx: World, title: string) => {
    listProjects(ctx, title, "shop");
    await openProjects(ctx);
    // The tool changes the MC's row, which reaches the open page.
    change(ctx, () => {
      mark(projectNamed(ctx, title), "pinnedAt", true);
      mark(projectNamed(ctx, title), "archivedAt", true);
    });
    await settle(ctx);
  },
);

step("{string} is pinned and archived", async (ctx: World, title: string) => {
  expect(settingsRow(ctx, title)).toContain(` Pinned · Archived · /work/${HERE}/${title}`);
  await openProjects(ctx, title);
  expect(controls(ctx)).toEqual(["Unpin", "Unarchive"]);
  expect(await pickers(ctx)).toEqual(inEveryPicker(["shop", "shop"]));
});

step("an environment whose MC does not keep project pins and archives", async (ctx: World) => {
  // The terminal asks its MC once, at start: this one is started on the older MC.
  for (const cleanup of ctx.cleanups.splice(0).reverse()) await cleanup();
  delete ctx.app;
  delete ctx.host;
  delete ctx.fake;
  Object.assign(env(ctx), { projectOrganization: false, connected: false });
  listProjects(ctx, "web", "shop");
  await start(ctx);
});

step("the user looks at its projects", (ctx: World) => openProjects(ctx, "web"));

step("no pin or archive control is offered for them", async (ctx: World) => {
  expect(controls(ctx)).toEqual([]);
  // "shop" is on the other machine too, whose MC keeps a pin; an archive takes both.
  await openProjects(ctx, "shop");
  expect(controls(ctx)).toEqual(["Pin"]);
  await pressKey(ctx, "Ctrl+K");
  const titles = palette(ctx).commands.map(({ title }) => title);
  expect(titles).toContain("Rename project web…");
  expect(
    titles.filter((title) => /^(Pin|Unpin|Archive|Unarchive) project web/.test(title)),
  ).toEqual([]);
  expect(titles.filter((title) => /^(Archive|Unarchive) project/.test(title))).toEqual([]);
  await pressKey(ctx, "Esc");
  // Nor does the project's row in a picker name a key for it.
  ctx.host!.dispatch("section.close");
  ctx.host!.dispatch("sidebar.scopePicker.toggle");
  await settle(ctx);
  await highlightProject(ctx, "web");
  expect(await snapshot(ctx)).not.toMatch(/\^⇧P (un)?pin/);
  await highlightProject(ctx, "shop");
  expect(await snapshot(ctx)).toMatch(/\^⇧P pin/);
});

type Verb = "Pin" | "Unpin";

/** Pins or unpins the highlighted row of the open list, which stays open on that row. */
async function pinHighlighted(ctx: World, verb: Verb): Promise<void> {
  const back = verb === "Pin" ? "Unpin" : "Pin";
  expect(await snapshot(ctx)).toMatch(new RegExp(`\\^⇧P ${verb.toLowerCase()}\\b`));
  await pressKey(ctx, "Ctrl+Shift+P");
  await settle(ctx);
  expect(await snapshot(ctx)).toMatch(new RegExp(`\\^⇧P ${back.toLowerCase()}\\b`));
}

/** Moves the highlight of the open picker to `title`'s row, and reads the row highlighted. */
async function highlightProject(ctx: World, title: string) {
  const row = () => select(ctx).options[select(ctx).index]!;
  const { length } = select(ctx).options;
  for (let i = 0; i < length && titleOf(row().label) !== title; i++) await pressKey(ctx, "Down");
  expect(titleOf(row().label)).toBe(title);
  return row;
}

/** Pins or unpins `title` from its row of the open picker. */
async function pinInPicker(ctx: World, title: string, verb: Verb): Promise<void> {
  const row = await highlightProject(ctx, title);
  await pinHighlighted(ctx, verb);
  expect(titleOf(row().label)).toBe(title);
  expect(row().description.startsWith("Pinned · ")).toBe(verb === "Pin");
  await pressKey(ctx, "Esc");
}

/** The places a project is chosen, each opened as a user does, with the pin it has there. */
const PLACES: Record<string, (ctx: World, title: string, verb: Verb) => Promise<void>> = {
  "its row in a new thread's project choice": async (ctx, title, verb) => {
    await chooseCommand(ctx, "New thread");
    await settle(ctx);
    await chooseCommand(ctx, "Change project");
    await settle(ctx);
    await pinInPicker(ctx, title, verb);
    ctx.host!.dispatch("newThread.cancel");
  },
  "the new-thread project list, with mod+shift+p on the highlighted row": async (
    ctx,
    title,
    verb,
  ) => {
    await chooseCommand(ctx, "New thread in...");
    const { commands } = palette(ctx);
    const row = () => palette(ctx).commands[palette(ctx).index]!;
    const named = () => titleOf(row().title) === title;
    for (let i = 0; i < commands.length && !named(); i++) await pressKey(ctx, "Down");
    expect(named()).toBe(true);
    await pinHighlighted(ctx, verb);
    expect(named()).toBe(true);
    expect(row().hint).toBe(verb === "Pin" ? "Pinned" : "");
    await pressKey(ctx, "Esc");
    await pressKey(ctx, "Esc");
  },
  "the command palette": async (ctx, title, verb) => {
    await selectThread(ctx, "Fix login");
    await chooseCommand(ctx, `${verb} project ${title}`);
    await settle(ctx);
  },
  "the sidebar's project filter": async (ctx, title, verb) => {
    ctx.host!.dispatch("sidebar.scopePicker.toggle");
    await settle(ctx);
    await pinInPicker(ctx, title, verb);
  },
  "Settings > Projects": async (ctx, title, verb) => {
    await openProjects(ctx, title);
    await chooseRow(ctx, verb);
    ctx.host!.dispatch("section.close");
  },
};

step(
  /^the user pins "([^"]+)" from (.+)$/,
  async (ctx: PinsWorld, title: string, place: string) => {
    listProjects(ctx, "api", title);
    change(ctx, () => void addThread(ctx, "Fix login", { projectId: projectNamed(ctx, title).id }));
    await start(ctx);
    ctx.place = place;
    ctx.before = { ...projectNamed(ctx, title) };
    await PLACES[place]!(ctx, title, "Pin");
  },
);

step(/^"([^"]+)" is pinned$/, async (ctx: PinsWorld, title: string) => {
  expect(projectsMc(ctx).mutations).toEqual([
    { type: "project.update", projectId: ctx.before!.id, pinned: true },
  ]);
  expect(projectNamed(ctx, title).pinnedAt).toBeDefined();
});

step("the same place unpins it", async (ctx: PinsWorld) => {
  const { id, title } = ctx.before!;
  await PLACES[ctx.place!]!(ctx, title, "Unpin");
  expect(projectsMc(ctx).mutations.slice(1)).toEqual([
    { type: "project.update", projectId: id, pinned: false },
  ]);
  expect(projectNamed(ctx, title).pinnedAt).toBeFalsy();
});

/** The project folders of the sidebar with how many threads each holds, top to bottom. */
const folders = (ctx: World) =>
  sidebar(ctx).rows.flatMap((row) =>
    row.kind === "folder" ? [`${titleOf(row.title)} ${row.count}`] : [],
  );

/** Where the folder of `title` is on screen, and its new-thread button. */
async function folderOnScreen(ctx: World, title: string) {
  const at = await findOnScreen(ctx, `▾ ${title}`);
  if (!at) throw new Error(`no folder for "${title}" on screen:\n${await snapshot(ctx)}`);
  const line = (await snapshot(ctx)).split("\n")[at.y]!;
  return { ...at, button: { x: line.indexOf("+", at.x), y: at.y } };
}

/** "Pin" or "Unpin" in the menu of the folder of `title`. */
async function fromFolderMenu(ctx: World, title: string, label: "Pin" | "Unpin"): Promise<void> {
  const { x, y } = await folderOnScreen(ctx, title);
  await rightClick(ctx, { x: x + 2, y });
  await chooseMenuItem(ctx, label);
  await settle(ctx);
}

/** The projects "api", "shop" and "web" with a thread each, that of a pinned `title` settled. */
async function projectsWithThreads(ctx: World, title: string, key: "pinnedAt" | "archivedAt") {
  await start(ctx);
  listProjects(ctx, "api", "shop", "web");
  change(ctx, () => {
    for (const project of ["api", "shop", "web"]) {
      const { id: projectId } = projectNamed(ctx, project);
      const settled = project === title && key === "pinnedAt";
      addThread(ctx, `Work on ${project}`, {
        projectId,
        ...(settled ? { settledOverride: "settled" as const } : {}),
      });
    }
    mark(projectNamed(ctx, title), key, true);
  });
  await settle(ctx);
}

step("{string} is pinned and has no active threads", (ctx: World, title: string) =>
  projectsWithThreads(ctx, title, "pinnedAt"),
);

step("{string} is archived and has an active thread", (ctx: World, title: string) =>
  projectsWithThreads(ctx, title, "archivedAt"),
);

// The folders are the sidebar's once "Boring sidebar (group by project)" is on.
step("the user looks at the sidebar", async (ctx: World) => {
  await ui(ctx);
  await chooseCommand(ctx, "Turn on Boring sidebar (group by project)");
  await settle(ctx);
});

step(
  "{string} has a folder above the other projects, with its new-thread button",
  async (ctx: World, title: string) => {
    expect(folders(ctx)).toEqual([`${title} 0`, "api 1", "shop 1"]);
    const { button } = await folderOnScreen(ctx, title);
    await ctx.app!.click(button.x, button.y);
    await settle(ctx);
    expect(newThread(ctx)?.projectName).toContain(title);
    ctx.host!.dispatch("newThread.cancel");
    await settle(ctx);
  },
);

step("the user can pin or unpin a folder from its menu", async (ctx: World) => {
  await fromFolderMenu(ctx, "web", "Unpin");
  // With no pin and no active thread it has no folder.
  expect(folders(ctx)).toEqual(["api 1", "shop 1"]);
  await fromFolderMenu(ctx, "shop", "Pin");
  expect(folders(ctx)).toEqual(["shop 1", "api 1"]);
  await fromFolderMenu(ctx, "shop", "Unpin");
  expect(folders(ctx)).toEqual(["api 1", "shop 1"]);
  expect(projectNamed(ctx, "web").pinnedAt).toBeFalsy();
});

step("{string} has a folder below the open projects", async (ctx: World, title: string) => {
  expect(folders(ctx)).toEqual(["shop 1", "web 1", `${title} 1`]);
  await folderOnScreen(ctx, title);
  expect(listedTitles(ctx).at(-1)).toBe(`Work on ${title}`);
});
