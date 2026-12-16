import { describe, expect, it } from "bun:test";

import { createIssueTrackerFeature } from "./issueTracker.ts";
import type { FeatureKit } from "./kit.ts";

type Menu = {
  title: string;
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
