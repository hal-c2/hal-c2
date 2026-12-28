import { describe, expect, it } from "bun:test";

import type { OrchestrationThread } from "@hal-c2/contracts";

import type { TuiThreadExtras } from "../orchestrationV2Adapter.ts";
import { THEME } from "../theme.ts";
import {
  buildTimelineState,
  EMPTY_TIMELINE_VIEW,
  REST_OF_TURN_KEY,
  type TimelineInput,
  type TimelineState,
} from "./timelineState.ts";

const NOW_MS = Date.parse("2026-12-28T10:00:00.000Z");

/** The background rows under a turn that has ended, each with the action drawn beside it. */
const leftRunning = (...input: Parameters<typeof idleTimeline>) =>
  backgroundRows(idleTimeline(...input));

function idleTimeline(
  tasks: NonNullable<TuiThreadExtras["pendingBackgroundTasks"]>,
  subagents: ReadonlyArray<Record<string, unknown>> = [],
  over: Partial<TimelineInput> = {},
) {
  return buildTimelineState({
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
    nowMs: NOW_MS,
    palette: THEME,
    emptyHint: "",
    ...over,
  });
}

function backgroundRows({ items }: TimelineState) {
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

  describe("whose launch is loaded", () => {
    const monitor = (secondsAgo: number) => ({
      taskId: "tail",
      taskType: "monitor",
      description: "Watch the log",
      launchId: "call-1",
      startedAt: new Date(NOW_MS - secondsAgo * 1000).toISOString(),
      command: "tail -f log/dev.log",
    });

    it("says how long it has run and opens into its command and the way to the launch", () => {
      expect(leftRunning([monitor(42)])[1]?.[0]).toBe("  monitor · Watch the log · 42s ▸ details");
      const open = {
        view: { ...EMPTY_TIMELINE_VIEW, expandedGroups: new Set(["background:tail"]) },
      };
      expect(leftRunning([monitor(42)], [], open).map(([text]) => text)).toEqual([
        "◌ Background work · 1 running",
        "  monitor · Watch the log · 42s ▾ hide details",
        "    tail -f log/dev.log",
        "    ↑ Go to where it was started",
      ]);
    });

    it("is drawn again when a clock changes: each second for a minute, then each minute", () => {
      const refresh = (...tasks: ReadonlyArray<object>) =>
        idleTimeline(tasks as Parameters<typeof idleTimeline>[0]).backgroundRefreshInMs;
      expect(refresh(monitor(42.25))).toBe(750);
      expect(refresh(monitor(90))).toBe(30_000);
      expect(refresh(monitor(90), monitor(3_595))).toBe(5_000);
      expect(refresh({ taskId: "tail", taskType: "monitor" })).toBe(0);
    });
  });

  it("offers the way to a launch that may be in an older turn", () => {
    const task = [{ taskId: "tail", taskType: "monitor", description: "Watch the log" }];
    expect(leftRunning(task, [], { hasOlderTurns: true })[1]?.[0]).toBe(
      "  monitor · Watch the log ▸ details",
    );
  });

  it("says a lone pull request watch as it is, and counts one among other work", () => {
    const watch = {
      taskId: "1",
      taskType: "pull_request_watch",
      description: "Watching pull request #42",
      awaited: true,
    } as const;
    const build = {
      taskId: "2",
      taskType: "local_bash",
      description: "Build",
      awaited: true,
    } as const;
    expect(leftRunning([watch])[0]?.[0]).toBe("Watching pull request #42");
    expect(leftRunning([watch, build])[0]?.[0]).toBe(
      "◌ Waiting on 2 background tasks · Watching pull request #42, Build",
    );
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

describe("a turn that is loaded in part", () => {
  /** A running turn's timeline, with the row that stands for what is not loaded. */
  const drawn = (paging: Partial<Parameters<typeof buildTimelineState>[0]>) => {
    const state = buildTimelineState({
      detail: {
        id: "thread-1",
        messages: [],
        checkpoints: [],
        proposedPlans: [],
        activities: [
          {
            id: "a451",
            tone: "tool",
            kind: "tool.completed",
            summary: "Ran command",
            payload: { itemType: "command_execution", detail: "ls" },
            turnId: "run-1",
            createdAt: "2026-12-28T09:59:00.000Z",
          },
        ],
        latestTurn: { turnId: "run-1", state: "running", startedAt: "2026-12-28T09:00:00.000Z" },
        session: { status: "running" },
      } as unknown as OrchestrationThread,
      hasOlderTurns: true,
      loadingOlderTurns: false,
      partialTurn: { turnId: "run-1", missing: 450, startedAt: "2026-12-28T09:00:00.000Z" },
      approvalCount: 0,
      view: EMPTY_TIMELINE_VIEW,
      paneWidth: 80,
      nowMs: NOW_MS,
      palette: THEME,
      emptyHint: "",
      ...paging,
    });
    const rest = state.items
      .filter((item) => item.key === REST_OF_TURN_KEY)
      .flatMap((item) => item.lines)
      .map((line) => [line.text.chunks.map((chunk) => chunk.text).join(""), line.action]);
    return { rest, canLoadEarlier: state.canLoadEarlier };
  };

  it("offers the rest of it, and does not load it to fill the view", () => {
    expect(drawn({})).toEqual({
      rest: [["▴ Load 450 earlier items of this turn", "timeline.turn.load"]],
      canLoadEarlier: false,
    });
    expect(drawn({ partialTurn: null })).toEqual({ rest: [], canLoadEarlier: true });
  });

  it("says that the rest is loading, and that it could not be loaded", () => {
    expect(drawn({ loadingOlderTurns: true }).rest[0]?.[0]).toBe(
      "▴ Loading 450 earlier items of this turn…",
    );
    expect(drawn({ olderTurnsError: "The connection was lost." }).rest).toEqual([
      ["▴ Could not load 450 earlier items of this turn · Retry", "timeline.turn.load"],
    ]);
  });
});
