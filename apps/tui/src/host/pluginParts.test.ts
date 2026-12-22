import { describe, expect, it } from "bun:test";
import type { PluginEntry } from "@hal-c2/contracts";

import { createPluginParts, type MountedPart, type PartPort } from "./pluginParts.ts";
import type { Machine, MachineList } from "./sections/shared.ts";

const LOCAL = { id: "local", label: "This machine", local: true, online: true } as Machine;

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
