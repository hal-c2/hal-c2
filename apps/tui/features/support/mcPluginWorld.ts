// The MC plugin scenarios' world (plugins/plugin-contributions.feature, plugin-catalog.feature):
// a fake MC that answers `plugins.*` from a list the scenario edits, and helpers to open a
// plugin's page on the plugins page as a user does. The page is src/host/sections/mcPlugins.ts.
import { expect } from "bun:test";

import { mc, pageText, chooseRow, sectionState } from "./settingsWorld.ts";
import { openPluginList, type PluginWorld } from "./pluginWorld.ts";
import { pressKey, settle } from "./world.ts";

export interface FakePlugin {
  id: string;
  name: string;
  version: string;
  description: string;
  author: { name: string };
  screenshots: Array<{ caption: string; path: string }>;
  status: string;
  error?: string;
  lastError?: string;
  sandboxError?: string;
  runsCode?: boolean;
  settingsSchema: Array<{ key: string; label: string; type: string; description?: string }>;
  settings: Record<string, unknown>;
  permissions: Array<{ id: string; label: string; reason: string; granted: boolean }>;
  compileCheck?: { ok: boolean; error?: string };
}

/** What the fake MC runs, and what each `plugins.*` call changed. */
export interface McPluginState {
  list: FakePlugin[];
  /** In the plugins folder, listed once the user looks for them. */
  pending: FakePlugin[];
  /** What `plugins.install` adds. */
  installable: FakePlugin | null;
  refuseSettings: string | null;
  compile: { ok: boolean; error?: string };
  zipPath?: string;
  zipUrl?: string;
  /** The plugin whose page is open. */
  open?: string;
}

export interface McPluginWorld extends PluginWorld {
  mcPlugin?: McPluginState;
}

export const REQUEST_PERMISSION = {
  id: "projects.remotes",
  label: "Read project remotes",
  reason: "to find the pull requests of a project",
  granted: false,
};

export function fakePlugin(id: string, overrides: Partial<FakePlugin> = {}): FakePlugin {
  return {
    id,
    name: id,
    version: "1.2.0",
    description: "Reviews pull requests",
    author: { name: "Ada" },
    screenshots: [],
    status: "running",
    settingsSchema: [],
    settings: {},
    permissions: [],
    ...overrides,
  };
}

/** Whether the scenario runs on a fake MC that serves plugins (not the client's own plugins). */
export const hasMcPlugins = (ctx: PluginWorld): boolean =>
  (ctx as McPluginWorld).mcPlugin !== undefined;

export const state = (ctx: PluginWorld): McPluginState => {
  const found = (ctx as McPluginWorld).mcPlugin;
  if (!found) throw new Error("the scenario's MC runs no plugins yet");
  return found;
};

export function plugin(ctx: PluginWorld, id: string): FakePlugin {
  const found = state(ctx).list.find((known) => known.id === id);
  if (!found) throw new Error(`the MC runs no plugin "${id}"`);
  return found;
}

/** Start the fake MC with its plugin calls; the scenario's MC runs `ids` to begin with. */
export function serveMcPlugins(ctx: McPluginWorld, ids: string[]): McPluginState {
  const created: McPluginState = {
    list: ids.map((id) =>
      fakePlugin(id, {
        screenshots: [{ caption: "The review queue", path: "queue.png" }],
        settingsSchema: [{ key: "reviewers", label: "Reviewers", type: "text" }],
      }),
    ),
    pending: [],
    installable: null,
    refuseSettings: null,
    compile: { ok: true },
  };
  ctx.mcPlugin = created;
  const fake = mc(ctx);
  const find = (id: string) => {
    const found = created.list.find((known) => known.id === id);
    if (!found) throw new Error(`no plugin "${id}"`);
    return found;
  };
  fake.on("plugins.list", () => ({ plugins: structuredClone(created.list) }));
  fake.on("plugins.rescan", () => {
    created.list.push(...created.pending.splice(0));
    return { plugins: structuredClone(created.list) };
  });
  fake.on("plugins.enable", (payload) => {
    const target = find(payload.id);
    for (const permission of target.permissions) {
      permission.granted ||= (payload.acceptPermissions ?? []).includes(permission.id);
    }
    target.status = "running";
    return { plugin: structuredClone(target) };
  });
  fake.on("plugins.disable", (payload) => {
    find(payload.id).status = "disabled";
    return {};
  });
  fake.on("plugins.restart", (payload) => {
    const target = find(payload.id);
    target.status = "running";
    delete target.lastError;
    return { plugin: structuredClone(target) };
  });
  fake.on("plugins.compile", (payload) => {
    find(payload.id).compileCheck = { ...created.compile };
    return { plugin: structuredClone(find(payload.id)) };
  });
  fake.on("plugins.saveSettings", (payload) => {
    if (created.refuseSettings !== null) throw new Error(created.refuseSettings);
    find(payload.id).settings = payload.settings;
    return { plugin: structuredClone(find(payload.id)) };
  });
  fake.on("attachments.createUploadUrl", () => ({
    attachmentId: "attachment-zip",
    relativeUrl: "/attachments/attachment-zip",
  }));
  fake.on("upload", () => undefined);
  fake.on("plugins.install", () => {
    if (!created.installable) throw new Error("not a plugin package");
    created.list.push(created.installable);
    return { plugin: structuredClone(created.installable) };
  });
  return created;
}

/** The page's words: columns are padded and long values wrap, so runs of blanks are joined. */
export const words = (ctx: PluginWorld): string => pageText(ctx).replace(/\s+/g, " ");

/** Open a plugin's own page from the plugins page. */
export async function openPluginPage(ctx: PluginWorld, id: string): Promise<void> {
  const current = state(ctx);
  if (current.open === id && sectionState(ctx).id === "plugins") return;
  await openPluginList(ctx);
  await chooseRow(ctx, id);
  current.open = id;
}

/** Back from a plugin's page to the plugins page. */
export async function closePluginPage(ctx: PluginWorld): Promise<void> {
  await pressKey(ctx, "Esc");
  await settle(ctx);
  delete state(ctx).open;
}

/** Say yes or no to the question the page asks. */
export async function answer(ctx: PluginWorld, yes: boolean): Promise<void> {
  expect(sectionState(ctx).confirm, "the page asks nothing").not.toBeNull();
  await pressKey(ctx, yes ? "y" : "n");
  await settle(ctx);
}

export const question = (ctx: PluginWorld): string =>
  (sectionState(ctx).confirm?.lines.join(" ") ?? "").replace(/\s+/g, " ");

/** The plugin is turned off and asks for a permission when it is turned on. */
export function turnedOff(ctx: PluginWorld, id: string): void {
  Object.assign(plugin(ctx, id), { status: "disabled", permissions: [{ ...REQUEST_PERMISSION }] });
}
