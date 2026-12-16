import { describe, expect, it } from "bun:test";

import { createIssueTrackerFeature, proposalLines } from "./issueTracker.ts";
import type { FeatureKit } from "./kit.ts";

type Menu = {
  title: string;
  index?: number;
  options: Array<{ label: string; value: string }>;
  onChoose: (value: string) => void;
};

/** A kit whose MC answers `plugins.call`, and whose plugins list the test publishes. */
function setup(tracker: unknown = {}) {
  const calls: Array<{ method: string; input: unknown }> = [];
  const menus: Menu[] = [];
  const statuses: Array<{ text: string; kind: string | undefined }> = [];
  const pending: Array<Promise<unknown>> = [];
  let publish: (plugins: unknown[]) => void = () => {};
  let changed = 0;
  let failWith: Error | null = null;
  const kit = {
    client: {
      mcCall: async (_rpc: string, payload: { method: string; input: unknown }) => {
        calls.push({ method: payload.method, input: payload.input });
        if (failWith) throw failWith;
        return payload.method === "tracker" ? tracker : {};
      },
      subscribePlugins: (onPlugins: (plugins: unknown[]) => void) => {
        publish = onPlugins;
        return () => {};
      },
    },
    menu: (spec: Menu) => menus.push(spec),
    textWidth: () => 40,
    status: (text: string, kind?: string) => statuses.push({ text, kind }),
    track: <T>(promise: Promise<T>) => (pending.push(promise), promise),
    commandsChanged: () => changed++,
  } as unknown as FeatureKit;
  const feature = createIssueTrackerFeature(kit);
  return {
    feature,
    calls,
    menus,
    statuses,
    settled: () => Promise.allSettled(pending),
    publish: (plugins: unknown[]) => publish(plugins),
    changed: () => changed,
    fail: (error: Error) => (failWith = error),
  };
}

const tracker = (status = "running", enabled = true) => ({
  id: "issue-tracker",
  enabled,
  status,
});
const ids = (world: ReturnType<typeof setup>) =>
  (world.feature.commands?.() ?? []).map((command) => command.id);

describe("the Issue queue command follows the plugin", () => {
  it("is absent until the MC runs the plugin", () => {
    const world = setup();
    expect(ids(world)).toEqual([]);
    world.publish([{ id: "code-review", enabled: true, status: "running" }]);
    expect(ids(world)).toEqual([]);
  });

  it("appears when the plugin joins and goes when it stops or is turned off", () => {
    const world = setup();
    world.publish([tracker()]);
    expect(ids(world)).toEqual(["issues.queue"]);
    expect(world.changed()).toBe(1);
    world.publish([tracker("failed")]);
    expect(ids(world)).toEqual([]);
    world.publish([tracker("running")]);
    world.publish([tracker("disabled", false)]);
    expect(ids(world)).toEqual([]);
    world.publish([]);
    expect(world.changed()).toBe(4);
  });
});

