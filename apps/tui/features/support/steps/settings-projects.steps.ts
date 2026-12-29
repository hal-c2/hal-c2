// settings/projects.feature (@tui): renaming and removing a project from its
// Settings page when it has a checkout on each of two machines. The terminal
// lists one row per machine; the page's Name row and Remove row act on all of a
// project's checkouts (src/host/projectCheckouts.ts). The fake MC of
// projectsWorld.ts keeps what each machine was asked.
import { expect } from "bun:test";

import type { Environments, KnownEnvironment } from "../../../src/environments.ts";
import { step } from "../../steps.ts";
import { addProject, env, ui } from "../environment.ts";
import { projectsMc } from "../projectsWorld.ts";
import { chooseCommand, sidebar } from "../threadUi.ts";
import { chooseRow, fillField, listedProjects, pageText, sectionState } from "../settingsWorld.ts";
import { pressKey, settle, type World } from "../world.ts";

const status = (ctx: World) => ctx.host!.state.get("status") as { kind: string; text: string };
const checkouts = (ctx: World, title: string) =>
  env(ctx).projects.filter((project) => project.title === title);
const mutations = (ctx: World) => projectsMc(ctx).mutations;

step(
  "the user has the project {string} with checkouts on {string} and {string}",
  (ctx: World, title: string, first: string, second: string) => {
    env(ctx).machines = [first, second].map((label) => ({
      id: `env-${label}`,
      label,
      online: true,
      projectOrganization: true,
    }));
    // One repository checked out on both machines is what makes them one project.
    for (const machine of [first, second]) {
      addProject(ctx, title, machine).repositoryIdentity = {
        canonicalKey: `github.com/acme/${title}`,
      };
    }
    projectsMc(ctx);
    // The list of environments this terminal can be on: the machine it is on.
    const here: KnownEnvironment = {
      key: first,
      label: first,
      origin: `https://${first}`,
      route: "thisMachine",
      machine: undefined,
      current: true,
      removable: false,
      extendable: false,
      learned: [],
      origins: [`https://${first}`],
    };
    const environments = { list: async () => [here] } as unknown as Environments;
    ctx.hostOptions = { ...ctx.hostOptions, environments };
    // Ctrl+Enter and Ctrl+Shift+P are keys of their own, as in a modern terminal.
    ctx.kittyKeyboard = true;
  },
);

step("both environments are connected", async (ctx: World) => {
  await ui(ctx);
  await settle(ctx);
});

/** Open the project's page as a user would: the Projects list, then the row of its checkout here. */
async function openProject(ctx: World, title: string): Promise<void> {
  if (sectionState(ctx).open) ctx.host!.dispatch("section.close");
  await chooseCommand(ctx, "Projects");
  await settle(ctx);
  const first = env(ctx).machines[0]!.label;
  await chooseRow(ctx, `${title} · ${first}`);
  expect(sectionState(ctx).title).toBe(`project · ${title} · ${first}`);
}

step(
  "the user renames {string} to {string} in settings",
  async (ctx: World, from: string, to: string) => {
    await openProject(ctx, from);
    await chooseRow(ctx, "Name");
    expect(sectionState(ctx).input).toMatchObject({ label: "Project name", value: from });
    await fillField(ctx, to);
  },
);

step(
  "{string} is shown for the checkouts on {string} and {string}",
  async (ctx: World, name: string, first: string, second: string) => {
    await settle(ctx);
    // Each machine was asked once, for its own checkout.
    expect(mutations(ctx)).toEqual([
      { type: "project.update", projectId: `p-shop-${first}`, title: name },
      { type: "project.update", projectId: `p-shop-${second}`, title: name },
    ]);
    expect(checkouts(ctx, name).map((project) => project.machine)).toEqual([first, second]);
    expect(checkouts(ctx, "shop")).toEqual([]);
    expect(status(ctx)).toEqual({ kind: "success", text: `Project renamed to ${name}.` });
    // The page and the list name the new title for both.
    expect(sectionState(ctx).title).toBe(`project · ${name} · ${first}`);
    expect(sidebar(ctx).projects.map((entry) => entry.displayName)).not.toContain("shop");
  },
);

step("the user clears the name of {string} in settings", async (ctx: World, title: string) => {
  await openProject(ctx, title);
  await chooseRow(ctx, "Name");
  await fillField(ctx, "");
});

step("the user is told the project title cannot be empty", async (ctx: World) => {
  const screen = await settle(ctx);
  expect(status(ctx)).toEqual({ kind: "warning", text: "Project title cannot be empty." });
  expect(screen).toContain("Project title cannot be empty.");
  // Nothing was sent to either machine.
  expect(mutations(ctx)).toEqual([]);
});

