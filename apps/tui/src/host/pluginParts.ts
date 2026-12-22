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
//
// The threads belong to the MC the terminal is connected to, so what a plugin does to them is
// read from that MC's plugins only: a thread it started is marked in the thread list with its
// kind's label (the list is drawn as text, so a kind's `rowMark` part has no place there; the
// planner's mark is its run's state, see plannerThreads.ts, and a review's its state and
// verdict, see reviewThreads.ts) and
// shows the kind's `header` part above its conversation, and the plugin's `sidebar.sections`
// parts sit below the threads. All three follow the plugins list: a plugin that is updated has
// its parts built again, one that stops running takes them away, and its threads go back to
// being ordinary (the ones it kept out of the list included).
import type { PluginEntry, PluginPage, ThreadPluginMark } from "@hal-c2/contracts";
import type { PropertyMap } from "opentui-qml";

import type { TuiClient } from "../connection.ts";
import { createPlannerThreads } from "./plannerThreads.ts";
import { createReviewThreads } from "./reviewThreads.ts";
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

/** The plugin whose threads the terminal marks and heads itself (`plannerThreads.ts`). */
const PLANNER = "planner";
/** The plugin whose review threads the terminal marks and heads itself (`reviewThreads.ts`). */
const CODE_REVIEW = "code-review";

/** The shell object pages are built under (ShellWindow). */
export const PAGES_PLACE = "pluginPages";
/** Where the header of a plugin's thread is built (Conversation). */
export const HEADER_PLACE = "pluginHeader";
/** Where the plugins' `sidebar.sections` parts are built (Sidebar). */
export const SECTIONS_PLACE = "sidebarSections";

/** The thread a header is shown for: `{id, title, plugin}`, as the plugin's QML gets it. */
export interface PluginHeaderThread {
  readonly id: string;
  readonly title: string;
  readonly plugin: ThreadPluginMark;
}

/** Published under `pluginExtras`: why a header or section did not build, for the shell to say. */
export interface TuiPluginExtrasState {
  readonly header: string | null;
  readonly sections: ReadonlyArray<string>;
}

export const NO_PLUGIN_EXTRAS: TuiPluginExtrasState = { header: null, sections: [] };

