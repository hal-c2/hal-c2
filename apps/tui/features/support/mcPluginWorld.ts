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
  /** Its UI parts (`PluginContributions`): pages, thread kinds, slots, a settings page. */
  contributes?: Record<string, unknown>;
  /** Changes with each package the MC runs: a client fetches its parts again. */
  revision?: string;
}

/** Another environment this MC is linked to, with the plugins it runs. */
export interface FakePluginEnvironment {
  readonly id: string;
  readonly label: string;
  /** Offline, it sends no plugins. */
  online: boolean;
  list: FakePlugin[];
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
  /** Linked environments (plugins/plugin-contributions.feature, "Pages are tabs"). */
  environments: FakePluginEnvironment[];
  /** Environments whose `plugins.file` fails ("" is this machine). */
  unfetchable: Set<string>;
  /**
   * UI part files by path, in place of what `reviewsSource` makes; one that a single
   * environment serves is `<environment>:<path>`.
   */
  files: Map<string, string>;
}

/**
 * A plugin page as a plugin writes it for the terminal: QtQuick types only. It keeps a
 * filter (its state), asks its MC (`ask`), follows the `reviews` topic and opens threads.
 */
export const reviewsSource = (version: string) => `import QtQuick

Item {
    id: page
    objectName: "reviewsPage"
    property var plugin
    property string filter: ""
    property var reviews: null
    property string answer: ""
    property var other: null
    flexDirection: "column"

    function ask(environment) {
        page.plugin.call("reviews", { state: "failed" }, (result, error) => { page.answer = error ? "error: " + error : result.from }, environment)
    }
    function watchAgain() {
        page.plugin.watch("reviews", value => { page.other = value })
    }
    function open(threadId) {
        page.plugin.openThread(threadId)
    }
    Component.onCompleted: {
        page.plugin.watch("reviews", value => { page.reviews = value })
    }

    Text { objectName: "reviewsVersion"; text: "Reviews v${version}" }
    Text { objectName: "reviewsEnvironments"; text: page.plugin.environments.join(",") }
    Text { objectName: "reviewsList"; text: page.reviews === null ? "No reviews yet" : "Reviews: " + page.reviews.join(",") }
    Text { objectName: "reviewsFilter"; text: page.filter === "" ? "All reviews" : "Only " + page.filter + " reviews" }
}
`;

/** The page's file, as `contributes.pages` names it. */
export const REVIEWS_PAGE = "ui/ReviewsPage.qml";

/** The plugin adds a page called `title` (its file is `reviewsSource`). */
export function addPage(target: FakePlugin, title: string): void {
  target.contributes = {
    ...target.contributes,
    pages: [{ id: title.toLowerCase(), title, qml: REVIEWS_PAGE }],
  };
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
    environments: [],
    unfetchable: new Set(),
    files: new Map(),
  };
  ctx.mcPlugin = created;
  const fake = mc(ctx);
  // What each machine runs, as its MC publishes it ("" is this machine).
  const listOf = (environmentId: string | undefined) =>
    !environmentId
      ? created.list
      : (created.environments.find((known) => known.id === environmentId)?.list ?? []);
  fake.pluginsOf = (environmentId) =>
    environmentId === "" ||
    created.environments.some((known) => known.id === environmentId && known.online)
      ? listOf(environmentId)
      : null;
  fake.on("plugins.file", (payload, environmentId) => {
    if (created.unfetchable.has(environmentId ?? "")) throw new Error("the environment is offline");
    const target = listOf(environmentId).find((known) => known.id === payload.id);
    if (!target) throw new Error(`no plugin "${payload.id}"`);
    return {
      path: payload.path,
      encoding: "utf8",
      content:
        created.files.get(`${environmentId ?? ""}:${payload.path}`) ??
        created.files.get(payload.path) ??
        reviewsSource(target.version),
      revision: target.revision ?? target.version,
    };
  });
  // Answers with the environment that ran it, so a page can tell its MCs apart.
  fake.on("plugins.call", (_payload, environmentId) => ({ from: environmentId ?? "local" }));
  const find = (id: string) => {
    const found = created.list.find((known) => known.id === id);
    if (!found) throw new Error(`no plugin "${id}"`);
    return found;
  };
  // A change is published to whoever follows the plugins, as the MC does.
  const onChange = (method: string, handler: (payload: any) => unknown) =>
    fake.on(method, (payload, environmentId) => {
      const result = handler(payload);
      fake.emitPlugins(environmentId ?? "");
      return result;
    });
  fake.on("plugins.list", () => ({ plugins: structuredClone(created.list) }));
  onChange("plugins.rescan", () => {
    created.list.push(...created.pending.splice(0));
    return { plugins: structuredClone(created.list) };
  });
  onChange("plugins.enable", (payload) => {
    const target = find(payload.id);
    for (const permission of target.permissions) {
      permission.granted ||= (payload.acceptPermissions ?? []).includes(permission.id);
    }
    target.status = "running";
    return { plugin: structuredClone(target) };
  });
  onChange("plugins.disable", (payload) => {
    find(payload.id).status = "disabled";
    return {};
  });
  onChange("plugins.restart", (payload) => {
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
  onChange("plugins.install", () => {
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

/** A shell that is up hears what the MC runs now, as the MC publishes it. */
export async function republish(ctx: PluginWorld): Promise<void> {
  if (!ctx.app) return;
  mc(ctx).emitPlugins("");
  await settle(ctx);
}
