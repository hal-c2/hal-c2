import { describe, expect, it } from "bun:test";

import type { TuiSubagent } from "../orchestrationV2Adapter.ts";
import type { Store } from "../store.ts";
import { createAgentsPanel } from "./agentsPanel.ts";
import type { PickRequest } from "./composerState.ts";

const at = (second: number) => new Date(Date.UTC(2026, 6, 14, 1, 0, second)).toISOString();

const subagent = (patch: Partial<TuiSubagent> = {}): TuiSubagent => ({
  id: "docs",
  childThreadId: null,
  title: "Review docs",
  prompt: "Review the docs",
  driver: "claudeAgent",
  model: "claude-opus-5-5",
  status: "running",
  progress: null,
  result: null,
  startedAt: at(0),
  completedAt: null,
  updatedAt: at(0),
  stop: { kind: "task", runId: "run-1" },
  ...patch,
});

/** The panel on a thread with one subagent, which `change` updates as the MC would. */
const panelWith = (agent: TuiSubagent) => {
  let detail = { id: "thread-1", subagents: [agent] };
  const seen = { status: "", stopped: [] as string[][], questions: [] as PickRequest[] };
  const panel = createAgentsPanel({
    store: {
      getState: () => ({ detail, shell: null }),
      setStatus: (status: string) => {
        seen.status = status;
      },
    } as unknown as Store,
    state: { set: () => {} } as never,
    panel: () => ({ open: true, focused: true }),
    size: () => ({ width: 40, height: 20 }),
    nowMs: () => Date.parse(at(30)),
    menu: (spec) => void seen.questions.push(spec),
    openThread: () => {},
    interrupt: async () => {},
    stopWithoutRun: async () => {},
    stopSubagent: async (...asked) => void seen.stopped.push(asked),
    accountName: () => null,
    mayOperate: async () => true,
    interruptibleRun: async () => null,
    track: () => {},
  });
  return {
    seen,
    ask: () => panel.dispatch("agents.stop", { index: 0 }),
    change: (...agents: TuiSubagent[]) => {
      detail = { ...detail, subagents: agents };
    },
    confirm: () => seen.questions.at(-1)!.onChoose("stop"),
  };
};

describe("stopping a provider's subagent", () => {
  it("stops the work asked about", async () => {
    const { seen, ask, change, confirm } = panelWith(subagent());
    ask();
    // What it does now is news of the same work.
    change(subagent({ progress: "Reading", updatedAt: at(9) }));
    await confirm();
    expect(seen.stopped).toEqual([["thread-1", "run-1", "docs"]]);
  });

  it("leaves one alone that was resumed while the question was open", async () => {
    const { seen, ask, change, confirm } = panelWith(subagent({ resumedAt: at(3) }));
    ask();
    change(subagent({ resumedAt: at(20) }));
    await confirm();
    expect(seen.stopped).toEqual([]);
    expect(seen.status).toBe("Review docs was resumed; press c again to stop it.");

    ask();
    await confirm();
    expect(seen.stopped).toEqual([["thread-1", "run-1", "docs"]]);
  });

  it("stops nothing once it ended", async () => {
    const { seen, ask, change, confirm } = panelWith(subagent());
    ask();
    change(subagent({ status: "completed", completedAt: at(20) }));
    await confirm();
    expect(seen.stopped).toEqual([]);
    expect(seen.status).toBe("Review docs already ended; nothing was stopped.");
  });
});