/** One part of a plugin that is not a page: a thread's header or a slot's section. */
interface Extra {
  /** What it was built for; a different key is a different part. */
  readonly key: string;
  readonly slot: "header" | "sections";
  readonly plugin: PluginEntry;
  readonly machine: Machine;
  readonly path: string;
  readonly properties: Readonly<Record<string, unknown>>;
}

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
  /** What marks or lists the threads changed: the thread list is drawn again. */
  readonly marksChanged: () => void;
  /** Show what publishing the review `key` of the environment would post. */
  readonly openReview: (key: string, environmentId: string | undefined) => void;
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
  /** The open thread, when a plugin started it: what its header is built for. */
  let headerThread: PluginHeaderThread | null = null;
  /** Follows the planner's `threads` while this MC runs it. */
  let planner: ReturnType<typeof createPlannerThreads> | null = null;
  let plannerOn = "";
  /** Follows the code-review plugin's `threads` while this MC runs it. */
  let reviews: ReturnType<typeof createReviewThreads> | null = null;
  let reviewsOn = "";
  const extras = new Map<
    string,
    { readonly extra: Extra; readonly part: MountedPart | null; readonly unwatch: () => void }
  >();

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
  const contextFor = (tab: { readonly plugin: PluginEntry; readonly machines: Machine[] }) => {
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

  /** Fetch a part's source from `machine`, once per revision; what is built from it follows. */
  const ensureSource = (machine: Machine, plugin: PluginEntry, path: string) => {
    const key = sourceKey(machine, plugin, path);
    if (sources.has(key) || fetching.has(key)) return;
    fetching.add(key);
    void track(
      client.mcCall<{ content: string; encoding?: string }>(
        "plugins.file",
        { id: plugin.id, path },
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
        syncExtras();
        publish();
      });
  };

  /** Fetch each tab's page from the first environment that runs it, once per revision. */
  const fetchPages = () => {
    for (const tab of tabs) ensureSource(tab.machines[0]!, tab.plugin, tab.page.qml);
  };

  // --- Marks, headers and sections: what a plugin adds to the threads -----------------------

  /** The MC the terminal is connected to and its plugins, once they are known. */
  const home = (): {
    readonly machine: Machine;
    readonly plugins: ReadonlyArray<PluginEntry>;
  } | null => {
    const machine = machines.find((known) => known.local);
    const plugins = machine ? lists.get(machine.id) : undefined;
    return machine && plugins ? { machine, plugins } : null;
  };
  const running = (id: string) =>
    home()?.plugins.find((plugin) => plugin.id === id && plugin.status === "running") ?? null;
  const kindOf = (mark: ThreadPluginMark) =>
    running(mark.id)?.contributes?.threadKinds?.find((kind) => kind.kind === mark.kind) ?? null;

  /** What the extras are built from (what a failed build was told), by key. */
  const buildFailures = new Map<string, string>();
  let sectionsSignature = "";
  let extrasPublished = "";
  let marksSignature = "";

  const wantedExtras = (): Extra[] => {
    const at = home();
    if (!at) return [];
    const wanted: Extra[] = [];
    const revisionOf = (plugin: PluginEntry) => plugin.revision ?? plugin.version ?? "";
    const plugin = headerThread ? running(headerThread.plugin.id) : null;
    const header = headerThread && kindOf(headerThread.plugin)?.header;
    // The planner's and the reviews' headers are Ljós or use its bricks; the terminal draws
    // its own (`plannerHeader`, `reviewHeader`).
    if (headerThread && plugin && header && plugin.id !== PLANNER && plugin.id !== CODE_REVIEW) {
      wanted.push({
        key: `header|${plugin.id}|${revisionOf(plugin)}|${header}|${headerThread.id}|${headerThread.title}`,
        slot: "header",
        plugin,
        machine: at.machine,
        path: header,
        properties: { thread: { ...headerThread, environmentId: at.machine.id } },
      });
    }
    const sections = at.plugins.flatMap((entry) =>
      entry.status !== "running"
        ? []
        : (entry.contributes?.slots ?? [])
            .filter((slot) => slot.slot === "sidebar.sections")
            .map((slot) => ({ entry, slot })),
    );
    sections.sort(
      (a, b) => (a.slot.order ?? 0) - (b.slot.order ?? 0) || a.entry.id.localeCompare(b.entry.id),
    );
    for (const { entry, slot } of sections) {
      wanted.push({
        key: `sections|${entry.id}|${revisionOf(entry)}|${slot.qml}`,
        slot: "sections",
        plugin: entry,
        machine: at.machine,
        path: slot.qml,
        properties: {},
      });
    }
    return wanted;
  };

  const dropExtra = (key: string) => {
    const made = extras.get(key);
    if (!made) return;
    extras.delete(key);
    made.unwatch();
    made.part?.destroy();
  };

  /**
   * Make what is built match what the plugins ask for now: a header for the open thread, the
   * `sidebar.sections` parts in order. What no longer applies (a plugin updated, stopped or
   * removed, another thread opened) is destroyed, so nothing of it stays on screen.
   */
  const syncExtras = () => {
    const wanted = wantedExtras();
    const keys = new Set(wanted.map((extra) => extra.key));
    // Sections keep the order the plugins gave: any change to the set builds them again.
    const signature = wanted
      .filter((extra) => extra.slot === "sections")
      .map((extra) => extra.key)
      .join("\n");
    const rebuildSections = signature !== sectionsSignature;
    sectionsSignature = signature;
    for (const [key, made] of [...extras]) {
      if (!keys.has(key) || (rebuildSections && made.extra.slot === "sections")) dropExtra(key);
    }
    for (const key of buildFailures.keys()) if (!keys.has(key)) buildFailures.delete(key);
    const problems = new Map(buildFailures);
    for (const extra of wanted) {
      if (extras.has(extra.key) || buildFailures.has(extra.key)) continue;
      const fetched = sources.get(sourceKey(extra.machine, extra.plugin, extra.path));
      if (!fetched) {
        ensureSource(extra.machine, extra.plugin, extra.path);
        // A section waits for the ones before it, which keeps them in order.
        if (extra.slot === "sections") break;
        continue;
      }
      if ("error" in fetched) {
        problems.set(
          extra.key,
          `The ${extra.slot === "header" ? "header" : "section"} of ${extra.plugin.name} could not be fetched: ${fetched.error}`,
        );
        continue;
      }
      if (!port) break;
      const { context, unwatchAll } = contextFor({
        plugin: extra.plugin,
        machines: [extra.machine],
      });
      try {
        const part = port.mount(
          extra.slot === "header" ? HEADER_PLACE : SECTIONS_PLACE,
          `${extra.machine.id}/${extra.plugin.id}@${extra.plugin.version ?? ""}/${extra.path}`,
          fetched.text,
          { plugin: context, ...extra.properties },
        );
        part.show(true);
        extras.set(extra.key, { extra, part, unwatch: unwatchAll });
      } catch (error) {
        unwatchAll();
        const failed = `${extra.plugin.name} failed: ${message(error)}`;
        buildFailures.set(extra.key, failed);
        problems.set(extra.key, failed);
      }
    }
    const header = wanted.find((extra) => extra.slot === "header");
    const next: TuiPluginExtrasState = {
      header: (header && problems.get(header.key)) ?? null,
      sections: wanted.flatMap((extra) =>
        extra.slot === "sections" && problems.has(extra.key) ? [problems.get(extra.key)!] : [],
      ),
    };
    const json = JSON.stringify(next);
    if (json === extrasPublished) return;
    extrasPublished = json;
    state.set("pluginExtras", next);
  };

  /** The thread list is drawn again when a plugin's kinds or what is running changed. */
  const announceMarks = () => {
    const at = home();
    const signature = JSON.stringify(
      at
        ? at.plugins.flatMap((plugin) =>
            plugin.status === "running" ? [[plugin.id, plugin.contributes?.threadKinds ?? []]] : [],
          )
        : null,
    );
    if (signature === marksSignature) return;
    marksSignature = signature;
    options.marksChanged();
  };

  /** Follow the planner's threads on this MC while it runs the plugin, and let go when it stops. */
  const syncPlanner = () => {
    const at = home();
    const wanted = at && running(PLANNER) ? at.machine : null;
    if ((wanted?.id ?? "") === plannerOn && (planner !== null) === (wanted !== null)) return;
    planner?.dispose();
    planner = null;
    plannerOn = wanted?.id ?? "";
    if (!wanted) {
      state.set("plannerHeader", null);
      return;
    }
    planner = createPlannerThreads({
      watch: (topic, onValue) => unwatchLater(watch(wanted, PLANNER, topic, onValue)),
      call: (method, input, done) => {
        void track(
          client.mcCall("plugins.call", { id: PLANNER, method, input }, environmentOf(wanted)),
        ).then(
          () => done(null),
          (error) => done(message(error)),
        );
      },
      marksChanged: () => options.marksChanged(),
      headerChanged: (header) => state.set("plannerHeader", header),
    });
    planner.show(headerThread?.plugin.id === PLANNER ? headerThread.id : null);
  };
  const unwatchLater = (handle: number) => () => unwatch(handle);

  /** Follow the code-review plugin's threads on this MC while it runs the plugin. */
  const syncReviews = () => {
    const at = home();
    const wanted = at && running(CODE_REVIEW) ? at.machine : null;
    if ((wanted?.id ?? "") === reviewsOn && (reviews !== null) === (wanted !== null)) return;
    reviews?.dispose();
    reviews = null;
    reviewsOn = wanted?.id ?? "";
    if (!wanted) {
      state.set("reviewHeader", null);
      return;
    }
    reviews = createReviewThreads({
      watch: (topic, onValue) => unwatchLater(watch(wanted, CODE_REVIEW, topic, onValue)),
      call: (method, input, done) => {
        void track(
          client.mcCall("plugins.call", { id: CODE_REVIEW, method, input }, environmentOf(wanted)),
        ).then(
          () => done(null),
          (error) => done(message(error)),
        );
      },
      openPreview: (key) => options.openReview(key, environmentOf(wanted)),
      marksChanged: () => options.marksChanged(),
      headerChanged: (header) => state.set("reviewHeader", header),
    });
    reviews.show(headerThread?.plugin.id === CODE_REVIEW ? headerThread.id : null);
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
    syncPlanner();
    syncReviews();
    syncExtras();
    announceMarks();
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
      syncExtras();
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
    /** Whether the thread list shows the thread: not one a running plugin keeps out of it. */
    listed: (thread: { readonly plugin?: ThreadPluginMark | null }) => {
      const mark = thread.plugin;
      if (!mark || mark.listed) return true;
      // Until the plugins are known, a thread its plugin keeps out stays out.
      return home() !== null && running(mark.id) === null;
    },
    /** The mark the thread list shows beside a thread a running plugin started. */
    markOf: (thread: {
      readonly id: string;
      readonly plugin?: ThreadPluginMark | null;
    }): string | null => {
      const mark = thread.plugin;
      const kind = mark ? kindOf(mark) : null;
      if (!kind?.rowMark) return null;
      if (mark!.id === PLANNER && planner) return planner.markOf(thread.id, mark!.kind);
      if (mark!.id === CODE_REVIEW && reviews) return reviews.markOf(thread.id);
      return kind.label;
    },
    /** Apply the planner run the open thread shows; false when it has none to apply. */
    applyRun: () => planner?.apply() ?? false,
    /** Show what publishing the open review posts; false when it is not waiting. */
    publishReview: () => reviews?.publish() ?? false,
    /** Stop the open review; false when the agent is not reviewing. */
    stopReview: () => reviews?.stop() ?? false,
    /** The thread now open (null for none, or one no plugin started): its header follows. */
    showThread: (thread: PluginHeaderThread | null) => {
      if (
        thread?.id === headerThread?.id &&
        thread?.title === headerThread?.title &&
        thread?.plugin === headerThread?.plugin
      ) {
        return;
      }
      headerThread = thread;
      planner?.show(thread?.plugin.id === PLANNER ? thread.id : null);
      reviews?.show(thread?.plugin.id === CODE_REVIEW ? thread.id : null);
      syncExtras();
    },
    /** Resolves once the lists, pages and calls in flight have landed. */
    settled: async () => {
      while (pending.size > 0) await Promise.allSettled(pending);
    },
    commands: () => [
      ...(planner?.canApply()
        ? [
            {
              id: "planner.applyRun",
              title: "Apply the planner's run",
              hint: "planner",
              keywords: "planner plan run apply proposal",
              action: "planner.applyRun",
            },
          ]
        : []),
      ...(reviews?.canPublish()
        ? [
            {
              id: "review.publish",
              title: "Publish the review",
              hint: "code-review",
              keywords: "review publish post pull request",
              action: "review.publish",
            },
          ]
        : []),
      ...(reviews?.canStop()
        ? [
            {
              id: "review.stop",
              title: "Stop the review",
              hint: "code-review",
              keywords: "review stop sandbox cancel",
              action: "review.stop",
            },
          ]
        : []),
      ...tabs.map((tab) => ({
        id: `pluginTab:${tab.key}`,
        title: tab.title,
        hint: tab.plugin.name,
        keywords: `${tab.plugin.name} plugin page tab`,
        action: "pluginTabs.select",
        payload: { key: tab.key },
      })),
    ],
    dispose: () => {
      stopFollowingMachines?.();
      for (const stop of follows.values()) stop();
      follows.clear();
      for (const key of built.keys()) drop(key);
      for (const key of [...extras.keys()]) dropExtra(key);
      planner?.dispose();
      planner = null;
      reviews?.dispose();
      reviews = null;
      for (const topic of topics.values()) topic.stop();
      topics.clear();
    },
  };
}
