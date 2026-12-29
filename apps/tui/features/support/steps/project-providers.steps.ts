// Steps for a project's own provider switches (@tui) in
// settings/scopes-and-inheritance.feature.
//
// Two MCs, each with a settings document of its own: "Desktop", which the terminal is
// connected to, and "Laptop", with two checkouts of "hal-c2" and one of "site". The page and
// the pickers have to ask the machine the project is on.
import { expect } from "bun:test";
import { DEFAULT_SERVER_SETTINGS, type OrchestrationThread } from "@hal-c2/contracts";

import { flattenModelOptions } from "../../../src/models.ts";
import { step } from "../../steps.ts";
import { project, PROVIDERS, shell, thread } from "../fakeClient.ts";
import { chooseRow, pageText, sectionState } from "../settingsWorld.ts";
import { pressKey, settle, typeText, type World } from "../world.ts";
import { openOnThread } from "./composer.steps.ts";
import {
  chooseInPicker,
  newThread,
  openModelPicker,
  runPaletteCommand,
  select,
  type ControlsWorld,
} from "./controls.steps.ts";

interface Document {
  settings: Record<string, any>;
  version: number;
}

interface ProvidersWorld extends ControlsWorld {
  providerDocuments?: { Desktop: Document; Laptop: Document };
}

const documents = (ctx: ProvidersWorld) =>
  (ctx.providerDocuments ??= {
    Desktop: { settings: {}, version: 1 },
    Laptop: { settings: {}, version: 1 },
  });

const checkout = (id: string, title: string, machine: "Desktop" | "Laptop") => ({
  ...project,
  id: machine === "Laptop" ? `env-laptop:${id}` : id,
  title,
  workspaceRoot: `/work/${machine.toLowerCase()}/${id}`,
  repositoryIdentity: { canonicalKey: `github.com/acme/${title}` },
  machineId: `env-${machine.toLowerCase()}`,
  machine,
});

const PROJECTS = [
  checkout("hal-c2", "hal-c2", "Desktop"),
  checkout("hal-c2", "hal-c2", "Laptop"),
  checkout("hal-c2-second", "hal-c2", "Laptop"),
  checkout("site", "site", "Laptop"),
];

const threadIn = (projectId: string): OrchestrationThread =>
  ({ ...thread(), projectId, modelSelection: { instanceId: "claude", model: "opus" } }) as never;

/** The terminal on a thread of `projectId`, with both machines there. */
async function openIn(ctx: ProvidersWorld, projectId: string): Promise<void> {
  const held = documents(ctx);
  const detail = threadIn(projectId);
  const machineOf = (id?: string) => (id?.startsWith("env-laptop:") ? held.Laptop : held.Desktop);
  const threads = [{ ...detail, updatedAt: "2026-07-13T00:00:00.000Z" }];
  await openOnThread(ctx, detail, {
    shellSnapshot: {
      ...shell(threads as never, PROJECTS as never),
      machines: [
        { id: "env-desktop", label: "Desktop", online: true },
        { id: "env-laptop", label: "Laptop", online: true },
      ],
    } as never,
    listModels: async () => flattenModelOptions(PROVIDERS),
    getServerConfig: async (_cwd?: string, id?: string) =>
      ({
        settings: { ...DEFAULT_SERVER_SETTINGS, ...machineOf(id).settings },
        providers: PROVIDERS,
        environment: { environmentId: "env-desktop", label: "Desktop", capabilities: {} },
      }) as never,
  });
  const { settings } = ctx.fake!;
  const documentOf = (environmentId?: string) =>
    environmentId === "env-laptop" ? held.Laptop : held.Desktop;
  settings.on("scheduledTasks.list", () => ({ tasks: [] }));
  settings.on("hal-c2.readSettings", (_payload, environmentId) => ({
    ...documentOf(environmentId),
  }));
  settings.on("hal-c2.writeSettings", (payload, environmentId) => {
    const document = documentOf(environmentId);
    if (payload.version !== document.version) throw new Error("settings changed");
    document.settings = payload.settings;
    document.version += 1;
    return { version: document.version };
  });
}

/** The project page of the open thread's project, as the palette opens it. */
async function openProjectPage(ctx: ProvidersWorld): Promise<void> {
  await runPaletteCommand(ctx, "Project settings");
  expect(sectionState(ctx).title).toContain("project · hal-c2");
}

const words = (ctx: World) => pageText(ctx).replace(/\s+/g, " ");
const switchesOf = (document: Document, id: string) =>
  document.settings.projectSettingsOverrides?.[id]?.providerInstances;

const turnedOff = (ids: ReadonlyArray<string>) => ({
  projectSettingsOverrides: Object.fromEntries(
    ids.map((id) => [id, { autoPull: true, providerInstances: { codex: { enabled: false } } }]),
  ),
});