describe("what the queue's menus send", () => {
  const snapshot = {
    issues: [{ repository: "acme/api", number: 7, title: "Crash on an empty cart" }],
    runs: [
      { id: "run-1", status: "proposed", action: "followUp", repository: "acme/api", number: 7 },
    ],
  };
  const open = async (world: ReturnType<typeof setup>, label: string) => {
    world.feature.dispatch("issues.queue", undefined);
    await world.settled();
    const queue = world.menus.at(-1)!;
    queue.onChoose(queue.options.find((option) => option.label.includes(label))!.value);
    return world.menus.at(-1)!;
  };

  it.each([
    ["followUp", "Asked for a follow-up on acme/api#7; its proposal appears in the queue."],
    ["summarise", "Asked for a summary on acme/api#7; its proposal appears in the queue."],
  ])("%s asks the plugin about the issue by repository and number", async (method, text) => {
    const world = setup(snapshot);
    const issue = await open(world, "acme/api#7 Crash");
    issue.onChoose(method);
    await world.settled();
    const sent = world.calls.at(-1)!;
    expect(sent.method).toBe(method);
    expect(sent.input).toEqual({ repository: "acme/api", number: 7 });
    expect(Number.isInteger((sent.input as { number: unknown }).number)).toBe(true);
    expect(world.statuses.at(-1)).toEqual({ text, kind: "info" });
  });

  it("says so when the plugin refuses", async () => {
    const world = setup(snapshot);
    const issue = await open(world, "acme/api#7 Crash");
    world.fail(new Error("no gh"));
    issue.onChoose("followUp");
    await world.settled();
    expect(world.statuses.at(-1)).toEqual({ text: "Could not ask: no gh", kind: "error" });
  });

  it("a queue that could not read every repository says so beside the rows it has", async () => {
    const world = setup({ ...snapshot, problem: "acme/web could not be read: no gh" });
    world.feature.dispatch("issues.queue", undefined);
    await world.settled();
    expect(world.statuses).toEqual([{ text: "acme/web could not be read: no gh", kind: "error" }]);
    expect(world.menus.at(-1)!.options.map((option) => option.label)).toEqual([
      "Proposal: Follow up on acme/api#7",
      "acme/api#7 Crash on an empty cart",
    ]);
  });

  it("an empty queue says it is empty, or why", async () => {
    const empty = setup({});
    empty.feature.dispatch("issues.queue", undefined);
    await empty.settled();
    expect(empty.statuses).toEqual([{ text: "The issue queue is empty.", kind: "info" }]);
    const failed = setup({ problem: "acme/api could not be read: no gh" });
    failed.feature.dispatch("issues.queue", undefined);
    await failed.settled();
    expect(failed.statuses).toEqual([{ text: "acme/api could not be read: no gh", kind: "error" }]);
    expect(failed.menus).toEqual([]);
  });

  it("the proposal shows what Apply sends before Apply, and reading it sends nothing", async () => {
    const world = setup({
      runs: [
        {
          ...snapshot.runs[0],
          summary: "Short",
          report: {
            summary: "The reporter did not say which cart crashes.",
            items: [
              {
                repository: "acme/api",
                number: 7,
                priority: "high",
                labels: ["needs-info"],
                comment: "Which cart crashes? Paste the items in it.",
              },
            ],
          },
        },
      ],
    });
    const proposal = await open(world, "Proposal");
    expect(proposal.options.map((option) => option.label)).toEqual([
      "The reporter did not say which cart",
      "crashes.",
      "acme/api#7 · priority: high · labels:",
      "needs-info",
      "  Comment: Which cart crashes? Paste the",
      "  items in it.",
      "Apply",
      "Dismiss",
    ]);
    const calls = world.calls.length;
    proposal.onChoose("read:3");
    await world.settled();
    expect(world.calls.length).toBe(calls);
    expect(world.menus.at(-1)!.index).toBe(3);
    expect(world.menus.at(-1)!.options).toEqual(proposal.options);
  });

  it("Dismiss discards the run by id and Apply applies it", async () => {
    const world = setup(snapshot);
    const proposal = await open(world, "Proposal");
    proposal.onChoose("discard");
    await world.settled();
    expect(world.calls.at(-1)).toEqual({ method: "discard", input: { runId: "run-1" } });
    expect(world.statuses.at(-1)).toEqual({ text: "Proposal dismissed.", kind: "success" });
    proposal.onChoose("apply");
    await world.settled();
    expect(world.calls.at(-1)).toEqual({ method: "apply", input: { runId: "run-1" } });
    expect(world.statuses.at(-1)?.text).toBe("Applied: Follow up on acme/api#7.");
  });
});

describe("proposalLines", () => {
  it("falls back to the run's summary and leaves out what an item does not set", () => {
    expect(
      proposalLines(
        {
          id: "r",
          status: "proposed",
          action: "prioritise",
          summary: "Ranked",
          report: { items: [{ repository: "acme/api", number: 9 }] },
        },
        40,
      ),
    ).toEqual(["Ranked", "acme/api#9"]);
  });
});
