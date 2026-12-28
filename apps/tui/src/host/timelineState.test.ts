import { describe, expect, it } from "bun:test";

import type { OrchestrationThread } from "@hal-c2/contracts";

import type { TuiThreadExtras } from "../orchestrationV2Adapter.ts";
import { THEME } from "../theme.ts";
import { buildTimelineState, EMPTY_TIMELINE_VIEW } from "./timelineState.ts";

/** The background rows under a turn that has ended, each with the action drawn beside it. */
function leftRunning(
  tasks: NonNullable<TuiThreadExtras["pendingBackgroundTasks"]>,
  subagents: ReadonlyArray<Record<string, unknown>> = [],
) {
  const { items } = buildTimelineState({
    detail: {
      id: "thread-1",
      messages: [],
      checkpoints: [],
      proposedPlans: [],
      activities: [],
      latestTurn: { turnId: "run-1", state: "completed" },
      session: { status: "ready" },
      pendingBackgroundTasks: tasks,
      subagents,
    } as unknown as OrchestrationThread,
    hasOlderTurns: false,
    loadingOlderTurns: false,
    approvalCount: 0,
    view: EMPTY_TIMELINE_VIEW,
    paneWidth: 80,
    nowMs: Date.parse("2026-12-28T10:00:00.000Z"),
    palette: THEME,
    emptyHint: "",
  });
  const text = (styled: { readonly chunks: ReadonlyArray<{ readonly text: string }> }) =>
    styled.chunks.map((chunk) => chunk.text).join("");
  return items
    .filter((item) => item.kind === "background")
    .flatMap((item) => item.lines)
    .map((line) => [text(line.text), line.right ? text(line.right.text) : null]);
}

describe("work a finished turn left running", () => {
  it("lists a monitor as background work, not as a command", () => {
    expect(
      leftRunning([{ taskId: "tail", taskType: "monitor", description: "Watch the log" }]),
    ).toEqual([
      ["◌ Background work · 1 running", "■ Stop"],
      ["  monitor · Watch the log", null],
    ]);
  });

  it("says which command is running, and lists the monitor beside it", () => {
    expect(
      leftRunning([
        { taskId: "tail", taskType: "monitor", description: "Watch the log" },
        { taskId: "dev", taskType: "local_bash", description: "bun run dev" },
      ]),
    ).toEqual([
      ["● Running: bun run dev", "■ Stop"],
      ["◌ Background work · 1 running", null],
      ["  monitor · Watch the log", null],
    ]);
  });

  describe("when it is subagents", () => {
    const worker = (id: string, over: Record<string, unknown>) => ({
      id,
      title: id,
      childThreadId: null,
      status: "running",
      progress: null,
      startedAt: "2026-12-28T09:58:00.000Z",
      completedAt: null,
      updatedAt: "2026-12-28T09:59:00.000Z",
      ...over,
    });
    const tasks = [
      { taskId: "1", taskType: "subagent", subagentId: "Reader" },
      { taskId: "2", taskType: "subagent", subagentId: "Writer" },
    ];
    const reader = worker("Reader", { progress: "Reading the docs" });
    const writer = worker("Writer", {
      progress: "Writing the page",
      updatedAt: "2026-12-28T09:59:30.000Z",
    });

    it("names a lone one, how long it has worked and what it is doing", () => {
      expect(leftRunning(tasks.slice(0, 1), [reader, writer])[0]?.[0]).toBe(
        "◌ Waiting on Reader · 2m · Reading the docs",
      );
    });

    it("counts several, with what the one heard from last is doing", () => {
      expect(leftRunning(tasks, [writer, reader])[0]?.[0]).toBe(
        "◌ Waiting on 2 subagents · Writer: Writing the page",
      );
    });

    it("counts them with a command the agent waits on too", () => {
      const build = {
        taskId: "3",
        taskType: "local_bash",
        description: "Build",
        awaited: true,
      } as const;
      expect(leftRunning([tasks[0]!, build], [reader, writer])[0]?.[0]).toBe(
        "◌ Waiting on 2 background tasks · subagent, Build",
      );
    });
  });
});
