import { describe, expect, it } from "bun:test";

import {
  boundChords,
  builtInLayers,
  chordHint,
  describeAction,
  effectiveChord,
  fitHint,
  KEYBINDING_GROUPS,
  KEYMAP_LAYERS,
  KEYMAP_PARITY,
  keyNameOf,
  liveGroups,
  hasOverrides,
  rebindLayers,
  retiredKeys,
} from "./keymap.ts";

describe("keymap reference", () => {
  it("documents non-empty groups, each with described bindings", () => {
    expect(KEYBINDING_GROUPS.length).toBeGreaterThan(0);
    for (const group of KEYBINDING_GROUPS) {
      expect(group.title.length).toBeGreaterThan(0);
      expect(group.bindings.length).toBeGreaterThan(0);
      for (const binding of group.bindings) {
        expect(binding.keys.length).toBeGreaterThan(0);
        expect(binding.description.length).toBeGreaterThan(0);
      }
    }
  });

  it("covers the headline shortcuts", () => {
    const all = KEYBINDING_GROUPS.flatMap((g) => g.bindings);
    expect(all.some((b) => b.keys === "^K")).toBe(true);
    expect(all.some((b) => b.description.includes("plan / build"))).toBe(true);
  });
});

describe("keymap layers", () => {
  it("lists every bound chord in the reference", () => {
    const documented = new Set(
      KEYBINDING_GROUPS.flatMap((group) =>
        group.bindings.flatMap((binding) => binding.chords ?? []),
      ),
    );
    expect(boundChords().filter((chord) => !documented.has(chord))).toEqual([]);
  });

  it("binds each parity row's chords in the conversation", () => {
    const compose: Record<string, string> = KEYMAP_LAYERS.compose;
    const bound = new Map<string, string>();
    for (const [chord, action] of Object.entries(compose)) {
      for (const part of chord.split(",")) bound.set(part.trim(), action);
    }
    for (const row of KEYMAP_PARITY) {
      expect(row.chords.every((chord) => bound.has(chord))).toBe(true);
    }
  });
});

describe("resetting every key", () => {
  // What the engine was started with, which it keeps.
  const held = {
    "ctrl+t": "thread.new",
    "ctrl+k": null,
    list: { j: null, x: "next" },
  };

  it("spells a chord the engine's overrides took twice, and leaves the rest", () => {
    const layers = builtInLayers(held);
    expect(layers.compose!["ctrl+k, ctrl+k"]).toBe("palette.open");
    expect(layers.compose!["ctrl+k"]).toBeUndefined();
    expect(layers.compose!["ctrl+n"]).toBe("thread.new");
    // The thread list answers to its own section only.
    expect(Object.values(layers.list!)).toEqual(Object.values(KEYMAP_LAYERS.list));
    expect(layers.panel).toEqual(KEYMAP_LAYERS.panel);
  });

  it("is the built-in keymap itself where nothing was overridden", () => {
    expect(builtInLayers({})).toEqual(KEYMAP_LAYERS);
    expect(retiredKeys({}, KEYMAP_LAYERS, {})).toEqual([]);
  });

  it("lets through each key only an override still bound, in the modes it was live in", () => {
    expect(retiredKeys(held, builtInLayers(held), held)).toEqual([]);
    const retired = retiredKeys(held, builtInLayers(held), {});
    expect(retired).toContain("compose ctrl+t thread.new");
    expect(retired).toContain("list x next");
    expect(retired).not.toContain("compose x next");
    expect(retired.some((key) => key.includes("palette.open"))).toBe(false);
  });

  it("knows a file with keys of the user's from one without", () => {
    expect(hasOverrides({})).toBe(false);
    expect(hasOverrides({ list: {} })).toBe(false);
    expect(hasOverrides({ "ctrl+k": null })).toBe(true);
    expect(hasOverrides({ list: { x: "next" } })).toBe(true);
  });
});

describe("threads from the terminal", () => {
  it("switches threads with the chords the prompt has", () => {
    const { compose, terminal } = KEYMAP_LAYERS as Record<string, Record<string, string>>;
    const threads = Object.entries(compose!).filter(([, action]) =>
      /^thread\.(next|previous|jump\.\d)$/.test(action),
    );
    expect(threads).toHaveLength(11);
    expect(terminal).toMatchObject(Object.fromEntries(threads));
  });
});

