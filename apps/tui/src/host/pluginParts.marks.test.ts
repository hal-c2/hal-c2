import { describe, expect, it } from "bun:test";
import { createPropertyMap } from "opentui-qml";

import type { PartPort } from "./pluginParts.ts";
import { createPluginParts } from "./pluginParts.ts";
import type { Machine } from "./sections/shared.ts";

const machine: Machine = {
  id: "local",
  label: "this machine",
  local: true,
  online: true,
  version: null,
  capabilities: null,
  host: null,
};

const entry = (
  id: string,
  status: string,
  contributes: unknown,
  revision = "1",
): Record<string, unknown> => ({ id, name: id, status, revision, version: "1.0.0", contributes });

const kinds = (label: string, header?: string) => ({
  threadKinds: [{ kind: "review", label, rowMark: "mark.qml", ...(header ? { header } : {}) }],
});

function setup(fails: (place: string, name: string) => boolean = () => false) {
  const state = createPropertyMap();
  let push: (plugins: unknown[]) => void = () => undefined;
  const mounted: Array<{ place: string; name: string; destroyed: boolean }> = [];
  let announced = 0;
  const parts = createPluginParts({
    client: {
      mcCall: async () => ({ content: "Item {}" }),
      subscribePlugins: (onChange: (plugins: unknown[]) => void) => {
        push = onChange;
        return () => undefined;
      },
      subscribePluginTopic: () => () => undefined,
    } as never,
    machines: {
      read: async () => [machine],
      follow: (onChange) => {
        onChange([machine]);
        return () => undefined;
      },
    },
    state,
    openReview: () => undefined,
    openThread: () => undefined,
    selected: () => undefined,
    marksChanged: () => {
      announced += 1;
    },
  });
  const port: PartPort = {
    mount: (place, name) => {
      // A part built from types the terminal does not have fails to build, as here.
      if (fails(place, name)) throw new Error(`cannot build ${name}`);
      const record = { place, name, destroyed: false };
      mounted.push(record);
      return {
        show: () => undefined,
        destroy: () => {
          record.destroyed = true;
        },
      };
    },
  };
  parts.attach(port);
  const publish = async (plugins: unknown[]) => {
    push(plugins);
    await parts.settled();
  };
  const alive = (place: string) =>
    mounted.filter((record) => record.place === place && !record.destroyed);
  return { parts, state, publish, mounted, alive, announced: () => announced };
}

const mark = { id: "audit-plugin", kind: "review", listed: false };

describe("plugin thread marks", () => {
  it("follows the plugin as it stops, restarts and changes its label", async () => {
    const at = setup();
    expect(at.parts.listed({ plugin: mark })).toBe(false);
    const before = at.announced();
    await at.publish([entry("audit-plugin", "running", kinds("Review"))]);
    expect(at.parts.listed({ plugin: mark })).toBe(false);
    expect(at.parts.markOf({ id: "t1", plugin: mark })).toBe("Review");
    expect(at.announced()).toBe(before + 1);

    await at.publish([entry("audit-plugin", "running", kinds("Audit"))]);
    expect(at.parts.markOf({ id: "t1", plugin: mark })).toBe("Audit");
    expect(at.announced()).toBe(before + 2);

    await at.publish([entry("audit-plugin", "stopped", kinds("Audit"))]);
    expect(at.parts.listed({ plugin: mark })).toBe(true);
    expect(at.parts.markOf({ id: "t1", plugin: mark })).toBeNull();
    expect(at.announced()).toBe(before + 3);
  });

  it("builds a header for the open thread, rebuilds it on a new title and drops it on removal", async () => {
    const at = setup();
    await at.publish([entry("audit-plugin", "running", kinds("Review", "header.qml"))]);
    const thread = { id: "t1", title: "One", plugin: mark };
    at.parts.showThread(thread);
    await at.parts.settled();
    expect(at.alive("pluginHeader")).toHaveLength(1);

    at.parts.showThread({ ...thread, title: "Two" });
    await at.parts.settled();
    expect(at.alive("pluginHeader")).toHaveLength(1);
    expect(at.mounted.filter((record) => record.place === "pluginHeader")).toHaveLength(2);

    await at.publish([entry("audit-plugin", "running", kinds("Review"))]);
    expect(at.alive("pluginHeader")).toHaveLength(0);

    at.parts.showThread(null);
    expect(at.alive("pluginHeader")).toHaveLength(0);
  });

  it("keeps sidebar sections in order and removes one when its plugin stops", async () => {
    const at = setup();
    const section = (qml: string) => ({ slots: [{ slot: "sidebar.sections", qml }] });
    await at.publish([
      entry("a", "running", section("a.qml")),
      entry("b", "running", section("b.qml")),
    ]);
    expect(at.alive("sidebarSections")).toHaveLength(2);

    await at.publish([
      entry("a", "running", section("a.qml")),
      entry("b", "stopped", section("b.qml")),
    ]);
    expect(at.alive("sidebarSections")).toHaveLength(1);
  });
});

describe("plugin parts that cannot be built", () => {
  const extras = (at: ReturnType<typeof setup>) =>
    at.state.get("pluginExtras") as { header: string | null; sections: string[] };

  it("says why a header could not be built and drops the message with the header", async () => {
    const at = setup((place) => place === "pluginHeader");
    await at.publish([entry("audit-plugin", "running", kinds("Review", "header.qml"))]);
    at.parts.showThread({ id: "t1", title: "One", plugin: mark });
    await at.parts.settled();
    expect(at.alive("pluginHeader")).toHaveLength(0);
    expect(extras(at).header).toContain("audit-plugin failed: cannot build");

    at.parts.showThread(null);
    expect(extras(at).header).toBeNull();
  });

  it("says why a section could not be built and still builds the ones after it, in order", async () => {
    const at = setup((_place, name) => name.includes("a.qml"));
    const section = (qml: string) => ({ slots: [{ slot: "sidebar.sections", qml }] });
    await at.publish([
      entry("a", "running", section("a.qml")),
      entry("b", "running", section("b.qml")),
      entry("c", "running", section("c.qml")),
    ]);
    expect(extras(at).sections).toHaveLength(1);
    expect(extras(at).sections[0]).toContain("a failed: cannot build");
    expect(at.alive("sidebarSections").map((record) => record.name)).toEqual([
      "local/b@1.0.0/b.qml",
      "local/c@1.0.0/c.qml",
    ]);

    // The failure is remembered, not retried on every change, and goes with its plugin.
    await at.publish([
      entry("a", "stopped", section("a.qml")),
      entry("b", "running", section("b.qml")),
    ]);
    expect(extras(at).sections).toEqual([]);
    expect(at.alive("sidebarSections")).toHaveLength(1);
  });
});
