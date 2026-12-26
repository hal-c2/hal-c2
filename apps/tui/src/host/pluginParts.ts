// The UI parts of the plugins the MCs run (`contributes` in PluginEntry), hosted in the
// terminal: the same QML files the desktop loads, fetched with `plugins.file` and built by
// the shell's own QML engine (opentui-qml). A part written with QtQuick types draws in the
// terminal; one that needs what the terminal does not have (Ljós or HalC2.Bricks types)
// fails to build and its tab says why, as any part that fails does.
//
// A page a plugin adds is a tab beside the threads (`Shell.state.pluginTabs`). Environments
// that served the same page for the same version are one tab whose page reaches each of them;
// any others are a tab each, named after its environments (pluginTabs.ts). A page is built the
// first time its tab is shown and kept, hidden, while another tab is, so it keeps its state.
//
// A part acts only on the environments that serve it now. Each one's files are fetched from it
// every time it sends its plugins (pluginSources.ts), and `contextFor` looks at the call at who
// is left, whatever the part kept or changed; what an environment that left had still to say is
// not given to it. This is not a sandbox: a part's script runs in this process beside the
// shell's own, so it can also use `Shell` or another part's objects, which reach what they do.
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
import type { PluginEntry, ThreadPluginMark } from "@hal-c2/contracts";
import { createStore, type PropertyMap } from "opentui-qml";

import type { TuiClient } from "../connection.ts";
import { createPlannerThreads } from "./plannerThreads.ts";
import {
  createPluginSources,
  digestOf,
  type PluginFile,
  type Served,
  type WireFile,
} from "./pluginSources.ts";
import { groupPages, type PageRow, type PageTab } from "./pluginTabs.ts";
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
  /** Its page, and so its state, lasts as long as the key; a new version is a new tab. */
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
interface Extra extends PluginFile {
  /** What it was built for; a different key is a different part. */
  readonly key: string;
  readonly slot: "header" | "sections";
  readonly properties: Readonly<Record<string, unknown>>;
}

/** Which machines a part may act on: only the ones that serve it. */
interface Reach {
  /**
   * These serve it now. Those that no longer do are cut off at once: the watches the part had
   * on them end, and what they still answer is not given to it.
   */
  readonly set: (machines: ReadonlyArray<Machine>) => void;
  /** Tell the part which environments it has now. */
  readonly announce: () => void;
}

interface Built {
  /** What it was built from: a part is built again from anything else. */
  readonly digest: string;
  readonly part: MountedPart | null;
  readonly error: string | null;
  readonly reach: Reach;
}

/** A machine a part reaches, until it stops serving it. */
interface Member {
  readonly machine: Machine;
  gone: boolean;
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
  const sources = createPluginSources({
    fetch: ({ machine, plugin, path }) =>
      track(
        client.mcCall<WireFile>("plugins.file", { id: plugin.id, path }, environmentOf(machine)),
      ),
    changed: () => retab(),
  });
  const built = new Map<string, Built>();
  const topics = new Map<string, Topic>();
  let watchSeq = 0;
  let tabs: PageTab[] = [];
  let selected = "";
  /** The environment of the selected tab, which it follows to a new version or page. */
  let selectedOn = "";
  /** The open thread, when a plugin started it: what its header is built for. */
  let headerThread: PluginHeaderThread | null = null;
  /** Follows the planner's `threads` while this MC runs it. */
  let planner: ReturnType<typeof createPlannerThreads> | null = null;
  let plannerOn = "";
  /** Follows the code-review plugin's `threads` while this MC runs it. */
  let reviews: ReturnType<typeof createReviewThreads> | null = null;
  let reviewsOn = "";
  const extras = new Map<string, Built & { readonly extra: Extra }>();

  const pageFile = ({ machine, plugin, page }: Omit<PageRow, "served">): PluginFile => ({
    machine,
    plugin,
    path: page.qml,
  });

  /** Every page a machine's running plugins add. */
  const pageRows = (): PageRow[] =>
    machines.flatMap((machine) =>
      (lists.get(machine.id) ?? [])
        .filter((plugin) => plugin.status === "running")
        .flatMap((plugin) =>
          (plugin.contributes?.pages ?? []).map((page) => ({
            machine,
            plugin,
            page,
            served: sources.of(pageFile({ machine, plugin, page })),
          })),
        ),
    );

