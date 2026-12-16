import { describe, expect, it } from "bun:test";

import type { FeatureKit } from "./kit.ts";
import { createTokenEconomizerFeature, factEvidence, importLine } from "./tokenEconomizer.ts";

type Menu = {
  title: string;
  index?: number;
  options: Array<{ label: string; value: string }>;
  onChoose?: (value: string) => void;
};

/** A kit whose plugin list and topics the test publishes, and whose picker it can read. */
function setup() {
  const menus: Menu[] = [];
  let plugins: (list: unknown[]) => void = () => {};
  const topics = new Map<string, (value: unknown) => void>();
  let changed = 0;
  const calls: Array<{ method: string; input: unknown }> = [];
  // What the picker shows when something other than the page has been opened over it.
  let elsewhere: string | null = null;
  // Held calls: a write action stays in flight until the test lets it settle.
  let hold: Promise<void> | null = null;
  const projects: unknown[] = [];
  const dispatched: Array<{ action: string; payload: unknown }> = [];
  const statuses: string[] = [];
  const local = {
    id: "local",
    label: "This machine",
    local: true,
    online: true,
    version: null,
    capabilities: null,
    host: null,
  };
  let machineList: unknown[] = [local];
  const kit = {
    client: {
      mcCall: async (_rpc: string, payload: { method: string; input: unknown }) => {
        calls.push({ method: payload.method, input: payload.input });
        if (hold && /^(toolPrune(Apply|Restore)|microSkills\.)/.test(payload.method)) await hold;
        return payload.method === "microSkills" ? { mode: "envfacts", projects } : {};
      },
      subscribePlugins: (onPlugins: (list: unknown[]) => void) => ((plugins = onPlugins), () => {}),
      subscribePluginTopic: (_id: string, name: string, onValue: (value: unknown) => void) => {
        topics.set(name, onValue);
        onValue(null);
        return () => topics.delete(name);
      },
    },
    machines: { read: async () => machineList },
    dispatch: (action: string, payload: unknown) => {
      dispatched.push({ action, payload });
      return true;
    },
    store: {
      getState: () => ({
        shell: { projects: [{ id: "p1", title: "Shop" }], threads: [{ id: "t1" }] },
      }),
    },
    state: {
      get: () => {
        if (elsewhere !== null) return { open: true, title: elsewhere };
        const last = menus.at(-1);
        return last ? { open: true, title: last.title, index: 2 } : { open: false };
      },
    },
    menu: (spec: Menu) => menus.push(spec),
    textWidth: () => 40,
    status: (text: string) => statuses.push(text),
    track: <T>(promise: Promise<T>) => promise,
    commandsChanged: () => changed++,
  } as unknown as FeatureKit;
  return {
    feature: createTokenEconomizerFeature(kit),
    menus,
    topics,
    plugins: (list: unknown[]) => plugins(list),
    changed: () => changed,
    calls,
    projects,
    dispatched,
    statuses,
    local,
    machines: (list: unknown[]) => (machineList = list),
    open: (title: string) => (elsewhere = title),
    hold: () => {
      let release: () => void = () => {};
      hold = new Promise<void>((resolve) => (release = resolve));
      return release;
    },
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

  it("follows its topics while open and redraws at the cursor, never polling", async () => {
    const world = setup();
    world.feature.dispatch("tokenEconomizer.open", undefined);
    await settle();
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

  it("stops following when disposed", async () => {
    const world = setup();
    world.feature.dispatch("tokenEconomizer.open", undefined);
    await settle();
    world.feature.dispose?.();
    expect(world.topics.size).toBe(0);
  });
});

describe("the machine picker and the redirects list", () => {
  const studio = { ...setup().local, id: "env-studio", label: "studio", local: false };
  const attic = { ...studio, id: "env-attic", label: "attic", online: false };

  it("picks a machine of the cluster, and says when one is offline", async () => {
    const world = setup();
    world.machines([world.local, studio, attic]);
    world.feature.dispatch("tokenEconomizer.open", undefined);
    await settle();
    const picker = world.menus.at(-1)!;
    expect(picker.title).toBe("TokenEconomizer · machine");
    picker.onChoose!("env-attic");
    expect(world.statuses.at(-1)).toContain("attic is offline");
    expect(world.topics.size).toBe(0);
    picker.onChoose!("env-studio");
    expect(world.menus.at(-1)!.title).toBe("TokenEconomizer · studio");
    expect(world.topics.size).toBe(3);
  });

  it("lists the five latest redirects newest first, and opens the thread", async () => {
    const world = setup();
    world.feature.dispatch("tokenEconomizer.open", undefined);
    await settle();
    // Newest first, as the plugin publishes them.
    const recent = Array.from({ length: 6 }, (_, index) => ({
      runId: `r${index}`,
      threadId: index === 5 ? "t1" : `gone${index}`,
      at: `2026-12-16T10:0${index}:00Z`,
      action: index === 5 ? "stop" : "nudge",
      reason: `reason ${index}`,
    })).toReversed();
    world.topics.get("loopGuard")!({ mode: "nudge", recent });
    const rows = world.menus.at(-1)!.options.filter((o) => o.value.startsWith("recent:"));
    expect(rows.map((row) => row.label)).toEqual([
      "2026-12-16 10:05 · offered to stop · reason 5",
      "2026-12-16 10:04 · redirected · reason 4",
      "2026-12-16 10:03 · redirected · reason 3",
      "2026-12-16 10:02 · redirected · reason 2",
      "2026-12-16 10:01 · redirected · reason 1",
    ]);
    world.menus.at(-1)!.onChoose!("recent:t1");
    expect(world.dispatched).toEqual([{ action: "thread.open", payload: { key: "local:t1" } }]);
    world.menus.at(-1)!.onChoose!("recent:gone4");
    expect(world.dispatched).toHaveLength(1);
    expect(world.statuses.at(-1)).toContain("no longer here");
  });

  it("opens a redirect's thread on another machine, and says when it is out of reach", async () => {
    const world = setup();
    world.machines([world.local, studio]);
    world.feature.dispatch("tokenEconomizer.open", undefined);
    await settle();
    world.menus.at(-1)!.onChoose!("env-studio");
    world.topics.get("loopGuard")!({
      mode: "nudge",
      recent: [
        {
          runId: "r1",
          threadId: "far",
          at: "2026-12-16T10:00:00Z",
          action: "nudge",
          reason: "stuck",
        },
      ],
    });
    world.menus.at(-1)!.onChoose!("recent:far");
    expect(world.dispatched).toHaveLength(0);
    expect(world.statuses.at(-1)).toContain("studio is out of reach");
    // The cluster merges every member's threads into the one list, so it opens like any other.
    world.topics.get("loopGuard")!({
      mode: "nudge",
      recent: [
        {
          runId: "r2",
          threadId: "t1",
          at: "2026-12-16T10:01:00Z",
          action: "nudge",
          reason: "stuck",
        },
      ],
    });
    world.menus.at(-1)!.onChoose!("recent:t1");
    expect(world.dispatched).toEqual([{ action: "thread.open", payload: { key: "local:t1" } }]);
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

const PRUNE = {
  projectId: "p1",
  provider: "claudeAgent",
  off: ["CronCreate"],
  proposed: ["WebFetch"],
  tools: {
    CronCreate: { state: "off" },
    WebFetch: { state: "proposed" },
    Grep: { state: "kept" },
  },
};
const target = { projectId: "p1", provider: "claudeAgent" };

/** Open the page on one project's tool pruning, as the person does, and return the picker. */
async function onPrune() {
  const world = setup();
  world.feature.dispatch("tokenEconomizer.open", undefined);
  await settle();
  world.topics.get("toolPrune")!({ mode: "auto", projects: [PRUNE] });
  world.menus.at(-1)!.onChoose!("prune:p1:claudeAgent");
  await settle();
  world.calls.length = 0;
  return world;
}
const choose = (world: Awaited<ReturnType<typeof onPrune>>, value: string) =>
  world.menus.at(-1)!.onChoose!(value);
const settle = () => new Promise((resolve) => setTimeout(resolve, 0));

describe("the page's write actions reach the plugin", () => {
  it("applies the proposal", async () => {
    const world = await onPrune();
    choose(world, "applyAll");
    await settle();
    expect(world.calls).toEqual([{ method: "toolPruneApply", input: target }]);
  });

  it("gives all tools back", async () => {
    const world = await onPrune();
    choose(world, "restoreAll");
    await settle();
    expect(world.calls).toEqual([{ method: "toolPruneRestore", input: target }]);
  });

  it("turns one tool off, or gives one back, by its state", async () => {
    const world = await onPrune();
    choose(world, "tool:WebFetch");
    choose(world, "tool:CronCreate");
    choose(world, "tool:Grep");
    await settle();
    expect(world.calls).toEqual([
      { method: "toolPruneApply", input: { ...target, tools: ["WebFetch"] } },
      { method: "toolPruneRestore", input: { ...target, tools: ["CronCreate"] } },
      { method: "toolPruneApply", input: { ...target, tools: ["Grep"] } },
    ]);
  });

  it("restores a dropped micro-skill", async () => {
    const world = setup();
    world.projects.push({ projectId: "p1", skills: [], dropped: ["f1"] });
    world.feature.dispatch("tokenEconomizer.open", undefined);
    await settle();
    world.menus.at(-1)!.onChoose!("skills:p1");
    await settle();
    world.calls.length = 0;
    world.menus.at(-1)!.onChoose!("dropped:f1");
    await settle();
    expect(world.calls).toEqual([
      { method: "microSkills.restore", input: { projectId: "p1", id: "f1" } },
    ]);
  });
});

describe("an action settling after the person moved on", () => {
  it("does not pop the page back over what they opened", async () => {
    const world = await onPrune();
    const release = world.hold();
    choose(world, "applyAll");
    world.open("Switch model");
    const drawn = world.menus.length;
    release();
    await settle();
    expect(world.menus.length).toBe(drawn);
  });

  it("shows the page again when nothing else was opened", async () => {
    const world = await onPrune();
    const release = world.hold();
    choose(world, "applyAll");
    const drawn = world.menus.length;
    release();
    await settle();
    expect(world.menus.length).toBe(drawn + 1);
    expect(world.menus.at(-1)!.title).toContain("TokenEconomizer");
  });
});
