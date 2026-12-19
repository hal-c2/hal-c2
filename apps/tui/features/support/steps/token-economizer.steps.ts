// TokenEconomizer's page in the terminal: its "TokenEconomizer…" palette command stands in
// for the plugin's QML page, which a terminal cannot host. The plugin's own proofs are the
// MC's; this plays its `status`, `microSkills*` and `toolPrune*` calls and topics.
import { expect } from "bun:test";

import type { TuiSelectState } from "../../../src/host/composerState.ts";
import { step } from "../../steps.ts";
import { scm, statusText } from "../gitWorld.ts";
import { mc } from "../settingsWorld.ts";
import { hostState } from "../threadWorld.ts";
import { settle as settled, type World } from "../world.ts";
import { command, pick } from "./slice-repository.steps.ts";

interface Fact {
  id: string;
  claim: string;
  source: string;
  state: string;
  evidence: { confirms: number; contradicts: number; firingRate: number | null };
}

interface Entry {
  projectId: string;
  held?: string;
  file?: string;
  history: Record<string, unknown>;
  skills: Fact[];
  dropped: string[];
}

interface Prune {
  projectId: string;
  provider: string;
  sessions: number;
  off: string[];
  proposed: string[];
  unresolved: string[];
  away: string[];
  tools: Record<string, Record<string, unknown>>;
}

interface Plugin {
  entry: Entry | null;
  /** What a held project's file reads as once the person has repaired it. */
  repaired: Entry | null;
  /** Tool pruning's evidence: on the topic, and what only a call by name finds. */
  onTopic: Prune[];
  byName: Prune[];
  unreadable: string[];
  calls: Array<{ method: string; input: Record<string, unknown> }>;
  /** What the loop guard's `status` and topic carry, per machine ("" is this one). */
  guard: Record<string, Record<string, unknown>>;
  /** The environments the plugin was asked on. */
  environments: Set<string>;
}

type PluginWorld = World & { economizer?: Plugin };

const select = (ctx: World) => ctx.host!.state.get("select") as TuiSelectState;
const plugin = (ctx: PluginWorld) => {
  expect(ctx.economizer, "an MC running the TokenEconomizer plugin").toBeDefined();
  return ctx.economizer!;
};
const labels = (ctx: World) => select(ctx).options.map((option) => option.label);
const described = (ctx: World, label: string) => {
  const option = select(ctx).options.find((each) => each.label === label);
  expect(option, `no "${label}" in the picker: ${labels(ctx).join(" | ")}`).toBeDefined();
  return option!.description;
};
const pageOpen = (ctx: World) =>
  ctx.host !== undefined && select(ctx).open && select(ctx).title.startsWith("TokenEconomizer");

const FACT: Fact = {
  id: "fact-1",
  claim: "Run the tests with mix test --no-start",
  source: "turns",
  state: "ACTIVE",
  evidence: { confirms: 4, contradicts: 0, firingRate: 0.5 },
};
const entry = (extra: Partial<Entry> = {}): Entry => ({
  projectId: "p1",
  history: {},
  skills: [],
  dropped: [],
  ...extra,
});
const tool = (state: string) => ({
  state,
  unusedSessions: 6,
  unusedPrompts: 12,
  loadedSessions: 6,
});
const prune = (extra: Partial<Prune> = {}): Prune => ({
  projectId: "p1",
  provider: "claudeAgent",
  sessions: 6,
  off: [],
  proposed: [],
  unresolved: [],
  away: [],
  tools: {},
  ...extra,
});

