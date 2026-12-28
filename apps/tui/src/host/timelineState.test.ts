import { describe, expect, it } from "bun:test";

import type { OrchestrationThread } from "@hal-c2/contracts";

import type { TuiThreadExtras } from "../orchestrationV2Adapter.ts";
import { THEME } from "../theme.ts";
import { buildTimelineState, EMPTY_TIMELINE_VIEW } from "./timelineState.ts";

/** The background rows under a turn that has ended, each with the action drawn beside it. */
function leftRunning(tasks: NonNullable<TuiThreadExtras["pendingBackgroundTasks"]>) {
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
});
