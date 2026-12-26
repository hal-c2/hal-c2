import { describe, expect, it } from "bun:test";
import type { PluginEntry } from "@hal-c2/contracts";
import { testQml } from "opentui-qml/testing";

import {
  createPluginParts,
  type MountedPart,
  type PartPort,
  type TuiPluginExtrasState,
  type TuiPluginTabsState,
} from "./pluginParts.ts";
import { enginePluginPort } from "./plugins.ts";
import type { Machine, MachineList } from "./sections/shared.ts";

const LOCAL = { id: "local", label: "This machine", local: true, online: true } as Machine;
const WORK = { id: "work", label: "Work", local: false, online: true } as Machine;
const STUDIO = { id: "studio", label: "Studio", local: false, online: true } as Machine;

const entry = (overrides: Partial<PluginEntry> = {}) =>
  ({
    id: "audit-plugin",
    name: "Code review",
    version: "1.0.0",
    revision: "r1",
    status: "running",
    contributes: { pages: [{ id: "reviews", title: "Reviews", qml: "ui/Reviews.qml" }] },
    ...overrides,
  }) as unknown as PluginEntry;

/** The parts host over a client that counts the topic subscriptions that are open. */
function world() {
  let publish: (plugins: ReadonlyArray<PluginEntry>) => void = () => {};
  const open = new Set<number>();
  let opened = 0;
  const topicValues: Array<(value: unknown) => void> = [];
  const client = {
    mcCall: async () => ({ content: "Item {}", encoding: "utf8" }),
    subscribePlugins: (onPlugins: (plugins: ReadonlyArray<PluginEntry>) => void) => {
      publish = onPlugins;
      return () => {};
    },
    subscribePluginTopic: (_id: string, _topic: string, onValue: (value: unknown) => void) => {
      const handle = (opened += 1);
      open.add(handle);
      topicValues.push(onValue);
      return () => void open.delete(handle);
    },
  };
  const machines: MachineList = {
    read: async () => [LOCAL],
    follow: (onChange) => {
      onChange([LOCAL]);
      return () => {};
    },
  };
  const mounted: Array<{ part: MountedPart & { destroyed: boolean }; plugin: any }> = [];
  const port: PartPort = {
    mount: (_place, _name, _source, properties) => {
      const part = {
        destroyed: false,
        show: () => {},
        destroy: () => void (part.destroyed = true),
      };
      mounted.push({ part, plugin: properties.plugin });
      return part;
    },
  };
  const parts = createPluginParts({
    client: client as never,
    machines,
    state: { set: () => {}, get: () => undefined } as never,
    openThread: () => {},
    selected: () => {},
    marksChanged: () => {},
    openReview: () => undefined,
  });
  const show = async () => {
    parts.attach(port);
    await parts.settled();
    publish([entry()]);
    parts.select("audit-plugin/reviews@1.0.0");
    await parts.settled();
  };
  return {
    parts,
    show,
    publish: (list: PluginEntry[]) => publish(list),
    open,
    mounted,
    topicValues,
  };
}