step("the name stays {string}", async (ctx: World, name: string) => {
  await settle(ctx);
  expect(checkouts(ctx, name)).toHaveLength(2);
  expect(env(ctx).projects.every((project) => project.title === name)).toBe(true);
  expect(sectionState(ctx).title).toBe(`project · ${name} · ${env(ctx).machines[0]!.label}`);
  expect(pageText(ctx)).toContain(name);
});

step("the user removes {string} everywhere and confirms", async (ctx: World, title: string) => {
  await openProject(ctx, title);
  await chooseRow(ctx, "Remove project…");
  const ask = ctx.host!.state.get("select") as {
    open: boolean;
    title: string;
    options: Array<{ label: string; description?: string }>;
  };
  // It asks first, naming every checkout it removes and that the folders stay.
  expect(ask.title).toBe(`remove ${title} everywhere? its files on disk are kept`);
  expect(ask.options.map((option) => option.label)).toEqual([
    `Keep ${title}`,
    `Remove ${title} everywhere`,
  ]);
  expect(ask.options[1]!.description).toContain("2 checkouts on laptop and server");
  expect(mutations(ctx)).toEqual([]);
  await pressKey(ctx, "Down");
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

step(
  "{string} is no longer listed on {string} or {string}",
  async (ctx: World, title: string, first: string, second: string) => {
    const screen = await settle(ctx);
    expect(mutations(ctx)).toEqual([
      { type: "project.delete", projectId: `p-shop-${first}` },
      { type: "project.delete", projectId: `p-shop-${second}` },
    ]);
    expect(env(ctx).projects).toEqual([]);
    expect(sidebar(ctx).projects.map((entry) => entry.displayName)).not.toContain(title);
    expect(
      screen
        .split("\n")
        .filter((line) => !line.includes(`Removed ${title}`))
        .join("\n"),
    ).not.toContain(title);
  },
);

step("no files are deleted on either machine", async (ctx: World) => {
  expect(status(ctx)).toEqual({
    kind: "success",
    text: "Removed shop everywhere; its folders are untouched.",
  });
  // The MC was only asked to forget the projects: nothing wrote or removed files.
  expect(ctx.fake!.calls.map((call) => call.method)).not.toContainEqual(
    expect.stringMatching(/^(writeFile|terminalWrite|deleteFile|removeFile)$/),
  );
  for (const call of ctx.fake!.calls.filter((entry) => entry.method === "deleteProject")) {
    expect(call.args).toHaveLength(1);
  }
});

// --- One environment's projects (settings/scopes-and-inheritance.feature) ------------------

step(
  "the user has environments {string} and {string}",
  (ctx: World, first: string, second: string) => {
    env(ctx).machines = [first, second].map((label) => ({
      id: `env-${label}`,
      label,
      online: true,
      projectOrganization: true,
    }));
  },
);

step("the project {string} has a checkout on each environment", (ctx: World, title: string) => {
  for (const machine of env(ctx).machines) addProject(ctx, title, machine.label);
  projectsMc(ctx);
});

step(
  "only {string} is checked out on the selected environment {string}",
  async (ctx: World, title: string, label: string) => {
    const { projects } = env(ctx);
    const rest = projects.filter((project) => project.machine !== label);
    projects.splice(0, projects.length, ...rest);
    addProject(ctx, title, label);
    await ui(ctx);
    await chooseCommand(ctx, "Projects");
    await settle(ctx);
    // Every machine's, until the user picks one.
    expect(pageText(ctx)).toMatch(/Machine\s+All machines/);
    expect(listedProjects(ctx)).toHaveLength(2);
    for (let turn = 0; turn < 3 && !pageText(ctx).match(`Machine\\s+${label}`); turn += 1) {
      await chooseRow(ctx, "Machine");
    }
    expect(pageText(ctx)).toMatch(new RegExp(`Machine\\s+${label}`));
    ctx.host!.dispatch("section.close");
    await settle(ctx);
  },
);

step("the user opens Projects in settings", async (ctx: World) => {
  await chooseCommand(ctx, "Projects");
  await settle(ctx);
});

step(
  "opening {string} keeps {string} selected",
  async (ctx: World, title: string, label: string) => {
    await chooseRow(ctx, `${title} · ${label}`);
    expect(sectionState(ctx).title).toBe(`project · ${title} · ${label}`);
    await pressKey(ctx, "Escape");
    await settle(ctx);
    expect(sectionState(ctx).title).toBe("projects");
    expect(pageText(ctx)).toMatch(new RegExp(`Machine\\s+${label}`));
    expect(listedProjects(ctx)).toEqual([`${title} · ${label}`]);
  },
);
