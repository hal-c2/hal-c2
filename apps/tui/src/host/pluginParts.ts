// The UI parts of the plugins the MCs run (`contributes` in PluginEntry), hosted in the
// terminal: the same QML files the desktop loads, fetched with `plugins.file` and built by
// the shell's own QML engine (opentui-qml). A part written with QtQuick types draws in the
// terminal; one that needs what the terminal does not have (Ljós or HalC2.Bricks types)
// fails to build and its tab says why, as any part that fails does.
//
// A page a plugin adds is a tab beside the threads (`Shell.state.pluginTabs`). The same
// version of a plugin on several environments is one tab whose page reaches each of them;
// versions side by side are a tab each, named after its environment. A page is built the
// first time its tab is shown and kept, hidden, while another tab is, so it keeps its state.
import type { PluginEntry, PluginPage } from "@hal-c2/contracts";
import type { PropertyMap } from "opentui-qml";

import type { TuiClient } from "../connection.ts";
import { environmentOf, type Machine, type MachineList } from "./sections/shared.ts";

/** What the host needs from the QML engine to build a part. */
export interface PartPort {
  /**
   * Build the QML document `source` (called `name` in errors) under the shell object
   * named `place`, with `properties` set before its bindings run. Throws what failed.
   */
  readonly mount: (
    place: string,
    name: string,
    source: string,
    properties: Readonly<Record<string, unknown>>,
  ) => MountedPart;
}

export interface MountedPart {
  readonly show: (visible: boolean) => void;
  readonly destroy: () => void;
}

/** One tab a plugin page adds, as `Shell.state.pluginTabs.tabs` lists it. */
export interface TuiPluginTab {
  /** `<plugin>/<page>@<version>`: a new version is a new tab. */
  readonly key: string;
  readonly title: string;
  /** The environments its page reaches (ids). */
  readonly environments: ReadonlyArray<string>;
  /** Why its page is not shown, once it was asked for; null while it is (or is loading). */
  readonly error: string | null;
}

/** Published under `pluginTabs`; `selected` is "" while the threads are shown. */
export interface TuiPluginTabsState {
  readonly tabs: ReadonlyArray<TuiPluginTab>;
  readonly selected: string;
}

export const NO_PLUGIN_TABS: TuiPluginTabsState = { tabs: [], selected: "" };

/** The shell object pages are built under (ShellWindow). */
export const PAGES_PLACE = "pluginPages";

interface Tab {
  readonly key: string;
  readonly plugin: PluginEntry;
  readonly page: PluginPage;
  readonly machines: Machine[];
  title: string;
}

interface Built {
  /** The package revision it was built from: a new one builds it again. */
  readonly revision: string | null;
  readonly part: MountedPart | null;
  readonly error: string | null;
  readonly unwatch: () => void;
}

interface Topic {
  value: unknown;
  readonly watchers: Map<number, (value: unknown) => void>;
  stop: () => void;
}

export interface PluginPartsOptions {
  readonly client: Pick<TuiClient, "mcCall" | "subscribePlugins" | "subscribePluginTopic">;
  /** The machines whose plugins add tabs, followed as they come and go. */
  readonly machines: MachineList;
  readonly state: PropertyMap;
  /** Show the thread; opening one shows the threads, so the tab is left. */
  readonly openThread: (threadId: string) => void;
  /** The threads or a page came into view. */
  readonly selected: () => void;
}

const message = (error: unknown) => (error instanceof Error ? error.message : String(error));