  const errorOf = (tab: PageTab): string | null => {
    const made = built.get(tab.key);
    if (made?.error) return made.error;
    return tab.served && "error" in tab.served
      ? `The page of ${tab.plugin.name} could not be fetched: ${tab.served.error}`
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

  const nextWatch = () => (watchSeq += 1);
  const watch = (
    machine: Machine,
    pluginId: string,
    topic: string,
    onValue: (value: unknown) => void,
    handle = nextWatch(),
  ): number => {
    const key = `${machine.id}|${pluginId}|${topic}`;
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

  /**
   * The `plugin` a part is given (PluginContext on the desktop), and the machines it reaches.
   * Nothing the part does to that object, or keeps of it, changes what it reaches.
   */
  const contextFor = (plugin: PluginEntry, machines: ReadonlyArray<Machine>) => {
    let members: ReadonlyArray<Member> = machines.map((machine) => ({ machine, gone: false }));
    const watches = new Map<number, Member>();
    const live = createStore({ environments: machines.map((machine) => machine.id) });
    /** The machine asked for, the first when none is; none when that one does not serve this. */
    const memberOf = (environment?: string): Member | undefined =>
      environment ? members.find((member) => member.machine.id === environment) : members[0];
    const refusal = (environment?: string) =>
      `${plugin.id}${environment ? ` on ${environment}` : ""} cannot be reached: ` +
      "this code is not what that machine serves for it";
    const context = {
      id: plugin.id,
      version: plugin.version,
      get environments() {
        return [...live.environments];
      },
      call: (
        method: string,
        input: unknown,
        done?: (result: unknown, error: string | null) => void,
        environment?: string,
      ) => {
        const member = memberOf(environment);
        const answer = (result: unknown, error: string | null) =>
          !member || member.gone
            ? done?.(null, refusal(member?.machine.id ?? environment))
            : done?.(result, error);
        void track(
          member
            ? client.mcCall(
                "plugins.call",
                { id: plugin.id, method, input: input ?? {} },
                environmentOf(member.machine),
              )
            : Promise.resolve(null),
        ).then(
          (result) => answer(result, null),
          (error) => answer(null, message(error)),
        );
      },
      watch: (topic: string, onValue: (value: unknown) => void, environment?: string): number => {
        const member = memberOf(environment);
        if (!member) return -1;
        // Known before the first value, which may come at once and throw in the part.
        const handle = nextWatch();
        watches.set(handle, member);
        return watch(member.machine, plugin.id, topic, onValue, handle);
      },
      unwatch: (handle: number) => {
        if (watches.delete(handle)) unwatch(handle);
      },
      openThread: (threadId: string) => options.openThread(threadId),
    };
    const reach: Reach = {
      set: (next) => {
        const before = members;
        members = next.map(
          (machine) =>
            before.find((member) => member.machine.id === machine.id) ?? { machine, gone: false },
        );
        for (const member of before) member.gone = !members.includes(member);
        for (const [handle, member] of watches) {
          if (!member.gone) continue;
          watches.delete(handle);
          unwatch(handle);
        }
      },
      announce: () => {
        const environments = members.map((member) => member.machine.id);
        if (JSON.stringify(live.environments) === JSON.stringify(environments)) return;
        live.environments = environments;
      },
    };
    return { context, reach };
  };

  // --- Building pages ---------------------------------------------------------------------

  /** Destroy a part; whatever it kept of its `plugin` reaches nothing from here on. */
  const letGo = (made: Built) => {
    made.reach.set([]);
    made.part?.destroy();
  };

  /**
   * Build `file` as a part under `place` from what its machines served. A part that fails to
   * build is kept with its error, so the same bytes are not tried again.
   */
  const mount = (
    into: PartPort,
    place: string,
    file: PluginFile,
    served: Extract<Served, { readonly text: string }>,
    machines: ReadonlyArray<Machine>,
    properties: Readonly<Record<string, unknown>> = {},
  ): Built => {
    const { machine, plugin, path } = file;
    const { context, reach } = contextFor(plugin, machines);
    const name = `${machine.id}/${plugin.id}@${plugin.version ?? ""}/${path}`;
    try {
      const part = into.mount(place, name, served.text, { plugin: context, ...properties });
      return { digest: served.digest, part, error: null, reach };
    } catch (error) {
      reach.set([]);
      const failed = `${plugin.name} failed: ${message(error)}`;
      return { digest: served.digest, part: null, error: failed, reach };
    }
  };

  /** Build the selected tab's page once its source is here; show it, hide the others. */
  const build = () => {
    const tab = tabs.find((known) => known.key === selected);
    if (tab && port && !built.has(tab.key) && tab.served && "text" in tab.served) {
      const file = pageFile({ ...tab, machine: tab.machines[0]! });
      built.set(tab.key, mount(port, PAGES_PLACE, file, tab.served, tab.machines));
    }
    for (const [key, made] of built) made.part?.show(key === selected);
  };

  /**
   * Hold every built page to the machines its tab has now, before anything new is shown: the
   * ones that left are cut off, and a page whose tab is gone or shows other bytes is destroyed.
   */
  const holdPages = () => {
    const stale = new Set<string>();
    for (const [key, made] of built) {
      const tab = tabs.find((known) => known.key === key);
      const same = tab && digestOf(tab.served) === made.digest;
      if (!same) stale.add(key);
      made.reach.set(same ? tab.machines : []);
    }
    for (const [key, made] of [...built]) {
      if (!stale.has(key)) {
        made.reach.announce();
        continue;
      }
      built.delete(key);
      letGo(made);
    }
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
    letGo(made);
  };

  /**
   * Make what is built match what the plugins ask for now: a header for the open thread, the
   * `sidebar.sections` parts in order. What no longer applies (a plugin updated, stopped or
   * removed, other bytes served, another thread opened) is destroyed, so nothing of it stays
   * on screen.
   */
  const syncExtras = () => {
    const wanted = wantedExtras();
    for (const extra of wanted) sources.ensure(extra);
    // Sections keep the order the plugins gave: any change to the set builds them again.
    const signature = wanted
      .filter((extra) => extra.slot === "sections")
      .map((extra) => extra.key)
      .join("\n");
    const rebuildSections = signature !== sectionsSignature;
    sectionsSignature = signature;
    for (const [key, made] of [...extras]) {
      const extra = wanted.find((known) => known.key === key);
      const same = extra && digestOf(sources.of(extra)) === made.digest;
      if (!same || (rebuildSections && made.extra.slot === "sections")) dropExtra(key);
    }
    const problems = new Map<string, string>();
    for (const [at, extra] of wanted.entries()) {
      const served = sources.of(extra);
      if (!served) {
        // A section waits for the ones before it, which keeps them in order.
        if (extra.slot === "sections") break;
        continue;
      }
      if ("error" in served) {
        problems.set(
          extra.key,
          `The ${extra.slot === "header" ? "header" : "section"} of ${extra.plugin.name} could not be fetched: ${served.error}`,
        );
        continue;
      }
      if (!port) break;
      if (!extras.has(extra.key)) {
        // Sections are built below the ones there are, so those after this one follow again.
        if (extra.slot === "sections") for (const { key } of wanted.slice(at)) dropExtra(key);
        const place = extra.slot === "header" ? HEADER_PLACE : SECTIONS_PLACE;
        const made = mount(port, place, extra, served, [extra.machine], extra.properties);
        extras.set(extra.key, { ...made, extra });
        made.part?.show(true);
      }
      const { error } = extras.get(extra.key)!;
      if (error) problems.set(extra.key, error);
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

  /** A machine sent its list, because it changed or because the machine is back: retab. */
  const relist = (machineId: string, plugins: ReadonlyArray<PluginEntry>) => {
    lists.set(machineId, plugins);
    sources.listed(machineId);
    retab();
  };

  /** Let go of the files no tab, header or section is made from. */
  const pruneSources = () => {
    const at = home();
    const parts = (at?.plugins ?? []).flatMap((plugin) =>
      plugin.status !== "running"
        ? []
        : [
            // Every kind's header, so opening the next thread does not wait for its file.
            ...(plugin.contributes?.threadKinds ?? []).flatMap((kind) => kind.header ?? []),
            ...(plugin.contributes?.slots ?? []).map((slot) => slot.qml),
          ].map((path) => ({ machine: at!.machine, plugin, path })),
    );
    sources.keep([...pageRows().map(pageFile), ...parts]);
  };

  /**
   * The machines, their lists or what they serve changed: retab, follow the selected tab, drop
   * what went away.
   */
  const retab = () => {
    const before = tabs.find((tab) => tab.key === selected);
    tabs = groupPages(pageRows(), tabs, selected);
    holdPages();
    const kept = tabs.find((tab) => tab.key === selected);
    if (selected !== "" && !kept) {
      // The tab follows its environment to the version or page it has now.
      const follow = tabs.find(
        (tab) =>
          tab.plugin.id === before?.plugin.id &&
          tab.page.id === before?.page.id &&
          tab.machines.some((machine) => machine.id === selectedOn),
      );
      const previousOn = selectedOn;
      select(follow?.key ?? "");
      if (follow) selectedOn = previousOn;
    } else if (kept && !kept.machines.some((machine) => machine.id === selectedOn)) {
      selectedOn = kept.machines[0]!.id;
    }
    for (const row of pageRows()) sources.ensure(pageFile(row));
    build();
    syncPlanner();
    syncReviews();
    syncExtras();
    pruneSources();
    announceMarks();
    publish();
  };

  /**
   * Follow every machine's plugins (this one and the members of its cluster): a machine that
   * came is followed, one that went or is offline is let go and its tabs with it.
   */
  const followMachines = (known: ReadonlyArray<Machine>) => {
    const next = known.filter((machine) => machine.online);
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
      sources.keep([]);
      for (const made of built.values()) letGo(made);
      built.clear();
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
