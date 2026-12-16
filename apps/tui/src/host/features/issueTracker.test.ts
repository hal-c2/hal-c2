import { describe, expect, it } from "bun:test";

import { createIssueTrackerFeature, proposalLines } from "./issueTracker.ts";
import type { FeatureKit } from "./kit.ts";

type Menu = {
  title: string;
  index?: number;
  options: Array<{ label: string; value: string }>;
  onChoose: (value: string) => void;
};

/**
 * A kit whose MC answers `plugins.call` (`tracker` with the snapshot, the rest from
 * `answers`), and whose plugins list and `tracker` topic the test publishes.
 */
function setup(tracker: unknown = {}, answers: Record<string, unknown> = {}) {
  const calls: Array<{ method: string; input: unknown }> = [];
  const menus: Menu[] = [];
  const statuses: Array<{ text: string; kind: string | undefined }> = [];
  const pending: Array<Promise<unknown>> = [];
  let publish: (plugins: unknown[]) => void = () => {};
  const topic = new Set<(value: unknown) => void>();
  let topicValue: unknown = null;
  let changed = 0;
  let failWith: Error | null = null;
  const kit = {
    client: {
      mcCall: async (_rpc: string, payload: { method: string; input: unknown }) => {
        calls.push({ method: payload.method, input: payload.input });
        if (failWith) throw failWith;
        return payload.method === "tracker" ? tracker : (answers[payload.method] ?? {});
      },
      subscribePlugins: (onPlugins: (plugins: unknown[]) => void) => {
        publish = onPlugins;
        return () => {};
      },
      // Like the MC: the topic's last value at once, then each new one.
      subscribePluginTopic: (id: string, name: string, onValue: (value: unknown) => void) => {
        expect([id, name]).toEqual(["issue-tracker", "tracker"]);
        topic.add(onValue);
        onValue(topicValue);
        return () => topic.delete(onValue);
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
    publishTracker: (value: unknown) => {
      topicValue = value;
      for (const watcher of topic) watcher(value);
    },
    watching: () => topic.size,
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
    ["followUp", "Asked for a follow-up on acme/api#7; the queue shows how it goes."],
    ["summarise", "Asked for a summary on acme/api#7; the queue shows how it goes."],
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
      "Waiting for you: Follow up on acme/api#7",
      "acme/api#7 Crash on an empty cart",
    ]);
  });

  it("lists every run with how it stands, and offers on each only what it still takes", async () => {
    const world = setup({
      runs: [
        { id: "r-run", status: "running", action: "summarise", repository: "acme/api", number: 7 },
        {
          id: "r-fail",
          status: "failed",
          action: "followUp",
          repository: "acme/api",
          number: 7,
          error: "The agent finished without reporting.",
        },
        {
          id: "r-done",
          status: "done",
          action: "followUp",
          repository: "acme/api",
          number: 8,
          summary: "Ready to work on.",
        },
        { id: "r-ok", status: "applied", action: "prioritise", repository: "acme/api" },
      ],
    });
    world.feature.dispatch("issues.queue", undefined);
    await world.settled();
    const queue = world.menus.at(-1)!;
    expect(
      queue.options.map((option) => [
        option.label,
        (option as { description?: string }).description,
      ]),
    ).toEqual([
      ["Running: Summarise acme/api#7", undefined],
      ["Failed: Follow up on acme/api#7", "The agent finished without reporting."],
      ["Nothing to apply: Follow up on acme/api#8", "Ready to work on."],
      ["Applied: Prioritise acme/api", undefined],
    ]);
    const choose = (label: string) =>
      queue.onChoose(queue.options.find((option) => option.label === label)!.value);
    // A run with nothing to read and nothing to do says how it stands.
    choose("Running: Summarise acme/api#7");
    expect(world.statuses.at(-1)).toEqual({ text: "Running: Summarise acme/api#7.", kind: "info" });
    choose("Failed: Follow up on acme/api#7");
    expect(world.menus.at(-1)!.options.map((option) => option.label)).toEqual([
      "The agent finished without reporting.",
    ]);
    // As on the Issues page, a run with nothing to apply can still be dismissed.
    choose("Nothing to apply: Follow up on acme/api#8");
    expect(world.menus.at(-1)!.options.map((option) => option.label)).toEqual([
      "Ready to work on.",
      "Dismiss",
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
    const proposal = await open(world, "Waiting for you");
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
    const world = setup(snapshot, { apply: { ...snapshot.runs[0], status: "applied" } });
    const proposal = await open(world, "Waiting for you");
    proposal.onChoose("discard");
    await world.settled();
    expect(world.calls.at(-1)).toEqual({ method: "discard", input: { runId: "run-1" } });
    expect(world.statuses.at(-1)).toEqual({ text: "Proposal dismissed.", kind: "success" });
    proposal.onChoose("apply");
    await world.settled();
    expect(world.calls.at(-1)).toEqual({ method: "apply", input: { runId: "run-1" } });
    expect(world.statuses.at(-1)?.text).toBe("Applied: Follow up on acme/api#7.");
    expect(world.watching()).toBe(0);
  });

  // A caller whose stale claim another took over still gets the run back, mid-apply.
  const takenOver = { ...snapshot.runs[0], status: "applying" };

  it.each([
    [{ status: "applied" }, { text: "Applied: Follow up on acme/api#7.", kind: "success" }],
    [
      { status: "proposed", error: "Part of the proposal did not reach GitHub: #7: gone" },
      {
        text: "Could not apply: Part of the proposal did not reach GitHub: #7: gone",
        kind: "error",
      },
    ],
  ])(
    "an Apply another caller took over says how it ends once the run is published %#",
    async (ended, told) => {
      const world = setup(snapshot, { apply: takenOver });
      world.publishTracker({ runs: [takenOver] });
      const proposal = await open(world, "Waiting for you");
      proposal.onChoose("apply");
      await world.settled();
      expect(world.statuses.at(-1)).toEqual({
        text: "Applying: Follow up on acme/api#7…",
        kind: "info",
      });
      expect(world.watching()).toBe(1);
      world.publishTracker({ runs: [{ ...takenOver, ...ended }] });
      expect(world.statuses.at(-1)).toEqual(told);
      expect(world.watching()).toBe(0);
    },
  );

  it("an Apply whose successor already failed says so at once", async () => {
    const world = setup(snapshot, {
      apply: { ...takenOver, status: "proposed", error: "GitHub said no" },
    });
    const proposal = await open(world, "Waiting for you");
    proposal.onChoose("apply");
    await world.settled();
    expect(world.statuses.at(-1)).toEqual({
      text: "Could not apply: GitHub said no",
      kind: "error",
    });
    expect(world.watching()).toBe(0);
  });

  it("stops following an Apply when the feature goes", async () => {
    const world = setup(snapshot, { apply: takenOver });
    const proposal = await open(world, "Waiting for you");
    proposal.onChoose("apply");
    await world.settled();
    expect(world.watching()).toBe(1);
    world.feature.dispose?.();
    expect(world.watching()).toBe(0);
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

  it("wraps wide characters by the cells they take, not by how many there are", () => {
    // Forty CJK characters with no space between them are eighty cells.
    const summary =
      "这个问题的报告者没有说明是哪一个购物车崩溃了请补充购物车里的商品清单以及复现步骤";
    const lines = proposalLines(
      {
        id: "r",
        status: "proposed",
        action: "followUp",
        report: {
          summary,
          items: [{ repository: "acme/api", number: 7, comment: "購物車里有和商品👩‍👩‍👧‍👦購物" }],
        },
      },
      20,
    );
    for (const line of lines) expect(Bun.stringWidth(line)).toBeLessThanOrEqual(20);
    expect(lines.slice(0, 4)).toEqual([
      "这个问题的报告者没有",
      "说明是哪一个购物车崩",
      "溃了请补充购物车里的",
      "商品清单以及复现步骤",
    ]);
    // An emoji of several code points at the cut stays whole.
    expect(lines.slice(4)).toEqual(["acme/api#7", "  Comment:", "  購物車里有和商品👩‍👩‍👧‍👦", "  購物"]);
  });
});