export function createPluginParts(options: PluginPartsOptions) {
  const { client, state } = options;
  const pending = new Set<Promise<unknown>>();
  const track = <T>(request: Promise<T>): Promise<T> => {
    const done = () => void pending.delete(request);
    pending.add(request);
    request.then(done, done);
    return request;
  };
  let port: PartPort | null = null;
  let machines: ReadonlyArray<Machine> = [];
  /** Each followed machine's plugins subscription, by machine id. */
  const follows = new Map<string, () => void>();
  let stopFollowingMachines: (() => void) | null = null;
  const lists = new Map<string, ReadonlyArray<PluginEntry>>();
  /** Fetched sources by `<machine>|<plugin>|<revision>|<path>`: the text, or why not. */
  const sources = new Map<string, { readonly text: string } | { readonly error: string }>();
  const fetching = new Set<string>();
  const built = new Map<string, Built>();
  const topics = new Map<string, Topic>();
  let watchSeq = 0;
  let tabs: Tab[] = [];
  let selected = "";
  /** The environment of the selected tab, which it follows to a new version. */
  let selectedOn = "";

  const sourceKey = (machine: Machine, plugin: PluginEntry, path: string) =>
    `${machine.id}|${plugin.id}|${plugin.revision ?? plugin.version ?? ""}|${path}`;

  const tabsNow = (): Tab[] => {
    const byKey = new Map<string, Tab>();
    for (const machine of machines) {
      for (const plugin of lists.get(machine.id) ?? []) {
        if (plugin.status !== "running") continue;
        for (const page of plugin.contributes?.pages ?? []) {
          const key = `${plugin.id}/${page.id}@${plugin.version ?? ""}`;
          const tab = byKey.get(key) ?? { key, plugin, page, machines: [], title: page.title };
          tab.machines.push(machine);
          byKey.set(key, tab);
        }
      }
    }
    const all = [...byKey.values()];
    for (const tab of all) {
      const versions = all.filter(
        (other) => other.plugin.id === tab.plugin.id && other.page.id === tab.page.id,
      );
      if (versions.length > 1) tab.title = `${tab.page.title} · ${tab.machines[0]!.label}`;
    }
    return all;
  };

  const errorOf = (tab: Tab): string | null => {
    const made = built.get(tab.key);
    if (made?.error) return made.error;
    const fetched = sources.get(sourceKey(tab.machines[0]!, tab.plugin, tab.page.qml));
    return fetched && "error" in fetched
      ? `The page of ${tab.plugin.name} could not be fetched: ${fetched.error}`
      : null;
  };

  const publish = () => {
    state.set("pluginTabs", {
      tabs: tabs.map((tab) => ({
        key: tab.key,
        title: tab.title,
        environments: tab.machines.map((machine) => machine.id),
        error: errorOf(tab),
      })),
      selected,
    } satisfies TuiPluginTabsState);
  };

  // --- Topics: one subscription per environment, plugin and topic, shared by its parts ---

  const watch = (
    machine: Machine,
    pluginId: string,
    topic: string,
    onValue: (value: unknown) => void,
  ): number => {
    const key = `${machine.id}|${pluginId}|${topic}`;
    const handle = (watchSeq += 1);
    let shared = topics.get(key);
    if (shared) {
      shared.watchers.set(handle, onValue);
      onValue(shared.value);
      return handle;
    }
    const watchers = new Map([[handle, onValue]]);
    const created: Topic = { value: null, watchers, stop: () => {} };
    topics.set(key, created);
    created.stop = client.subscribePluginTopic(
      pluginId,
      topic,
      (value) => {
        created.value = value;
        for (const watcher of created.watchers.values()) watcher(value);
      },
      environmentOf(machine),
    );
    return handle;
  };

  const unwatch = (handle: number) => {
    for (const [key, topic] of topics) {
      if (!topic.watchers.delete(handle)) continue;
      if (topic.watchers.size === 0) {
        topic.stop();
        topics.delete(key);
      }
      return;
    }
  };

  /** The `plugin` a part is given (PluginContext on the desktop). */
  const contextFor = (tab: Tab) => {
    const handles = new Set<number>();
    const machineOf = (environment?: string) =>
      tab.machines.find((machine) => machine.id === environment) ?? tab.machines[0]!;
    const context = {
      id: tab.plugin.id,
      version: tab.plugin.version,
      environments: tab.machines.map((machine) => machine.id),
      call: (
        method: string,
        input: unknown,
        done?: (result: unknown, error: string | null) => void,
        environment?: string,
      ) => {
        void track(
          client.mcCall(
            "plugins.call",
            { id: tab.plugin.id, method, input: input ?? {} },
            environmentOf(machineOf(environment)),
          ),
        ).then(
          (result) => done?.(result, null),
          (error) => done?.(null, message(error)),
        );
      },
      watch: (topic: string, onValue: (value: unknown) => void, environment?: string) => {
        const handle = watch(machineOf(environment), tab.plugin.id, topic, onValue);
        handles.add(handle);
        return handle;
      },
      unwatch: (handle: number) => {
        handles.delete(handle);
        unwatch(handle);
      },
      openThread: (threadId: string) => options.openThread(threadId),
    };
    return {
      context,
      unwatchAll: () => {
        for (const handle of handles) unwatch(handle);
        handles.clear();
      },
    };
  };

  // --- Building pages ---------------------------------------------------------------------

  const drop = (key: string) => {
    const made = built.get(key);
    if (!made) return;
    built.delete(key);
    made.unwatch();
    made.part?.destroy();
  };

  /** Build the selected tab's page once its source is here; show it, hide the others. */
  const build = () => {
    const tab = tabs.find((known) => known.key === selected);
    if (tab && port) {
      const fetched = sources.get(sourceKey(tab.machines[0]!, tab.plugin, tab.page.qml));
      const revision = tab.plugin.revision ?? null;
      const made = built.get(tab.key);
      if (made && made.revision !== revision) drop(tab.key);
      if (!built.has(tab.key) && fetched && "text" in fetched) {
        const { context, unwatchAll } = contextFor(tab);
        try {
          const part = port.mount(
            PAGES_PLACE,
            `${tab.machines[0]!.id}/${tab.plugin.id}@${tab.plugin.version ?? ""}/${tab.page.qml}`,
            fetched.text,
            { plugin: context },
          );
          built.set(tab.key, { revision, part, error: null, unwatch: unwatchAll });
        } catch (error) {
          unwatchAll();
          built.set(tab.key, {
            revision,
            part: null,
            error: `${tab.plugin.name} failed: ${message(error)}`,
            unwatch: () => {},
          });
        }
      }
    }
    for (const [key, made] of built) made.part?.show(key === selected);
  };

  /** Fetch each tab's page from the first environment that runs it, once per revision. */
  const fetchPages = () => {
    for (const tab of tabs) {
      const machine = tab.machines[0]!;
      const key = sourceKey(machine, tab.plugin, tab.page.qml);
      if (sources.has(key) || fetching.has(key)) continue;
      fetching.add(key);
      void track(
        client.mcCall<{ content: string; encoding?: string }>(
          "plugins.file",
          { id: tab.plugin.id, path: tab.page.qml },
          environmentOf(machine),
        ),
      )
        .then(
          (file) => {
            sources.set(key, {
              text:
                file.encoding === "base64"
                  ? Buffer.from(file.content, "base64").toString("utf8")
                  : file.content,
            });
          },
          (error) => sources.set(key, { error: message(error) }),
        )
        .finally(() => {
          fetching.delete(key);
          build();
          publish();
        });
    }
  };

  const select = (key: string) => {
    const tab = tabs.find((known) => known.key === key);
    selected = tab ? key : "";
    selectedOn = tab?.machines[0]?.id ?? "";
    build();
    publish();
    options.selected();
  };

  /** A machine's list changed: retab. */
  const relist = (machineId: string, plugins: ReadonlyArray<PluginEntry>) => {
    lists.set(machineId, plugins);
    // A page that could not be fetched is asked for again once its environment answers.
    for (const [key, fetched] of sources) {
      if (key.startsWith(`${machineId}|`) && "error" in fetched) sources.delete(key);
    }
    retab();
  };

  /** The machines or their lists changed: retab, follow the selected tab, drop what went away. */
  const retab = () => {
    const before = tabs.find((tab) => tab.key === selected);
    tabs = tabsNow();
    for (const key of built.keys()) if (!tabs.some((tab) => tab.key === key)) drop(key);
    if (selected !== "" && !tabs.some((tab) => tab.key === selected)) {
      // A version's tab follows its environment to the version it runs now.
      const follow = tabs.find(
        (tab) =>
          tab.plugin.id === before?.plugin.id &&
          tab.page.id === before?.page.id &&
          tab.machines.some((machine) => machine.id === selectedOn),
      );
      const previousOn = selectedOn;
      select(follow?.key ?? "");
      if (follow) selectedOn = previousOn;
    }
    fetchPages();
    build();
    publish();
  };

  /**
   * Follow every machine's plugins (this one and the members of its cluster): a machine that
   * came is followed, one that went is let go and its tabs with it.
   */
  const followMachines = (next: ReadonlyArray<Machine>) => {
    machines = next;
    for (const [id, stop] of follows) {
      if (next.some((machine) => machine.id === id)) continue;
      stop();
      follows.delete(id);
      lists.delete(id);
    }
    for (const machine of next) {
      if (follows.has(machine.id)) continue;
      follows.set(
        machine.id,
        client.subscribePlugins((plugins) => relist(machine.id, plugins), environmentOf(machine)),
      );
    }
    // Tabs are named after their machines, so a renamed one retabs too.
    retab();
  };

  return {
    attach: (next: PartPort) => {
      port = next;
      stopFollowingMachines ??= options.machines.follow(followMachines);
      // Following delivers the list already known; this read delivers it if it is new.
      void track(options.machines.read().catch(() => undefined));
      publish();
    },
    select,
    /** The next (`by` 1) or previous (-1) tab, the threads counting as the first. */
    cycle: (by: number) => {
      if (tabs.length === 0) return false;
      const keys = ["", ...tabs.map((tab) => tab.key)];
      const at = keys.indexOf(selected);
      select(keys[(at + by + keys.length) % keys.length]!);
      return true;
    },
    selected: () => selected,
    /** Resolves once the lists, pages and calls in flight have landed. */
    settled: async () => {
      while (pending.size > 0) await Promise.allSettled(pending);
    },
    commands: () =>
      tabs.map((tab) => ({
        id: `pluginTab:${tab.key}`,
        title: tab.title,
        hint: tab.plugin.name,
        keywords: `${tab.plugin.name} plugin page tab`,
        action: "pluginTabs.select",
        payload: { key: tab.key },
      })),
    dispose: () => {
      stopFollowingMachines?.();
      for (const stop of follows.values()) stop();
      follows.clear();
      for (const key of built.keys()) drop(key);
      for (const topic of topics.values()) topic.stop();
      topics.clear();
    },
  };
}
