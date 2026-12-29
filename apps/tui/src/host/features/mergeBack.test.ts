import { expect, it } from "bun:test";

import type { PickRequest } from "../composerState.ts";
import type { FeatureKit } from "./kit.ts";
import { createMergeBackFeature, forkSource } from "./mergeBack.ts";

const fork = (over: object = {}) => ({
  id: "fork",
  title: "Try Stripe",
  projectId: "p-desk",
  lineage: { relationshipToParent: "fork", parentThreadId: "plan" },
  latestTurn: { turnId: "run-2", state: "completed" },
  session: { activeTurnId: null },
  ...over,
});
const source = (over: object = {}) => ({
  id: "plan",
  title: "Plan billing",
  projectId: "p-desk",
  ...over,
});

function setup(first: object = fork(), from: object | null = source()) {
  const shell = (one: object, two: object | null) => ({
    machines: [{ id: "desk" }, { id: "laptop" }],
    projects: [
      { id: "p-desk", machineId: "desk" },
      { id: "p-laptop", machineId: "laptop" },
    ],
    threads: [one, ...(two ? [two] : [])],
  });
  const state = { selection: { kind: "thread", id: "fork" }, shell: shell(first, from) };
  const seen = {
    statuses: [] as string[],
    menus: [] as PickRequest[],
    merged: [] as string[][],
    refusal: null as string | null,
    offline: false,
  };
  const feature = createMergeBackFeature({
    client: {
      mergeThreadBack: async (...asked: string[]) => {
        seen.merged.push(asked);
        if (seen.refusal) throw new Error(seen.refusal);
      },
    },
    offline: () => seen.offline,
    store: {
      getState: () => state,
      select: (next: typeof state.selection) => {
        state.selection = next;
      },
    },
    status: (text: string) => seen.statuses.push(text),
    attempt: () => (text: string) => seen.statuses.push(text),
    track: (promise: Promise<unknown>) => promise,
    menu: (request: PickRequest) => void seen.menus.push(request),
  } as unknown as FeatureKit);
  return {
    seen,
    state,
    feature,
    ask: () => feature.dispatch("thread.mergeBack", { key: "fork" }),
    answer: (choice: string) => seen.menus.at(-1)!.onChoose(choice),
    change: (one: object, two: object | null = source()) => {
      state.shell = shell(one, two);
    },
    settle: () => new Promise<void>((resolve) => setImmediate(resolve)),
  };
}

it("merges the run it asked about into the thread it named, and opens that", async () => {
  const { seen, state, ask, answer, settle } = setup();
  ask();
  expect(seen.menus[0]!.title).toBe("merge “Try Stripe” back into “Plan billing”");
  answer("keep");
  expect(seen.merged).toEqual([]);
  ask();
  answer("merge");
  await settle();
  expect(seen.merged).toEqual([["fork", "plan", "run-2"]]);
  expect(state.selection.id).toBe("plan");
  expect(seen.statuses.at(-1)).toBe("Merged back into “Plan billing”: its next message has it.");
});

it("stays where the user went meanwhile", async () => {
  const { state, ask, answer, settle } = setup();
  ask();
  answer("merge");
  state.selection = { kind: "thread", id: "other" };
  await settle();
  expect(state.selection.id).toBe("other");
});

it("says the MC's reason without control characters, until the next try", async () => {
  const { seen, state, ask, answer, settle } = setup();
  seen.refusal = "Thread plan must be\u001b[2J idle.";
  ask();
  answer("merge");
  await settle();
  expect(seen.statuses.at(-1)).toMatch(/^Failed to merge back: Thread plan must be.* idle\.$/);
  expect(seen.statuses.at(-1)).not.toContain("\u001b");
  expect(state.selection.id).toBe("fork");
  seen.refusal = null;
  ask();
  answer("merge");
  expect(seen.statuses.at(-1)).toBe("Merging “Try Stripe” back into “Plan billing”…");
});

it("merges nothing when the fork went on, or lost its source, while it asked", () => {
  const { seen, ask, answer, change } = setup();
  ask();
  change(fork({ latestTurn: { turnId: "run-3", state: "completed" } }));
  answer("merge");
  expect(seen.statuses.at(-1)).toBe("“Try Stripe” went on to another turn; nothing was merged.");
  change(fork());
  ask();
  change(fork(), null);
  answer("merge");
  expect(seen.statuses.at(-1)).toBe(
    "Nothing was merged. The thread it was forked from is not listed any more.",
  );
  change(fork());
  ask();
  change(fork({ session: { activeTurnId: "run-3" } }));
  answer("merge");
  expect(seen.statuses.at(-1)).toMatch(/^Nothing was merged\. Complete a run/);
  expect(seen.merged).toEqual([]);
});

it("says why there is nothing to merge", () => {
  const running = setup(fork({ latestTurn: { turnId: "run-2", state: "interrupted" } }));
  running.ask();
  expect(running.seen.statuses).toEqual(["Complete a run in this fork before merging it back."]);
  // The source has the same name and id wherever it is; it is on the other machine.
  const apart = setup(fork(), source({ projectId: "p-laptop" }));
  apart.ask();
  expect(apart.seen.statuses[0]).toMatch(/^Move this fork to the machine/);
  const offline = setup();
  offline.seen.offline = true;
  offline.ask();
  expect(offline.seen.statuses).toEqual(["Not merged back: the environment is offline."]);
  for (const { seen } of [running, apart, offline]) expect(seen.menus).toEqual([]);
});

it("is offered for a fork only, not for a subagent or a side chat", () => {
  expect(setup().feature.commands!().map(({ id }) => id)).toEqual(["merge-back"]);
  for (const lineage of [
    { relationshipToParent: "subagent", parentThreadId: "plan" },
    { relationshipToParent: "fork", parentThreadId: "plan", sideChat: true },
    { relationshipToParent: null, parentThreadId: null },
  ])
    expect(forkSource({ lineage } as never)).toBeNull();
});
