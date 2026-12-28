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
import { chooseCommand, listedTitles, palette, selectThread } from "../threadUi.ts";
import { pressKey, settle, type World } from "../world.ts";
import { addLocalFolder } from "./projects.steps.ts";

interface PinsWorld extends World {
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

const inEveryPicker = (titles: string[]) => ({
  filter: titles,
  newThread: titles,
  palette: titles,
  scheduledTasks: titles,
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
});