describe("a plugin page's topics", () => {
  it("shares one subscription between the page's watchers and lets go with the last", async () => {
    const w = world();
    await w.show();
    const { plugin } = w.mounted[0]!;
    const first = plugin.watch("reviews", () => {});
    const second = plugin.watch("reviews", () => {});
    expect(w.open.size).toBe(1);
    plugin.unwatch(first);
    expect(w.open.size).toBe(1);
    plugin.unwatch(second);
    expect(w.open.size).toBe(0);
    w.parts.dispose();
  });

  it("gives a later watcher the last value at once", async () => {
    const w = world();
    await w.show();
    const { plugin } = w.mounted[0]!;
    plugin.watch("reviews", () => {});
    w.topicValues[0]!(["a"]);
    const seen: unknown[] = [];
    plugin.watch("reviews", (value: unknown) => seen.push(value));
    expect(seen).toEqual([["a"]]);
    w.parts.dispose();
  });

  it("is let go when the plugin is disabled and its page goes away", async () => {
    const w = world();
    await w.show();
    w.mounted[0]!.plugin.watch("reviews", () => {});
    expect(w.open.size).toBe(1);
    w.publish([entry({ status: "disabled" })]);
    expect(w.mounted[0]!.part.destroyed).toBe(true);
    expect(w.open.size).toBe(0);
    w.parts.dispose();
  });

  it("is let go of the old version when the plugin is replaced, and taken for the new", async () => {
    const w = world();
    await w.show();
    w.mounted[0]!.plugin.watch("reviews", () => {});
    w.publish([entry({ version: "2.0.0", revision: "r2" })]);
    await w.parts.settled();
    expect(w.mounted[0]!.part.destroyed).toBe(true);
    expect(w.mounted).toHaveLength(2);
    w.mounted[1]!.plugin.watch("reviews", () => {});
    expect(w.open.size).toBe(1);
    w.parts.dispose();
  });

  it("is let go when the page is rebuilt for a new revision of the same version", async () => {
    const w = world();
    await w.show();
    w.mounted[0]!.plugin.watch("reviews", () => {});
    w.publish([entry({ revision: "r1b" })]);
    await w.parts.settled();
    expect(w.mounted[0]!.part.destroyed).toBe(true);
    expect(w.open.size).toBe(0);
    w.parts.dispose();
  });

  it("is let go when the client is disposed", async () => {
    const w = world();
    await w.show();
    w.mounted[0]!.plugin.watch("reviews", () => {});
    w.parts.dispose();
    expect(w.open.size).toBe(0);
  });
});

/** Lets every promise that can settle now settle. */
const turn = () => new Promise<void>((resolve) => setImmediate(resolve));

/**
 * The parts host over several machines. Each serves `pages` (a text, or an Error the fetch
 * fails with); a fetch from a machine in `held`, and a call to one in `slow`, waits for
 * `release`.
 */
