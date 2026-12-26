import { describe, expect, it } from "bun:test";
import type { PluginEntry } from "@hal-c2/contracts";

import { createPluginSources, digestOf, type PluginFile, type WireFile } from "./pluginSources.ts";
import type { Machine } from "./sections/shared.ts";

const file = (path: string, revision = "r1", machine = "local"): PluginFile => ({
  machine: { id: machine } as Machine,
  plugin: { id: "audit", version: "1.0.0", revision } as unknown as PluginEntry,
  path,
});

const turn = () => new Promise<void>((resolve) => setImmediate(resolve));

function world(answer: (asked: PluginFile) => WireFile) {
  const fetched: string[] = [];
  let changes = 0;
  const sources = createPluginSources({
    fetch: async (asked) => {
      fetched.push(`${asked.machine.id}:${asked.path}`);
      return answer(asked);
    },
    changed: () => (changes += 1),
  });
  return { sources, fetched, changes: () => changes };
}

describe("the files of plugin parts", () => {
  it("are known by their bytes, however they were sent", async () => {
    const text = "Item { /* é */ }";
    const w = world(({ machine }) =>
      machine.id === "local"
        ? { content: text, encoding: "utf8" }
        : { content: Buffer.from(text).toString("base64"), encoding: "base64" },
    );
    const [a, b] = [file("a.qml"), file("a.qml", "r2", "work")];
    w.sources.ensure(a);
    w.sources.ensure(b);
    await turn();
    expect(w.sources.of(b)).toEqual(w.sources.of(a));
    expect(digestOf(w.sources.of(a))).toBe(
      new Bun.CryptoHasher("sha256").update(text).digest("hex"),
    );
  });

  it("are fetched once for each list their machine sends", async () => {
    const w = world(() => ({ content: "Item {}" }));
    w.sources.ensure(file("a.qml"));
    w.sources.ensure(file("a.qml"));
    await turn();
    w.sources.ensure(file("a.qml"));
    w.sources.listed("work");
    w.sources.ensure(file("a.qml"));
    expect(w.fetched).toHaveLength(1);
    w.sources.listed("local");
    w.sources.ensure(file("a.qml"));
    expect(w.fetched).toHaveLength(2);
    expect(w.sources.of(file("a.qml"))).not.toBeNull();
    await turn();
    // The same came: nothing to draw again.
    expect(w.changes()).toBe(1);
  });

  it("are not known for a revision until it came, nor taken from another one", async () => {
    let revision = "r1";
    const w = world(() => ({ content: `Item { /* ${revision} */ }`, revision }));
    w.sources.ensure(file("a.qml"));
    await turn();
    expect(w.sources.of(file("a.qml", "r2"))).toBeNull();
    // The machine still answers with the old package.
    w.sources.ensure(file("a.qml", "r2"));
    await turn();
    expect(w.sources.of(file("a.qml", "r2"))).toBeNull();
    revision = "r2";
    w.sources.listed("local");
    w.sources.ensure(file("a.qml", "r2"));
    await turn();
    expect(w.sources.of(file("a.qml", "r2"))).toMatchObject({ text: "Item { /* r2 */ }" });
  });

  it("are let go when nothing uses them, whatever still comes", async () => {
    const w = world(() => ({ content: "Item {}" }));
    w.sources.ensure(file("a.qml"));
    w.sources.ensure(file("b.qml"));
    await turn();
    w.sources.ensure(file("c.qml"));
    w.sources.keep([file("b.qml")]);
    await turn();
    expect(["a.qml", "b.qml", "c.qml"].map((path) => w.sources.of(file(path)) !== null)).toEqual([
      false,
      true,
      false,
    ]);
    expect(w.changes()).toBe(2);
  });
});
