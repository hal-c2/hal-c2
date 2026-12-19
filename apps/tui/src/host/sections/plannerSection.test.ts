import { describe, expect, test } from "bun:test";

import type { SectionHost } from "../settingsSections.ts";
import { plannerSection } from "./planner.ts";

// A host whose `run` call and `runs` topic the test delivers in either order.
function harness() {
  const selected: string[] = [];
  let topic: ((value: unknown) => void) | null = null;
  let reply: ((value: unknown) => void) | null = null;
  const host = {
    client: {
      subscribePluginTopic: (_id: string, name: string, on: (value: unknown) => void) => {
        if (name === "runs") topic = on;
        else
          on({
            views: [{ id: "v", name: "V", layout: "list" }],
            items: [],
            actions: [{ id: "go", label: "Go", scope: "plan" }],
          });
        return () => {};
      },
      mcCall: (_method: string, input: { method: string }) =>
        input.method === "run"
          ? new Promise((resolve) => (reply = resolve))
          : Promise.resolve(undefined),
    },
    refresh: () => {},
    select: (id: string) => selected.push(id),
    status: () => {},
    track: <T>(promise: T) => promise,
  } as unknown as SectionHost;
  const section = plannerSection(host);
  section.open?.({});
  return {
    section,
    selected,
    reply: (value: unknown) => reply?.(value),
    topic: (value: unknown) => topic?.(value),
  };
}

const proposed = {
  id: "r1",
  label: "Go",
  status: "proposed",
  itemIds: [],
  changes: [{ op: "remove", itemId: "x" }],
};

describe("starting an action", () => {
  test("the run page survives a reply that beats the runs topic", async () => {
    const h = harness();
    const actions = h.section
      .page()
      .items.find((item) => item.kind === "row" && item.id === "actions");
    if (actions?.kind === "row") actions.run?.();
    const row = h.section
      .page()
      .items.find((item) => item.kind === "row" && item.id === "action:go");
    if (row?.kind !== "row") throw new Error("no action row");
    row.run?.();
    h.reply({ run: { id: "r1" } });
    await Promise.resolve();
    await Promise.resolve();
    // Not published yet: the page waits instead of falling back to the plan.
    expect(h.section.page().title).toBe("Run");
    h.topic({ runs: [proposed] });
    expect(h.section.page().title).toBe("Run · Go");
    // A proposal has an apply row, so that is what it selects.
    expect(h.selected.at(-1)).toBe("apply");
  });

  test("a run with nothing to apply selects discard", async () => {
    const h = harness();
    const actions = h.section
      .page()
      .items.find((item) => item.kind === "row" && item.id === "actions");
    if (actions?.kind === "row") actions.run?.();
    h.topic({ runs: [{ ...proposed, status: "queued", changes: [] }] });
    const row = h.section
      .page()
      .items.find((item) => item.kind === "row" && item.id === "action:go");
    if (row?.kind !== "row") throw new Error("no action row");
    row.run?.();
    h.reply({ run: { id: "r1" } });
    await Promise.resolve();
    await Promise.resolve();
    expect(h.selected.at(-1)).toBe("discard");
  });
});