const runningMc = (ctx: PluginWorld) => {
  scm(ctx);
  const state: Plugin = {
    entry: null,
    repaired: null,
    onTopic: [],
    byName: [],
    unreadable: [],
    calls: [],
    guard: {},
    environments: new Set(),
  };
  ctx.economizer = state;
  mc(ctx).pluginsOf = () => [{ id: "token-economizer", enabled: true, status: "running" }];
  mc(ctx).on(
    "plugins.call",
    (payload: { id: string; method: string; input: Record<string, any> }, env?: string) => {
      expect(payload.id).toBe("token-economizer");
      const { method, input } = payload;
      state.environments.add(env ?? "");
      state.calls.push({ method, input });
      const current = state.entry;
      const own = () => ({ mode: "envfacts", projects: [structuredClone(state.entry)] });
      switch (method) {
        case "status":
          return (
            state.guard[env ?? ""] ?? {
              mode: "nudge",
              watching: 0,
              nudges: 0,
              aborts: 0,
              recent: [],
            }
          );
        case "toolPrune":
          return input.projectId
            ? {
                mode: "auto",
                projects: [...state.onTopic, ...state.byName].filter(
                  (each) => each.projectId === input.projectId,
                ),
              }
            : { mode: "auto", projects: state.onTopic, unreadable: state.unreadable };
        case "microSkills":
          // Asked by name, a held project's file is read again.
          if (input.projectId && current?.held && state.repaired) state.entry = state.repaired;
          return input.projectId
            ? own()
            : { mode: "envfacts", projects: current ? [structuredClone(current)] : [] };
        case "microSkills.drop":
          if (current) {
            current.skills = current.skills.filter((fact) => fact.id !== input.id);
            current.dropped = [...current.dropped, String(input.id)];
          }
          return own();
        case "microSkills.restore":
          if (current) current.dropped = current.dropped.filter((id) => id !== input.id);
          return own();
        case "microSkills.forget":
          // The facts go, dropped ones stay dropped, and the import runs again.
          if (current) {
            current.skills = [];
            current.history = { state: "running", threads: 5, threadsRead: 0 };
          }
          return own();
        default:
          return {};
      }
    },
  );
};
step("an MC running the TokenEconomizer plugin", runningMc);
step("an MC running the TokenEconomizer plugin with micro-skills", runningMc);

step("the person opens TokenEconomizer's page", async (ctx: PluginWorld) => {
  plugin(ctx);
  await command(ctx, "TokenEconomizer…");
});

// Opens a row of the page's root and checks it came up.
const into = async (ctx: PluginWorld, label: string) => {
  if (!pageOpen(ctx)) await command(ctx, "TokenEconomizer…");
  if (select(ctx).title !== "TokenEconomizer") await pick(ctx, "Back");
  await pick(ctx, label);
};

// --- Micro-skills ------------------------------------------------------------------------------

step("TokenEconomizer's history import on a project is under way", (ctx: PluginWorld) => {
  plugin(ctx).entry = entry({
    history: { state: "running", threads: 5, threadsRead: 2, skipped: { "too old": 3 } },
  });
});

step(
  "the project shows how many threads the import read of how many, and what it left out",
  async (ctx: PluginWorld) => {
    await into(ctx, "Micro-skills: Project one");
    expect(labels(ctx)).toContain(
      "Import from earlier threads: running, read 2 of 5 thread(s); left out too old: 3",
    );
  },
);

step("the person forgets what the project learned there", async (ctx: PluginWorld) => {
  await pick(
    ctx,
    "Import from earlier threads: running, read 2 of 5 thread(s); left out too old: 3",
  );
  expect(plugin(ctx).calls).toContainEqual({
    method: "microSkills.forget",
    input: { projectId: "p1" },
  });
});

step(
  "the page shows the project having learned nothing, its import running again",
  (ctx: PluginWorld) => {
    expect(pageOpen(ctx)).toBe(true);
    expect(labels(ctx)).toEqual([
      "Import from earlier threads: running, read 0 of 5 thread(s)",
      "Back",
    ]);
  },
);

step("TokenEconomizer has learned a fact on a project", async (ctx: PluginWorld) => {
  const state = plugin(ctx);
  const open = pageOpen(ctx);
  state.entry = entry({ skills: [structuredClone(FACT)] });
  // A page that is open follows the plugin's topic, as it does when the first fact lands.
  if (open) {
    mc(ctx).emitPluginTopic("", "token-economizer", "microSkillsProjects", {
      projects: ["p1"],
    });
    await settled(ctx);
  }
});

step("the page says nothing is learned yet", (ctx: PluginWorld) => {
  expect(labels(ctx)).toContain("Micro-skills: nothing learned yet");
});

