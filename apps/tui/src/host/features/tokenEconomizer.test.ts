import { describe, expect, it } from "bun:test";

import type { FeatureKit } from "./kit.ts";
import { createTokenEconomizerFeature, factEvidence, importLine } from "./tokenEconomizer.ts";

type Menu = { title: string; index?: number; options: Array<{ label: string; value: string }> };

/** A kit whose plugin list and topics the test publishes, and whose picker it can read. */
function setup() {
  const menus: Menu[] = [];
  let plugins: (list: unknown[]) => void = () => {};
  const topics = new Map<string, (value: unknown) => void>();
  let changed = 0;
  const kit = {
    client: {
      mcCall: async (_rpc: string, payload: { method: string }) =>
        payload.method === "microSkills" ? { mode: "envfacts", projects: [] } : {},
      subscribePlugins: (onPlugins: (list: unknown[]) => void) => ((plugins = onPlugins), () => {}),
      subscribePluginTopic: (_id: string, name: string, onValue: (value: unknown) => void) => {
        topics.set(name, onValue);
        onValue(null);
        return () => topics.delete(name);
      },
    },
    store: { getState: () => ({ shell: { projects: [{ id: "p1", title: "Shop" }] } }) },
    state: {
      get: () => {
        const last = menus.at(-1);
        return last ? { open: true, title: last.title, index: 2 } : { open: false };
      },
    },
    menu: (spec: Menu) => menus.push(spec),
    textWidth: () => 40,
    status: () => {},
    track: <T>(promise: Promise<T>) => promise,
    commandsChanged: () => changed++,
  } as unknown as FeatureKit;
  return {
    feature: createTokenEconomizerFeature(kit),
    menus,
    topics,
    plugins: (list: unknown[]) => plugins(list),
    changed: () => changed,
  };
}

describe("the TokenEconomizer command follows the plugin", () => {
  it("is offered only while the MC runs the plugin", () => {
    const world = setup();
    expect(world.feature.commands?.()).toEqual([]);
    world.plugins([{ id: "token-economizer", enabled: true, status: "running" }]);
    expect(world.feature.commands?.().map((command) => command.title)).toEqual([
      "TokenEconomizer…",
    ]);
    world.plugins([{ id: "token-economizer", enabled: true, status: "stopped" }]);
    expect(world.feature.commands?.()).toEqual([]);
    expect(world.changed()).toBe(2);
  });

  it("follows its topics while open and redraws at the cursor, never polling", () => {
    const world = setup();
    world.feature.dispatch("tokenEconomizer.open", undefined);
    expect([...world.topics.keys()].sort()).toEqual([
      "loopGuard",
      "microSkillsProjects",
      "toolPrune",
    ]);
    const before = world.menus.length;
    world.topics.get("loopGuard")!({ mode: "nudge", watching: 1, nudges: 2, aborts: 0 });
    const redrawn = world.menus.at(-1)!;
    expect(world.menus.length).toBe(before + 1);
    expect(redrawn.index).toBe(2);
    expect(redrawn.options[0]!.label).toBe("Loop guard");
  });

  it("stops following when disposed", () => {
    const world = setup();
    world.feature.dispatch("tokenEconomizer.open", undefined);
    world.feature.dispose?.();
    expect(world.topics.size).toBe(0);
  });
});

describe("the page's words", () => {
  it("states a fact's evidence", () => {
    expect(
      factEvidence({
        id: "f",
        claim: "c",
        state: "CANDIDATE",
        staged: true,
        evidence: { confirms: 1, contradicts: 2, firingRate: null },
      }),
    ).toBe(
      "learned from turns · forming, staged · confirmed by 1 turn, contradicted by 2 · not yet exercised",
    );
  });

  it("states an import and what it left out", () => {
    expect(importLine(undefined)).toBe("Not imported from earlier threads");
    expect(
      importLine({ state: "done", threads: 4, threadsRead: 3, turns: 9, skipped: { old: 1 } }),
    ).toBe(
      "Import from earlier threads: done, read 3 of 4 thread(s), 9 turns learned from; left out old: 1",
    );
  });
});