step(
  'the user is editing settings for the project "hal-c2" on "Laptop"',
  async (ctx: ProvidersWorld) => {
    await openIn(ctx, "env-laptop:hal-c2");
    await openProjectPage(ctx);
    expect(words(ctx)).toMatch(/Providers Codex On Claude On/);
  },
);

step('the user turns the "Codex" provider off', async (ctx: ProvidersWorld) => {
  await chooseRow(ctx, "Codex");
});

step('"Codex" is off for every checkout of "hal-c2" on "Laptop"', async (ctx: ProvidersWorld) => {
  await settle(ctx);
  expect(words(ctx)).toContain("Codex Off · this project");
  const { Laptop } = documents(ctx);
  for (const id of ["hal-c2", "hal-c2-second"]) {
    expect(switchesOf(Laptop, id)).toEqual({ codex: { enabled: false } });
  }
});

step('"Codex" stays on for the other projects on "Laptop"', (ctx: ProvidersWorld) => {
  const { Laptop, Desktop } = documents(ctx);
  expect(switchesOf(Laptop, "site")).toBeUndefined();
  // The environment's own switch is untouched, and so is the other machine.
  expect(Object.keys(Laptop.settings)).toEqual(["projectSettingsOverrides"]);
  expect(Desktop).toEqual({ settings: {}, version: 1 });
});

step(
  'the project "hal-c2" turned "Codex" off while the environment has it on',
  async (ctx: ProvidersWorld) => {
    documents(ctx).Laptop.settings = turnedOff(["hal-c2", "hal-c2-second"]);
    await openIn(ctx, "env-laptop:hal-c2");
    await openProjectPage(ctx);
    expect(words(ctx)).toContain("Codex Off · this project");
  },
);

step('the user resets the "Codex" switch for "hal-c2"', async (ctx: ProvidersWorld) => {
  await chooseRow(ctx, "Clear project override: Codex");
});

step('"Codex" follows the environment\'s value for "hal-c2" again', async (ctx: ProvidersWorld) => {
  await settle(ctx);
  expect(words(ctx)).toMatch(/Providers Codex On Claude On/);
  expect(pageText(ctx)).not.toContain("Clear project override");
  // Handed back, not set to what the environment has now; the project's other settings stay.
  expect(documents(ctx).Laptop.settings.projectSettingsOverrides).toEqual({
    "hal-c2": { autoPull: true },
    "hal-c2-second": { autoPull: true },
  });
});

step('the project "hal-c2" turned "Codex" off', (ctx: ProvidersWorld) => {
  // On both machines, so that each picker has to ask the one its project is on.
  documents(ctx).Desktop.settings = turnedOff(["hal-c2"]);
  documents(ctx).Laptop.settings = turnedOff(["hal-c2"]);
});

step('the user picks a model for a thread in "hal-c2"', async (ctx: ProvidersWorld) => {
  await openIn(ctx, "env-laptop:hal-c2");
  await openModelPicker(ctx);
});

const offered = (ctx: World) => select(ctx).options.map((option) => option.label);

step('no "Codex" model can be chosen', async (ctx: ProvidersWorld) => {
  // The running thread on the other machine.
  expect(offered(ctx)).toEqual(["Opus"]);
  await pressKey(ctx, "Esc");
  // A model named in its message.
  await typeText(ctx, "@");
  await settle(ctx);
  await typeText(ctx, "opus");
  await settle(ctx);
  expect(offered(ctx)).toEqual(["◇ Opus"]);
  for (let i = 0; i < 4; i += 1) await pressKey(ctx, "Backspace");
  await typeText(ctx, "gpt");
  await settle(ctx);
  expect(select(ctx).query).toBe("gpt");
  expect(offered(ctx)).toEqual([]);
  await pressKey(ctx, "Esc");
  // A new thread in the same project, whose default is one of Codex's.
  await pressKey(ctx, "Ctrl+N");
  await settle(ctx);
  expect(newThread(ctx)?.projectKey).toBe("local:env-laptop:hal-c2");
  await openModelPicker(ctx);
  expect(offered(ctx)).toEqual(["Opus"]);
  await chooseInPicker(ctx, "Opus");
  await pressKey(ctx, "Esc");
  // A scheduled task of the project on this machine: neither its first model nor its picker.
  ctx.host!.dispatch("section.open", { id: "scheduledTasks" });
  await settle(ctx);
  await chooseRow(ctx, "+ New task");
  expect(words(ctx)).toContain("Model Claude · Opus");
  await chooseRow(ctx, "Model");
  expect(words(ctx)).toContain("Claude · Opus");
  expect(words(ctx)).not.toContain("Codex");
});