step(
  "the fact is listed with how many turns confirmed it and how often it fires",
  async (ctx: PluginWorld) => {
    if (select(ctx).title !== "TokenEconomizer · Project one")
      await into(ctx, "Micro-skills: Project one");
    expect(described(ctx, FACT.claim)).toContain("confirmed by 4 turns");
    expect(described(ctx, FACT.claim)).toContain("fires 50%");
  },
);

step("the person drops the fact there", async (ctx: PluginWorld) => {
  await pick(ctx, FACT.claim);
  await pick(ctx, "Drop");
});

step("a new conversation in that project is not told the fact", (ctx: PluginWorld) => {
  // What a new conversation is told is the plugin's own (the MC proves it): the terminal's
  // part is that the drop reached the plugin for this fact, which no longer lists it.
  expect(plugin(ctx).calls).toContainEqual({
    method: "microSkills.drop",
    input: { projectId: "p1", id: FACT.id },
  });
  expect(plugin(ctx).entry!.skills).toEqual([]);
});

step("the page lists it as dropped, with a way to restore it", (ctx: PluginWorld) => {
  expect(labels(ctx)).not.toContain(FACT.claim);
  expect(described(ctx, `Dropped: ${FACT.id}, never staged or learned again`)).toBe(
    "Choose to restore it",
  );
});

step(
  "TokenEconomizer holds a project's micro-skills, its saved file not being valid JSON",
  (ctx: PluginWorld) => {
    const state = plugin(ctx);
    state.entry = entry({
      held: "The saved file is not valid JSON.",
      file: "/data/micro-skills/p1.json",
    });
    state.repaired = entry({ skills: [structuredClone(FACT)] });
  },
);

step(
  "the page shows the project as held, saying why and naming its file",
  async (ctx: PluginWorld) => {
    expect(labels(ctx)).toContain("Micro-skills: Project one (held)");
    await pick(ctx, "Micro-skills: Project one (held)");
    expect(labels(ctx).join(" ")).toContain("not valid JSON");
    expect(labels(ctx)).toContain("/data/micro-skills/p1.json");
  },
);

step("the page offers no way to drop or forget there", (ctx: PluginWorld) => {
  expect(labels(ctx).filter((label) => label !== "Back")).not.toContain("Drop");
  expect(labels(ctx).some((label) => label.startsWith("Import from"))).toBe(false);
  expect(labels(ctx)).toContain("Read again");
});

step("the person repairs the file and reads it again from the page", async (ctx: PluginWorld) => {
  await pick(ctx, "Read again");
  expect(plugin(ctx).calls).toContainEqual({
    method: "microSkills",
    input: { projectId: "p1" },
  });
});

// --- Tool pruning ---------------------------------------------------------------------------------

step('a project where "CronCreate" is turned off for Claude', (ctx: PluginWorld) => {
  plugin(ctx).onTopic = [prune({ off: ["CronCreate"], tools: { CronCreate: tool("off") } })];
});

step(
  'a project where "CronCreate" was turned off for Claude before the MC restarted',
  (ctx: PluginWorld) => {
    // The plugin has loaded nothing since: only a call by the project's name finds it.
    plugin(ctx).byName = [prune({ off: ["CronCreate"], tools: { CronCreate: tool("off") } })];
  },
);

step("the page asked for the project's tools by name", (ctx: PluginWorld) => {
  expect(plugin(ctx).calls).toContainEqual({
    method: "toolPrune",
    input: { projectId: "p1" },
  });
});

step('the page shows "CronCreate" as off, with the evidence for it', async (ctx: PluginWorld) => {
  await into(ctx, "Tool pruning: Project one, Claude");
  expect(described(ctx, "CronCreate · Off")).toContain(
    "unused for the last 6 conversation(s) and 12 prompt(s); loaded in 6",
  );
});

step("the page offers to give it back", (ctx: PluginWorld) => {
  expect(described(ctx, "CronCreate · Off")).toContain("give it back");
  expect(labels(ctx)).toContain("Give all back");
});