function machinesWorld(first: ReadonlyArray<Machine>) {
  const lists = new Map<string, ReadonlyArray<PluginEntry>>();
  const pages = new Map<string, string | Error>();
  const held = new Set<string>();
  const slow = new Set<string>();
  const waiting: Array<{ readonly machine: string; readonly go: () => void }> = [];
  const fetched: string[] = [];
  const called: string[] = [];
  const followers = new Map<string, (plugins: ReadonlyArray<PluginEntry>) => void>();
  const topics = new Map<string, Set<(value: unknown) => void>>();
  let follower: (machines: ReadonlyArray<Machine>) => void = () => {};
  let machines = first;
  const idOf = (environment?: string) => environment ?? "local";
  const gate = (machine: string, waits: boolean) =>
    waits
      ? new Promise<void>((go) => waiting.push({ machine, go: () => go() }))
      : Promise.resolve();
  const client = {
    mcCall: async (method: string, payload: { path?: string }, environment?: string) => {
      const machine = idOf(environment);
      if (method === "plugins.call") {
        called.push(machine);
        await gate(machine, slow.has(machine));
        return { from: machine };
      }
      fetched.push(`${machine}:${payload.path}`);
      const page = pages.get(machine) ?? "Item {}";
      const revision = lists.get(machine)?.[0]?.revision;
      await gate(machine, held.has(machine));
      if (page instanceof Error) throw page;
      return { content: page, encoding: "utf8", revision };
    },
    subscribePlugins: (
      onPlugins: (plugins: ReadonlyArray<PluginEntry>) => void,
      environment?: string,
    ) => {
      const machine = idOf(environment);
      followers.set(machine, onPlugins);
      const list = lists.get(machine);
      if (list) onPlugins(list);
      return () => void followers.delete(machine);
    },
    subscribePluginTopic: (
      _id: string,
      topic: string,
      onValue: (value: unknown) => void,
      environment?: string,
    ) => {
      const key = `${idOf(environment)}/${topic}`;
      const open = topics.get(key) ?? new Set();
      topics.set(key, open.add(onValue));
      return () => {
        open.delete(onValue);
        if (open.size === 0) {
          topics.delete(key);
          events.push(`unwatch ${key}`);
        }
      };
    },
  };
  const list: MachineList = {
    read: async () => [...machines],
    follow: (onChange) => {
      follower = onChange;
      onChange(machines);
      return () => {};
    },
  };
  const state = new Map<string, unknown>();
  /** The tab titles each time they changed: what a user would have seen go by. */
  const seen: string[] = [];
  const mounted: Array<{
    readonly place: string;
    readonly source: string;
    readonly plugin: any;
    readonly part: MountedPart & { destroyed: boolean; visible: boolean };
  }> = [];
  const events: string[] = [];
  const port: PartPort = {
    mount: (place, _name, source, properties) => {
      events.push(`mount ${source}`);
      const part = {
        destroyed: false,
        visible: false,
        show: (visible: boolean) => void (part.visible = visible),
        destroy: () => {
          events.push(`destroy ${source}`);
          part.destroyed = true;
        },
      };
      mounted.push({ place, source, plugin: properties.plugin, part });
      return part;
    },
  };
  const parts = createPluginParts({
    client: client as never,
    machines: list,
    state: {
      set: (key: string, value: unknown) => {
        state.set(key, value);
        if (key !== "pluginTabs") return;
        const titles = (value as TuiPluginTabsState).tabs.map((tab) => tab.title).join(" | ");
        if (seen.at(-1) !== titles) seen.push(titles);
      },
      get: (key: string) => state.get(key),
    } as never,
    openThread: () => {},
    selected: () => {},
    marksChanged: () => {},
    openReview: () => undefined,
  });
  const tabs = () => (state.get("pluginTabs") as TuiPluginTabsState).tabs;
  const shown = () => {
    const visible = mounted.filter((made) => made.part.visible && !made.part.destroyed);
    expect(visible.length).toBeLessThanOrEqual(1);
    return visible[0] ?? null;
  };
  return {
    parts,
    pages,
    held,
    slow,
    fetched,
    called,
    mounted,
    events,
    seen,
    tabs,
    shown,
    extras: () => state.get("pluginExtras") as TuiPluginExtrasState,
    /** Each tab as `title [environments]`, with its error. */
    listed: () =>
      tabs().map((tab) =>
        [`${tab.title} [${tab.environments.join()}]`, ...(tab.error ? [tab.error] : [])].join(": "),
      ),
    selected: () => (state.get("pluginTabs") as TuiPluginTabsState).selected,
    /** The tab that reaches exactly these machines. */
    tabOf: (...ids: string[]) => {
      const tab = tabs().find((known) => known.environments.join() === ids.join());
      if (!tab) throw new Error(`no tab of ${ids.join()} in ${JSON.stringify(tabs())}`);
      return tab;
    },
    /** The machine's MC sends its list: a change, or that it is back. */
    list: (machine: Machine, ...plugins: PluginEntry[]) => {
      lists.set(machine.id, plugins);
      followers.get(machine.id)?.(plugins);
    },
    machines: (...next: Machine[]) => {
      machines = next;
      follower(next);
    },
    attach: async (to: PartPort = port) => {
      parts.attach(to);
      await turn();
    },
    release: async (machine: Machine) => {
      for (const wait of waiting.splice(0)) {
        if (wait.machine === machine.id) wait.go();
        else waiting.push(wait);
      }
      await turn();
    },
    topic: (machine: Machine, topic: string, value: unknown) => {
      for (const onValue of topics.get(`${machine.id}/${topic}`) ?? []) onValue(value);
    },
    /** What the topic's subscription would deliver although it was let go. */
    lateTopic: (machine: Machine, topic: string) => {
      const open = [...(topics.get(`${machine.id}/${topic}`) ?? [])];
      return (value: unknown) => open.forEach((onValue) => onValue(value));
    },
    topics: () => [...topics.keys()].sort(),
  };
}