describe("effectiveChord", () => {
  const palette = (overrides: Record<string, unknown> | undefined, mode = "compose") =>
    effectiveChord(KEYMAP_LAYERS, overrides, mode, "palette.open");

  it("is the layer's chord without overrides, and none where the mode binds it not", () => {
    expect(palette(undefined)).toBe("ctrl+k");
    expect(palette(undefined, "terminal")).toBeNull();
  });

  it("follows an unbind and a rebind", () => {
    expect(palette({ "ctrl+k": null })).toBeNull();
    expect(palette({ "ctrl+k": "thread.new" })).toBeNull();
    expect(palette({ "ctrl+k": null, "ctrl+t": "palette.open" })).toBe("ctrl+t");
    expect(palette({ "ctrl+k": null, f2: { action: "palette.open" } })).toBe("f2");
  });

  it("keeps the default chord when an override only adds a second", () => {
    expect(palette({ "ctrl+t": "palette.open" })).toBe("ctrl+k");
  });

  it("reaches modes without the chord through their layer or the global one", () => {
    expect(palette({ "ctrl+t": "palette.open" }, "terminal")).toBe("ctrl+t");
    expect(palette({ "ctrl+t": "palette.open" }, "list")).toBe("ctrl+t");
  });

  it("ignores a section for a named keymap", () => {
    expect(palette({ list: { "ctrl+t": "palette.open" }, "ctrl+k": null })).toBeNull();
  });

  it("spells a chord for the hint row", () => {
    expect(chordHint("ctrl+t")).toBe("^T");
    expect(chordHint("f2")).toBe("F2");
  });
});

describe("keyNameOf", () => {
  it("names a rebound action's new key, after it named the old one", () => {
    let layers = KEYMAP_LAYERS as Parameters<typeof rebindLayers>[0];
    const keyName = keyNameOf(() => layers);
    expect(keyName("palette.open")).toBe("^K");
    layers = rebindLayers(layers, "palette.open", "ctrl+t");
    expect(keyName("palette.open")).toBe("^T");
  });

  it("keeps the names of an action's modes apart", () => {
    const keyName = keyNameOf(() => KEYMAP_LAYERS);
    expect(keyName("palette.open")).toBe("^K");
    expect(keyName("palette.open", "terminal")).toBeNull();
  });
});

describe("fitHint", () => {
  const parts = [
    { text: "↑/↓ or click", rank: 0 },
    { text: "Enter apply", rank: 2 },
    { text: "^F favourite", rank: 3 },
    { text: "Esc cancel", rank: 1 },
  ];

  it("keeps every part, in order, when the row has room", () => {
    expect(fitHint(parts, 80)).toBe("↑/↓ or click · Enter apply · ^F favourite · Esc cancel");
  });

  it("drops the lowest-ranked parts first until the row fits", () => {
    expect(fitHint(parts, 52)).toBe("Enter apply · ^F favourite · Esc cancel");
    expect(fitHint(parts, 30)).toBe("Enter apply · ^F favourite");
    expect(fitHint(parts, 12)).toBe("^F favourite");
    expect(fitHint(parts, 5)).toBe("");
  });
});

describe("describeAction", () => {
  it("names the planner's sideways scroll for ←/→ on a settings page", () => {
    expect(describeAction("section.scrollLeft", "section")).toContain("Planner list");
    expect(describeAction("section.scrollRight", "section")).toContain("Planner list");
  });

  it("tells b in Settings from b on a Space page", () => {
    expect(describeAction("settings.loadBalancing", "settings")).toBe("Settings: load balancing");
    expect(describeAction("space.links", "space")).toContain("a page's links");
  });
});

describe("liveGroups", () => {
  it("names load balancing's own key once it is moved", () => {
    const layers = rebindLayers(KEYMAP_LAYERS, "settings.loadBalancing", "z");
    const entry = liveGroups(layers, undefined)
      .flatMap((group) => group.bindings)
      .find((binding) => binding.description === "Settings: load balancing");
    expect(entry?.keys).toBe("Z");
  });

  it("names the diff's commit key once it is moved, not the Space's history key", () => {
    const layers = rebindLayers(KEYMAP_LAYERS, "repo.reviewCommit", "z");
    const entry = liveGroups(layers, undefined)
      .flatMap((group) => group.bindings)
      .find((binding) => binding.actions?.includes("repo.reviewCommit"));
    expect(entry?.keys).toBe("Z");
  });
});
