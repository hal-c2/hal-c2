import { describe, expect, test } from "bun:test";
import { createPropertyMap } from "opentui-qml";

import { createComposer } from "./host/composerState.ts";
import {
  compactingLabel,
  latestPromptNotice,
  ranOnInstance,
  selectionChanges,
} from "./timelineMarks.ts";
import type { WorkLogEntry } from "./worklog.ts";

const START = Date.parse("2026-12-28T10:00:00.000Z");

describe("a compaction under way", () => {
  const entry = (item: object) =>
    ({ id: "c", createdAt: new Date(START).toISOString(), item }) as unknown as WorkLogEntry;
  const running = { type: "compaction", status: "running", startedAt: {} };

  test("says how long it has run, a second at a time", () => {
    expect(compactingLabel(entry(running), START + 12_900)).toBe("Compacting for 12s");
    expect(compactingLabel(entry(running), START + 72_000)).toBe("Compacting for 1m 12s");
    expect(compactingLabel(entry(running), START)).toBe("Compacting for 0s");
  });

  test("never counts below nothing when the MC's clock is ahead", () => {
    expect(compactingLabel(entry(running), START - 5_000)).toBe("Compacting for 0s");
  });

  test("names no time when its start is not known", () => {
    expect(compactingLabel(entry({ ...running, startedAt: null }), START)).toBe("Compacting…");
  });

  test("leaves a finished one and every other row their own words", () => {
    expect(compactingLabel(entry({ ...running, status: "completed" }), START)).toBeNull();
    expect(compactingLabel(entry({ ...running, type: "handoff" }), START)).toBeNull();
    expect(compactingLabel({ ...entry(running), item: undefined } as never, START)).toBeNull();
  });
});

test("a change belongs to its message, and an older MC names none", () => {
  const items = [
    { type: "user_message", messageId: "m1" },
    { type: "user_message", messageId: "m2", selectionChange: "High → Low" },
    { type: "reasoning" },
  ];
  expect([...selectionChanges(items as never)]).toEqual([["m2", "High → Low"]]);
});

describe("the provider a thread last ran on", () => {
  const run = (ordinal: number, providerInstanceId: string, status = "completed") => ({
    ordinal,
    providerInstanceId,
    status,
  });

  test("is its latest run's, in whatever order they come", () => {
    expect(ranOnInstance([run(2, "claude"), run(1, "codex")] as never)).toBe("claude");
    expect(ranOnInstance([run(1, "codex"), run(2, "claude", "starting")] as never)).toBe("claude");
    expect(ranOnInstance([])).toBeNull();
  });

  test("is not one a queued or rewound run names", () => {
    const later = [run(2, "claude", "queued"), run(3, "claude", "rolled_back")];
    expect(ranOnInstance([run(1, "codex"), ...later] as never)).toBe("codex");
    expect(ranOnInstance(later as never)).toBeNull();
  });
});

test("the latest notice with a prompt is the one the keyboard opens", () => {
  const notice = (id: string, prompt?: string) => ({
    id,
    payload: { turnItem: { type: "notification", ...(prompt && { prompt }) } },
  });
  expect(latestPromptNotice([notice("a", "Go on"), notice("b", "Go on"), notice("c")])).toBe("b");
  expect(latestPromptNotice([notice("c"), { id: "d", payload: null }])).toBeNull();
});

describe("a handoff that comes with the next message", () => {
  const composer = async (claude: object) => {
    const made = createComposer({
      client: {
        listModels: async () => [],
        getServerConfig: async () => ({
          settings: {},
          providers: [
            { instanceId: "codex", driver: "codex", enabled: true, models: [] },
            { instanceId: "claude", driver: "claudeAgent", models: [], ...claude },
          ],
        }),
      } as never,
      store: {
        getState: () => ({ shell: null, selection: null, detail: null }),
        subscribe: () => () => {},
      } as never,
      state: createPropertyMap(),
      mode: () => "compose" as never,
      setMode: () => {},
      chatWidth: () => 80,
      env: {},
      homeDir: "/home/test",
      runEditor: async () => {},
      readLocalImage: async () => new Uint8Array(),
    });
    await made.idle();
    return (ranOn?: string) =>
      made.handsOff({
        id: "t1",
        modelSelection: { instanceId: "claude", model: "opus" },
        ...(ranOn && { ranOnInstance: ranOn }),
      } as never);
  };

  test("is one from the account it last ran on to another", async () => {
    const handsOff = await composer({ enabled: true });
    expect(handsOff("codex")).toBe(true);
    expect(handsOff("claude")).toBe(false);
    // Nothing has run, or an older MC does not say.
    expect(handsOff()).toBe(false);
  });

  test("is none to an account the next message cannot use", async () => {
    expect((await composer({ enabled: false }))("codex")).toBe(false);
    expect((await composer({ enabled: true, status: "error" }))("codex")).toBe(false);
  });
});