/** Call `plugin` and hand back what the page is told, once it is. */
const ask = async (plugin: any, environment?: string) => {
  let told: { result: unknown; error: string | null } | null = null;
  plugin.call(
    "reviews",
    {},
    (result: unknown, error: string | null) => (told = { result, error }),
    environment,
  );
  await turn();
  return told as { result: unknown; error: string | null } | null;
};

const refused = (environment: string) => ({
  result: null,
  error: `audit-plugin on ${environment} cannot be reached: this code is not what that machine serves for it`,
});

describe("a plugin page and the machines that serve it", () => {
  it("shows each machine its own page, which reaches that machine only", async () => {
    const w = machinesWorld([LOCAL, WORK]);
    w.pages.set("local", "Local {}");
    w.pages.set("work", "Work {}");
    w.list(LOCAL, entry());
    w.list(WORK, entry());
    await w.attach();
    expect(w.listed()).toEqual(["Reviews · This machine [local]", "Reviews · Work [work]"]);

    w.parts.select(w.tabOf("local").key);
    expect(w.shown()!.source).toBe("Local {}");
    expect(await ask(w.shown()!.plugin, "work")).toEqual(refused("work"));
    expect(w.called).toEqual([]);
    expect(w.shown()!.plugin.watch("reviews", () => {}, "work")).toBe(-1);
    expect(w.topics()).toEqual([]);
    expect(await ask(w.shown()!.plugin)).toEqual({ result: { from: "local" }, error: null });

    w.parts.select(w.tabOf("work").key);
    expect(w.shown()!.source).toBe("Work {}");
    expect(await ask(w.shown()!.plugin, "local")).toEqual(refused("local"));
    expect(await ask(w.shown()!.plugin)).toEqual({ result: { from: "work" }, error: null });
    expect(w.called).toEqual(["local", "work"]);
    w.parts.dispose();
  });

  /** Two or three machines whose page is the same, with its shared tab shown. */
  const shared = async (...on: Machine[]) => {
    const w = machinesWorld(on);
    for (const machine of on) w.list(machine, entry());
    await w.attach();
    w.parts.select(w.tabOf(...on.map((machine) => machine.id)).key);
    return { ...w, page: w.shown()! };
  };

  it("shares a tab between machines that served the same, whatever revision they report", async () => {
    const w = machinesWorld([LOCAL, WORK, STUDIO]);
    w.pages.set("studio", "Studio {}");
    w.list(LOCAL, entry({ revision: "a" }));
    w.list(WORK, entry({ revision: "b" }));
    w.list(STUDIO, entry({ revision: "a" }));
    await w.attach();
    expect(w.listed()).toEqual([
      "Reviews · This machine, Work [local,work]",
      "Reviews · Studio [studio]",
    ]);
    w.parts.select(w.tabOf("local", "work").key);
    const { plugin } = w.shown()!;
    expect(await ask(plugin, "work")).toEqual({ result: { from: "work" }, error: null });
    expect(await ask(plugin, "studio")).toEqual(refused("studio"));
    w.parts.dispose();
  });

  it("does not share a tab between versions that served the same", async () => {
    const w = machinesWorld([LOCAL, WORK]);
    w.list(LOCAL, entry());
    w.list(WORK, entry({ version: "2.0.0" }));
    await w.attach();
    expect(w.listed()).toEqual(["Reviews · This machine [local]", "Reviews · Work [work]"]);
    w.parts.dispose();
  });

  it("never shows two tabs first for machines with the same page", async () => {
    const w = machinesWorld([LOCAL, WORK]);
    w.held.add("work");
    w.list(LOCAL, entry());
    w.list(WORK, entry());
    await w.attach();
    expect(w.listed()).toEqual(["Reviews [local]"]);
    w.parts.select(w.tabOf("local").key);
    const page = w.shown()!;
    expect(await ask(page.plugin, "work")).toEqual(refused("work"));

    await w.release(WORK);
    expect(w.listed()).toEqual(["Reviews [local,work]"]);
    expect(w.seen).toEqual(["Reviews"]);
    expect(w.shown()).toBe(page);
    expect(page.plugin.environments).toEqual(["local", "work"]);
    expect(await ask(page.plugin, "work")).toEqual({ result: { from: "work" }, error: null });
    w.parts.dispose();
  });

  it("shows nothing for a machine before its own page came", async () => {
    const w = machinesWorld([LOCAL]);
    w.held.add("local");
    w.list(LOCAL, entry());
    await w.attach();
    expect(w.listed()).toEqual(["Reviews [local]"]);
    w.parts.select(w.tabOf("local").key);
    expect(w.mounted).toEqual([]);
    await w.release(LOCAL);
    expect(w.shown()!.source).toBe("Item {}");
    w.parts.dispose();
  });

  it("refuses an unknown environment, and means its own machine when none is named", async () => {
    const w = await shared(LOCAL, WORK);
    expect(await ask(w.page.plugin, "nope")).toEqual(refused("nope"));
    expect(w.page.plugin.watch("reviews", () => {}, "nope")).toBe(-1);
    expect(w.called).toEqual([]);
    for (const none of [undefined, null, ""] as Array<string | undefined>) {
      expect(await ask(w.page.plugin, none)).toEqual({ result: { from: "local" }, error: null });
    }
    w.parts.dispose();
  });

  it("reaches no more for what the page changes on the object it was given", async () => {
    const w = machinesWorld([LOCAL, WORK]);
    w.pages.set("work", "Work {}");
    w.list(LOCAL, entry());
    w.list(WORK, entry());
    await w.attach();
    w.parts.select(w.tabOf("local").key);
    const { plugin } = w.shown()!;
    plugin.environments.push("work");
    try {
      plugin.environments = ["work"];
    } catch {
      // It may be refused outright: what counts is what the page reaches after.
    }
    plugin.id = "other-plugin";
    plugin.machines = [WORK];
    expect(plugin.environments).toEqual(["local"]);
    expect(await ask(plugin, "work")).toEqual(refused("work"));
    expect(plugin.watch("reviews", () => {}, "work")).toBe(-1);
    expect(await ask(plugin)).toEqual({ result: { from: "local" }, error: null });
    expect(w.called).toEqual(["local"]);
    w.parts.dispose();
  });

  it("cuts a machine off the open page once it serves other bytes", async () => {
    const w = await shared(LOCAL, WORK);
    const { call } = w.page.plugin;
    const values: unknown[] = [];
    w.page.plugin.watch("reviews", (value: unknown) => values.push(value), "work");
    w.page.plugin.watch("reviews", () => {}, "local");
    expect(w.topics()).toEqual(["local/reviews", "work/reviews"]);

    w.pages.set("work", "Changed {}");
    w.list(WORK, entry());
    await turn();
    expect(w.listed()).toEqual(["Reviews · This machine [local]", "Reviews · Work [work]"]);
    expect(w.shown()).toBe(w.page);
    expect(w.page.plugin.environments).toEqual(["local"]);
    expect(w.topics()).toEqual(["local/reviews"]);
    // The function the page kept from before is held to the same.
    expect(await ask({ call }, "work")).toEqual(refused("work"));
    expect(w.called).toEqual([]);
    w.parts.select(w.tabOf("work").key);
    expect(w.shown()!.source).toBe("Changed {}");
    w.parts.dispose();
  });

  it("ends the watches on a machine before showing what it serves now", async () => {
    const w = await shared(LOCAL);
    w.page.plugin.watch("reviews", () => {});
    w.events.length = 0;
    w.pages.set("local", "Changed {}");
    w.list(LOCAL, entry());
    await turn();
    expect(w.events).toEqual(["unwatch local/reviews", "destroy Item {}", "mount Changed {}"]);
    expect(await ask(w.page.plugin)).toEqual({
      result: null,
      error: "audit-plugin cannot be reached: this code is not what that machine serves for it",
    });
    expect(w.page.plugin.watch("reviews", () => {})).toBe(-1);
    expect(w.selected()).toBe(w.tabOf("local").key);
    w.parts.dispose();
  });

  it("cuts off a machine that updates, before its new page came", async () => {
    const w = await shared(LOCAL, WORK);
    w.held.add("work");
    w.list(WORK, entry({ version: "2.0.0", revision: "r2" }));
    expect(w.page.plugin.environments).toEqual(["local"]);
    expect(await ask(w.page.plugin, "work")).toEqual(refused("work"));
    w.parts.dispose();
  });

  for (const [how, next] of [
    ["is removed", [LOCAL]],
    ["goes offline", [LOCAL, { ...WORK, online: false }]],
  ] as const) {
    it(`cuts off a machine that ${how}, and takes it back when it returns`, async () => {
      const w = await shared(LOCAL, WORK);
      w.page.plugin.watch("reviews", () => {}, "work");
      w.machines(...next);
      expect(w.listed()).toEqual(["Reviews [local]"]);
      expect(w.topics()).toEqual([]);
      expect(await ask(w.page.plugin, "work")).toEqual(refused("work"));

      w.machines(LOCAL, WORK);
      await turn();
      expect(w.listed()).toEqual(["Reviews [local,work]"]);
      expect(w.shown()).toBe(w.page);
      expect(await ask(w.page.plugin, "work")).toEqual({ result: { from: "work" }, error: null });
      w.parts.dispose();
    });
  }

  it("takes a machine back only once its page came again", async () => {
    const w = await shared(LOCAL, WORK);
    w.machines(LOCAL);
    w.held.add("work");
    w.machines(LOCAL, WORK);
    await turn();
    expect(w.listed()).toEqual(["Reviews [local]"]);
    expect(await ask(w.page.plugin, "work")).toEqual(refused("work"));
    await w.release(WORK);
    expect(w.listed()).toEqual(["Reviews [local,work]"]);
    w.parts.dispose();
  });

  it("does not give the page what a machine that left answers late", async () => {
    const w = await shared(LOCAL, WORK);
    w.slow.add("work");
    const told: unknown[] = [];
    w.page.plugin.call(
      "reviews",
      {},
      (result: unknown, error: string | null) => told.push({ result, error }),
      "work",
    );
    const values: unknown[] = [];
    w.page.plugin.watch("reviews", (value: unknown) => values.push(value), "work");
    w.topic(WORK, "reviews", "early");
    const late = w.lateTopic(WORK, "reviews");

    // Back before it answers: the answer is still to a question from before it left.
    w.machines(LOCAL);
    w.machines(LOCAL, WORK);
    await turn();
    expect(w.page.plugin.environments).toEqual(["local", "work"]);
    late("late");
    await w.release(WORK);
    expect(values).toEqual(["early"]);
    expect(told).toEqual([refused("work")]);
    w.parts.dispose();
  });

  it("does not give a page what comes after it is gone", async () => {
    const w = await shared(LOCAL);
    w.slow.add("local");
    const told: unknown[] = [];
    w.page.plugin.call("reviews", {}, (result: unknown) => told.push(result));
    w.list(LOCAL, entry({ status: "disabled" }));
    expect(w.page.part.destroyed).toBe(true);
    await w.release(LOCAL);
    expect(told).toEqual([null]);
    w.parts.dispose();
  });

  it("ends only the page's own watches", async () => {
    const w = machinesWorld([LOCAL, WORK]);
    w.pages.set("work", "Work {}");
    w.list(LOCAL, entry());
    w.list(WORK, entry());
    await w.attach();
    w.parts.select(w.tabOf("local").key);
    const handle = w.shown()!.plugin.watch("reviews", () => {});
    w.parts.select(w.tabOf("work").key);
    w.shown()!.plugin.unwatch(handle);
    expect(w.topics()).toEqual(["local/reviews"]);
    w.parts.dispose();
  });

  it("fetches the page again when a machine is back, and keeps the page if it is the same", async () => {
    const w = await shared(LOCAL, WORK);
    w.held.add("work");
    w.list(WORK, entry());
    expect(w.fetched.filter((file) => file.startsWith("work"))).toHaveLength(2);
    // On its way: the tab and its page stay as they were.
    expect(w.listed()).toEqual(["Reviews [local,work]"]);
    expect(w.shown()).toBe(w.page);
    expect(await ask(w.page.plugin, "work")).toEqual({ result: { from: "work" }, error: null });
    await w.release(WORK);
    expect(w.shown()).toBe(w.page);
    expect(w.mounted).toHaveLength(1);
    expect(w.seen).toEqual(["Reviews"]);
    w.parts.dispose();
  });

  it("takes the newest answer when a machine is asked twice", async () => {
    const w = await shared(LOCAL);
    w.held.add("local");
    w.pages.set("local", "Older {}");
    w.list(LOCAL, entry());
    w.held.delete("local");
    w.pages.set("local", "Newer {}");
    w.list(LOCAL, entry());
    await turn();
    await w.release(LOCAL);
    expect(w.shown()!.source).toBe("Newer {}");
    w.parts.dispose();
  });

  it("gives a machine whose page could not be fetched a tab of its own until it can", async () => {
    const w = machinesWorld([LOCAL, WORK]);
    w.pages.set("work", new Error("no such file"));
    w.list(LOCAL, entry());
    w.list(WORK, entry());
    await w.attach();
    const failed =
      "Reviews · Work [work]: The page of Code review could not be fetched: no such file";
    expect(w.listed()).toEqual(["Reviews · This machine [local]", failed]);
    w.parts.select(w.tabOf("local").key);
    const page = w.shown()!;
    expect(await ask(page.plugin, "work")).toEqual(refused("work"));

    w.pages.delete("work");
    w.held.add("work");
    w.list(WORK, entry());
    expect(w.listed()).toEqual(["Reviews · This machine [local]", failed]);
    await w.release(WORK);
    expect(w.listed()).toEqual(["Reviews [local,work]"]);
    expect(w.shown()).toBe(page);
    w.parts.dispose();
  });

  it("keeps the tab selected as its machine changes page, joins others and leaves them", async () => {
    const w = machinesWorld([LOCAL, WORK]);
    w.pages.set("work", "Work {}");
    w.list(LOCAL, entry());
    w.list(WORK, entry());
    await w.attach();
    w.parts.select(w.tabOf("work").key);

    w.pages.set("work", "Changed {}");
    w.list(WORK, entry());
    await turn();
    expect(w.selected()).toBe(w.tabOf("work").key);
    expect(w.shown()!.source).toBe("Changed {}");

    w.pages.delete("work");
    w.list(WORK, entry());
    await turn();
    expect(w.selected()).toBe(w.tabOf("local", "work").key);
    expect(w.shown()!.source).toBe("Item {}");

    const page = w.shown()!;
    w.pages.set("local", "Local {}");
    w.list(LOCAL, entry());
    await turn();
    expect(w.selected()).toBe(w.tabOf("work").key);
    expect(w.shown()).toBe(page);

    w.machines(LOCAL);
    expect(w.selected()).toBe("");
    w.parts.dispose();
  });

  it("follows the machine that is left when the tab's first one goes", async () => {
    const w = await shared(LOCAL, WORK);
    w.list(LOCAL, entry({ status: "disabled" }));
    expect(w.selected()).toBe(w.tabOf("work").key);
    expect(await ask(w.page.plugin)).toEqual({ result: { from: "work" }, error: null });
    w.held.add("work");
    w.list(WORK, entry({ version: "2.0.0", revision: "r2" }));
    expect(w.selected()).toBe(w.tabOf("work").key);
    w.parts.dispose();
  });

  it("holds sections to the connected machine, and builds them again from other bytes", async () => {
    const slots = {
      contributes: { slots: [{ slot: "sidebar.sections", qml: "ui/Section.qml" }] },
    } as Partial<PluginEntry>;
    const w = machinesWorld([LOCAL, WORK]);
    w.pages.set("work", "Work {}");
    w.list(LOCAL, entry(slots));
    w.list(WORK, entry(slots));
    await w.attach();
    expect(w.fetched).toEqual(["local:ui/Section.qml"]);
    const [{ plugin, part }] = w.mounted as [(typeof w.mounted)[number]];
    expect(plugin.environments).toEqual(["local"]);
    expect(await ask(plugin, "work")).toEqual(refused("work"));
    plugin.watch("reviews", () => {});

    w.list(LOCAL, entry(slots));
    await turn();
    expect(part.destroyed).toBe(false);

    w.pages.set("local", "Changed {}");
    w.list(LOCAL, entry(slots));
    await turn();
    expect(part.destroyed).toBe(true);
    expect(w.topics()).toEqual([]);
    expect((await ask(plugin))!.error).toContain("cannot be reached");
    expect(w.mounted.map((made) => made.source)).toEqual(["Item {}", "Changed {}"]);

    w.pages.set("local", new Error("no such file"));
    w.list(LOCAL, entry(slots));
    await turn();
    expect(w.mounted.at(-1)!.part.destroyed).toBe(true);
    expect(w.extras().sections).toEqual([
      "The section of Code review could not be fetched: no such file",
    ]);
    w.parts.dispose();
  });

  it("holds a thread's header to the connected machine, and builds it again too", async () => {
    const kinds = {
      contributes: { threadKinds: [{ kind: "audit", label: "Audit", header: "ui/Header.qml" }] },
    } as unknown as Partial<PluginEntry>;
    const w = machinesWorld([LOCAL, WORK]);
    w.list(LOCAL, entry(kinds));
    w.list(WORK, entry(kinds));
    await w.attach();
    w.parts.showThread({
      id: "t1",
      title: "Audit",
      plugin: { id: "audit-plugin", kind: "audit" } as never,
    });
    await turn();
    expect(w.fetched).toEqual(["local:ui/Header.qml"]);
    const { plugin, part } = w.mounted[0]!;
    expect(await ask(plugin, "work")).toEqual(refused("work"));

    w.pages.set("local", "Changed {}");
    w.list(LOCAL, entry(kinds));
    await turn();
    expect(part.destroyed).toBe(true);
    expect((await ask(plugin))!.error).toContain("cannot be reached");
    expect(w.mounted.at(-1)!.source).toBe("Changed {}");
    w.parts.dispose();
  });

  it("tells a page built by the engine which environments it has as they come and go", async () => {
    const app = await testQml('import QtQuick\nItem { Item { objectName: "pluginPages" } }');
    const w = machinesWorld([LOCAL, WORK]);
    const source = `import QtQuick
Item {
    id: page
    objectName: "page"
    property var plugin
    property int count: 0
    Text { objectName: "on"; text: page.plugin.environments.join() }
}`;
    w.pages.set("local", source);
    w.pages.set("work", source);
    w.held.add("work");
    w.list(LOCAL, entry());
    w.list(WORK, entry());
    await w.attach(enginePluginPort(app.engine, () => app.root) as PartPort);
    w.parts.select(w.tabOf("local").key);
    const [page] = app.root.children[0]!.children;
    page!.set("count", 3);
    const on = () => page!.children[0]!.get("text");
    expect(on()).toBe("local");
    await w.release(WORK);
    expect(on()).toBe("local,work");
    w.machines(LOCAL);
    expect(on()).toBe("local");
    expect(page!.get("count")).toBe(3);
    w.parts.dispose();
    app.destroy();
  });
});