step(
  "tool pruning heard only part of a turn of a Claude thread in a project",
  (ctx: PluginWorld) => {
    plugin(ctx).onTopic = [prune()];
  },
);

step("it could not read that turn back from the thread", (ctx: PluginWorld) => {
  const state = plugin(ctx);
  state.onTopic = [prune({ unresolved: ["thread-1"] })];
  state.unreadable = ["claudeAgent"];
});

step(
  "the page shows that nothing is turned off for the project's new conversations until that thread is read back",
  async (ctx: PluginWorld) => {
    expect(labels(ctx)).toContain("Tool pruning held for Claude");
    await pick(ctx, "Tool pruning: Project one, Claude");
    expect(labels(ctx).join(" ")).toContain(
      "Nothing is turned off for this project's new conversations until 1 thread(s) are read back",
    );
    expect(labels(ctx)).toContain("Holding pruning off: thread-1");
  },
);

step(
  "the thread moved to another machine before that turn could be read back",
  (ctx: PluginWorld) => {
    plugin(ctx).onTopic = [prune({ away: ["thread-1"] })];
  },
);

step("the page lists the thread as away, not as holding pruning off", async (ctx: PluginWorld) => {
  await pick(ctx, "Tool pruning: Project one, Claude");
  expect(labels(ctx)).toContain(
    "Away on another machine, holding nothing off until it comes back: thread-1",
  );
  expect(labels(ctx).some((label) => label.startsWith("Holding pruning off"))).toBe(false);
});

// --- The machine picker and the loop guard's recent redirects -------------------------------------

step(
  "the person opens TokenEconomizer's page on {string}",
  async (ctx: PluginWorld, label: string) => {
    plugin(ctx);
    await command(ctx, "TokenEconomizer…");
    await pick(ctx, label);
  },
);

step("{string} has TokenEconomizer redirecting stuck agents", (ctx: PluginWorld, label: string) => {
  plugin(ctx).guard[`env-${label}`] = {
    mode: "nudge",
    watching: 0,
    nudges: 3,
    aborts: 0,
    recent: [],
  };
});

step("the page shows the loop guard of {string}", (ctx: PluginWorld, label: string) => {
  expect(plugin(ctx).environments.has(`env-${label}`)).toBe(true);
  expect(pageOpen(ctx)).toBe(true);
  expect(select(ctx).title).toBe(`TokenEconomizer · ${label}`);
  expect(described(ctx, "Loop guard")).toContain("3 redirects");
});

step(
  "the person is told {string}'s TokenEconomizer cannot be read",
  (ctx: PluginWorld, label: string) => {
    expect(statusText(ctx)).toBe(`${label} is offline; its TokenEconomizer cannot be read.`);
    expect(plugin(ctx).environments.has(`env-${label}`)).toBe(false);
  },
);

step("the loop guard redirected a stuck turn in another thread", (ctx: PluginWorld) => {
  // The terminal lists this MC's threads; one more than the open one is there to go to.
  (ctx.fake!.latestShell().threads as unknown as unknown[]).push({
    id: "t2",
    projectId: "p1",
    title: "Thread two",
    updatedAt: "2026-07-13T00:00:00.000Z",
    session: { status: "idle" },
    latestTurn: null,
  } as never);
  plugin(ctx).guard[""] = {
    mode: "nudge",
    watching: 0,
    nudges: 1,
    aborts: 0,
    recent: [
      {
        runId: "run-1",
        threadId: "t2",
        at: "2026-12-16T10:05:00Z",
        action: "nudge",
        reason: "the same edit failed 4 times",
      },
    ],
  };
});

step("the page lists the redirect with when it happened and why", (ctx: PluginWorld) => {
  expect(described(ctx, "2026-12-16 10:05 · redirected · the same edit failed 4 times")).toBe(
    "Open thread",
  );
});

step("the person opens the thread of the redirect", async (ctx: PluginWorld) => {
  await into(ctx, "2026-12-16 10:05 · redirected · the same edit failed 4 times");
});

step("the terminal shows that thread", (ctx: PluginWorld) => {
  expect(hostState(ctx, "page").threadId).toBe("t2");
});
