import { describe, expect, it } from "bun:test";

import type {
  OrchestrationCheckpointSummary,
  OrchestrationMessage,
  OrchestrationThread,
  OrchestrationThreadActivity,
} from "@hal-c2/contracts";
import {
  changedFilesByMessage,
  deriveTimelineEntries,
  formatDiffCount,
  formatDuration,
  formatWorkingTimer,
  isWorking,
  MAX_VISIBLE_WORK_LOG_ENTRIES,
  revertableCheckpoints,
  workingElapsedSeconds,
  workingStartedAt,
} from "./timeline.ts";

const message = (
  id: string,
  role: string,
  createdAt: string,
  opts: { turnId?: string | null; text?: string; updatedAt?: string; streaming?: boolean } = {},
): OrchestrationMessage =>
  ({
    id,
    role,
    text: opts.text ?? "hi",
    createdAt,
    updatedAt: opts.updatedAt ?? createdAt,
    turnId: opts.turnId ?? null,
    streaming: opts.streaming ?? false,
  }) as unknown as OrchestrationMessage;

const toolActivity = (
  id: string,
  createdAt: string,
  turnId: string | null = null,
): OrchestrationThreadActivity =>
  ({
    id,
    tone: "tool",
    kind: "tool.completed",
    summary: "Ran command",
    payload: { itemType: "command_execution", detail: "ls" },
    turnId,
    sequence: Number(id.replace(/\D/g, "")) || 0,
    createdAt,
  }) as OrchestrationThreadActivity;

const latestTurn = (over: Record<string, unknown>): OrchestrationThread["latestTurn"] =>
  over as unknown as OrchestrationThread["latestTurn"];

describe("deriveTimelineEntries", () => {
  it("puts a handoff right above its message, or where it came when it has none", () => {
    const handoff = (id: string, second: number, turnItem: Record<string, unknown> = {}) => ({
      ...toolActivity(id, `2026-06-19T00:00:0${second}.000Z`, "t2"),
      payload: { itemType: "dynamic_tool_call", turnItem: { type: "handoff", ...turnItem } },
    });
    const order = (activities: OrchestrationThreadActivity[]) =>
      deriveTimelineEntries(
        [
          message("u1", "user", "2026-06-19T00:00:00.000Z", { turnId: "t1" }),
          message("u2", "user", "2026-06-19T00:00:03.000Z", { turnId: "t2" }),
          message("a2", "assistant", "2026-06-19T00:00:09.000Z", { turnId: "t2" }),
        ],
        activities,
      ).map((row) => row.id);
    const at = (rows: string[], id: string) => rows.findIndex((row) => row.includes(id));

    const placed = order([handoff("h9", 4, { aboveMessageId: "u2" })]);
    expect(at(placed, "h9")).toBe(at(placed, "u2") - 1);
    for (const turnItem of [{}, { aboveMessageId: "not-loaded" }]) {
      const inTime = order([handoff("h9", 4, turnItem)]);
      expect(at(inTime, "h9")).toBeGreaterThan(at(inTime, "u2"));
      expect(at(inTime, "h9")).toBeLessThan(at(inTime, "a2"));
    }
  });

  describe("Given a settled turn that ran a subagent and compacted its context", () => {
    const itemActivity = (id: string, second: number, turnItem: Record<string, unknown>) => ({
      ...toolActivity(id, `2026-06-19T00:00:0${second}.000Z`, "t1"),
      payload: { itemType: "dynamic_tool_call", title: String(turnItem.label), turnItem },
    });
    const rows = (subagentStatus: string) =>
      deriveTimelineEntries(
        [
          message("u1", "user", "2026-06-19T00:00:00.000Z", { turnId: "t1" }),
          message("a1", "assistant", "2026-06-19T00:00:09.000Z", { turnId: "t1" }),
        ],
        [
          toolActivity("w1", "2026-06-19T00:00:01.000Z", "t1"),
          itemActivity("w2", 2, { type: "compaction", label: "Compacted" }),
          toolActivity("w3", "2026-06-19T00:00:03.000Z", "t1"),
          itemActivity("w4", 4, { type: "subagent", label: "Reader", status: subagentStatus }),
        ] as OrchestrationThreadActivity[],
        latestTurn({
          turnId: "t1",
          state: "completed",
          startedAt: "2026-06-19T00:00:00.000Z",
          completedAt: "2026-06-19T00:00:09.000Z",
        }),
      );
    const fold = (status: string) => {
      const row = rows(status).find((entry) => entry.kind === "turn-fold");
      return row?.kind === "turn-fold" ? row : null;
    };

    it("then the compaction stands alone among the calls, and the folded turn says it", () => {
      expect(
        fold("completed")?.hiddenRows.map((row) =>
          row.kind === "work" ? row.groupedEntries.map((entry) => entry.id) : row.kind,
        ),
      ).toEqual([["w1"], ["w2"], ["w3", "w4"]]);
      expect(fold("completed")?.compacted).toBeTruthy();
    });

    it("then a subagent still at work stays outside the fold until it ends", () => {
      const outside = (status: string) =>
        rows(status).some(
          (row) => row.kind === "work" && row.groupedEntries.some((entry) => entry.id === "w4"),
        );
      expect(["pending", "running", "waiting"].map(outside)).toEqual([true, true, true]);
      expect(["completed", "failed", "cancelled"].map(outside)).toEqual([false, false, false]);
    });
  });

  it("Given messages and tool activities, then they interleave in chronological order", () => {
    const rows = deriveTimelineEntries(
      [
        message("m1", "user", "2026-06-19T00:00:00.000Z"),
        message("m2", "assistant", "2026-06-19T00:00:02.000Z"),
      ],
      [toolActivity("a1", "2026-06-19T00:00:01.000Z")],
    );
    expect(rows.map((r) => r.kind)).toEqual(["message", "work", "message"]);
    expect(rows.map((r) => r.id)).toEqual(["m1", "a1", "m2"]);
  });

  it("Given a message and a tool at the same instant, then the message sorts first", () => {
    const rows = deriveTimelineEntries(
      [message("m1", "user", "2026-06-19T00:00:00.000Z")],
      [toolActivity("a1", "2026-06-19T00:00:00.000Z")],
    );
    expect(rows.map((r) => r.kind)).toEqual(["message", "work"]);
  });

  it("Given a message that waited in the queue, then it stands where it went out", () => {
    const queued = {
      ...message("queued", "user", "2026-06-19T00:00:01.000Z"),
      wentOutAt: "2026-06-19T00:00:05.000Z",
    };
    const rows = deriveTimelineEntries(
      [
        message("m1", "user", "2026-06-19T00:00:00.000Z"),
        queued,
        message("steer", "user", "2026-06-19T00:00:03.000Z"),
      ],
      [
        toolActivity("a1", "2026-06-19T00:00:04.000Z"),
        toolActivity("a2", "2026-06-19T00:00:06.000Z"),
      ],
    );
    expect(rows.map((r) => r.id)).toEqual(["m1", "steer", "a1", "queued", "a2"]);
  });

  it("Given consecutive tool activities, then they group into one work row", () => {
    const rows = deriveTimelineEntries(
      [
        message("m1", "user", "2026-06-19T00:00:00.000Z"),
        message("m2", "assistant", "2026-06-19T00:00:09.000Z"),
      ],
      [
        toolActivity("a1", "2026-06-19T00:00:01.000Z"),
        toolActivity("a2", "2026-06-19T00:00:02.000Z"),
        toolActivity("a3", "2026-06-19T00:00:03.000Z"),
      ],
    );
    expect(rows.map((r) => r.kind)).toEqual(["message", "work", "message"]);
    const work = rows.find((r) => r.kind === "work");
    expect(work).toBeDefined();
    if (work?.kind !== "work") throw new Error("expected work row");
    expect(work.groupedEntries.map((e) => e.id)).toEqual(["a1", "a2", "a3"]);
    // The row is keyed by its first entry, so it is stable as the group grows.
    expect(work.id).toBe("a1");
  });

  it("Given a message between tool runs, then it splits them into two work groups", () => {
    const rows = deriveTimelineEntries(
      [message("m1", "assistant", "2026-06-19T00:00:03.000Z")],
      [
        toolActivity("a1", "2026-06-19T00:00:01.000Z"),
        toolActivity("a2", "2026-06-19T00:00:02.000Z"),
        toolActivity("a3", "2026-06-19T00:00:04.000Z"),
      ],
    );
    expect(rows.map((r) => r.kind)).toEqual(["work", "message", "work"]);
  });
});

describe("turn folds", () => {
  it("folds a settled turn's work + commentary behind a 'Worked for' row, keeping the final message", () => {
    const rows = deriveTimelineEntries(
      [
        message("u1", "user", "2026-06-19T00:00:00.000Z", { turnId: "t1" }),
        message("c1", "assistant", "2026-06-19T00:00:04.000Z", { turnId: "t1", text: "thinking" }),
        message("m1", "assistant", "2026-06-19T00:00:05.000Z", {
          turnId: "t1",
          text: "done",
          updatedAt: "2026-06-19T00:00:05.000Z",
        }),
      ],
      [
        toolActivity("a1", "2026-06-19T00:00:01.000Z", "t1"),
        toolActivity("a2", "2026-06-19T00:00:03.000Z", "t1"),
      ],
    );
    expect(rows.map((r) => r.kind)).toEqual(["message", "turn-fold", "message"]);
    const fold = rows.find((r) => r.kind === "turn-fold");
    if (fold?.kind !== "turn-fold") throw new Error("expected a turn-fold row");
    expect(fold.turnId).toBe("t1");
    expect(fold.label).toBe("Worked for 5s");
    // The hidden rows: the grouped tool work, then the commentary message.
    expect(fold.hiddenRows.map((r) => r.kind)).toEqual(["work", "message"]);
    // The terminal assistant message is NOT hidden — it stays visible below.
    expect(rows.at(-1)).toMatchObject({ kind: "message", id: "m1" });
  });

  it("does not fold the latest unsettled (running) turn", () => {
    const rows = deriveTimelineEntries(
      [
        message("u1", "user", "2026-06-19T00:00:00.000Z", { turnId: "t1" }),
        message("c1", "assistant", "2026-06-19T00:00:02.000Z", { turnId: "t1" }),
      ],
      [toolActivity("a1", "2026-06-19T00:00:01.000Z", "t1")],
      latestTurn({
        turnId: "t1",
        state: "running",
        startedAt: "2026-06-19T00:00:00.000Z",
        completedAt: null,
      }),
    );
    expect(rows.some((r) => r.kind === "turn-fold")).toBe(false);
    expect(rows.map((r) => r.kind)).toEqual(["message", "work", "message"]);
  });

  it("does not fold a turn that is only a terminal message (nothing to hide)", () => {
    const rows = deriveTimelineEntries(
      [
        message("u1", "user", "2026-06-19T00:00:00.000Z", { turnId: "t1" }),
        message("m1", "assistant", "2026-06-19T00:00:01.000Z", { turnId: "t1", text: "hi" }),
      ],
      [],
    );
    expect(rows.some((r) => r.kind === "turn-fold")).toBe(false);
    expect(rows.map((r) => r.kind)).toEqual(["message", "message"]);
  });

  it("folds a settled turn that is loaded in part with what is missing and all of its time", () => {
    const partial = { turnId: "t1", missing: 450, startedAt: "2026-06-19T00:00:00.000Z" };
    const work = [toolActivity("a451", "2026-06-19T00:10:00.000Z", "t1")];
    for (const loaded of [work, []]) {
      const rows = deriveTimelineEntries(
        [
          message("u1", "user", "2026-06-19T00:00:00.000Z", { turnId: "t1" }),
          message("m1", "assistant", "2026-06-19T00:12:00.000Z", { turnId: "t1", text: "done" }),
        ],
        loaded,
        null,
        partial,
      );
      // Folded even with none of the work loaded: opening it is how the work loads.
      expect(rows.map((r) => r.kind)).toEqual(["message", "turn-fold", "message"]);
      expect(rows[1]).toMatchObject({ turnId: "t1", missing: 450, label: "Worked for 12m" });
    }
  });

  it("says where a running turn is loaded from, before the first of its loaded work", () => {
    const rows = deriveTimelineEntries(
      [
        message("u1", "user", "2026-06-19T00:00:00.000Z", { turnId: "t1" }),
        message("c1", "assistant", "2026-06-19T00:10:02.000Z", { turnId: "t1" }),
      ],
      [toolActivity("a451", "2026-06-19T00:10:00.000Z", "t1")],
      latestTurn({
        turnId: "t1",
        state: "running",
        startedAt: "2026-06-19T00:00:00.000Z",
        completedAt: null,
      }),
      { turnId: "t1", missing: 450, startedAt: "2026-06-19T00:00:00.000Z" },
    );
    expect(rows.map((r) => r.kind)).toEqual(["message", "missing", "work", "message"]);
    expect(rows[1]).toMatchObject({ id: "missing:t1", missing: 450 });
  });
});

describe("extension notices", () => {
  const notice = (
    id: string,
    createdAt: string,
    origin: string | undefined,
  ): OrchestrationThreadActivity =>
    ({
      id,
      tone: "info",
      kind: "tool.completed",
      summary: "Lint finished",
      payload: {
        itemType: "system_notice",
        turnItem: { type: "system_notice", message: "Lint finished\n3 warnings", origin },
      },
      turnId: "t1",
      sequence: Number(id.replace(/\D/g, "")) || 0,
      createdAt,
    }) as OrchestrationThreadActivity;

  const turn = (origin: string | undefined) =>
    deriveTimelineEntries(
      [
        message("u1", "user", "2026-06-19T00:00:00.000Z", { turnId: "t1" }),
        message("m1", "assistant", "2026-06-19T00:00:05.000Z", { turnId: "t1", text: "done" }),
      ],
      [
        toolActivity("a1", "2026-06-19T00:00:01.000Z", "t1"),
        notice("n2", "2026-06-19T00:00:02.000Z", origin),
        toolActivity("a3", "2026-06-19T00:00:03.000Z", "t1"),
      ],
    );

  it("keeps an extension's notice out of the work groups and in view when the turn folds", () => {
    const rows = turn("extension");
    expect(rows.map((r) => r.kind)).toEqual(["message", "turn-fold", "notice", "message"]);
    const fold = rows.find((r) => r.kind === "turn-fold");
    if (fold?.kind !== "turn-fold") throw new Error("expected a turn-fold row");
    // With the notice out, the calls either side of it are one group.
    const [work, ...rest] = fold.hiddenRows;
    if (work?.kind !== "work") throw new Error("expected a work row");
    expect(work.groupedEntries.map((e) => e.id)).toEqual(["a1", "a3"]);
    expect(rest).toEqual([]);
  });

  it("folds a progress notice into its work group", () => {
    const rows = turn(undefined);
    expect(rows.map((r) => r.kind)).toEqual(["message", "turn-fold", "message"]);
    const fold = rows.find((r) => r.kind === "turn-fold");
    if (fold?.kind !== "turn-fold") throw new Error("expected a turn-fold row");
    const [work] = fold.hiddenRows;
    if (work?.kind !== "work") throw new Error("expected a work row");
    expect(work.groupedEntries.map((e) => e.id)).toEqual(["a1", "n2", "a3"]);
  });
});

describe("an interrupted turn's fold label", () => {
  const foldLabel = (extra: Record<string, unknown>) => {
    const rows = deriveTimelineEntries(
      [
        message("u1", "user", "2026-06-19T00:00:00.000Z", { turnId: "t1" }),
        message("c1", "assistant", "2026-06-19T00:00:02.000Z", { turnId: "t1" }),
      ],
      [toolActivity("a1", "2026-06-19T00:00:01.000Z", "t1")],
      latestTurn({
        turnId: "t1",
        state: "interrupted",
        startedAt: "2026-06-19T00:00:00.000Z",
        completedAt: "2026-06-19T00:00:30.000Z",
        ...extra,
      }),
    );
    const fold = rows.find((r) => r.kind === "turn-fold");
    if (fold?.kind !== "turn-fold") throw new Error("expected a turn-fold row");
    return fold.label;
  };

  it("says the user stopped a run they stopped", () => {
    expect(foldLabel({})).toBe("You stopped after 30s");
  });

  it("names the agent that stopped a run and why, not the user", () => {
    expect(foldLabel({ stoppedBy: "agent" })).toBe("An agent stopped after 30s");
    expect(foldLabel({ stoppedBy: "agent", stopReason: "superseded" })).toBe(
      "An agent stopped after 30s: superseded",
    );
  });

  it("says the provider stopped a run nobody asked it to stop", () => {
    expect(foldLabel({ stoppedBy: "provider" })).toBe("Stopped by the provider after 30s");
    expect(foldLabel({ stoppedBy: "provider", stopReason: "Turn limit reached" })).toBe(
      "Stopped by the provider after 30s: Turn limit reached",
    );
  });

  it("names the restart that cut a run off, not the user", () => {
    expect(foldLabel({ cutOffBy: "restart" })).toBe("Server restarted");
  });

  it("names the clean shutdown that cut a run off, not the user", () => {
    expect(foldLabel({ cutOffBy: "shutdown" })).toBe("Server shut down");
  });
});

describe("formatDuration", () => {
  it("renders sub-minute and minute buckets like the web", () => {
    expect(formatDuration(5_000)).toBe("5s");
    expect(formatDuration(22_000)).toBe("22s");
    expect(formatDuration(299_000)).toBe("4m 59s");
    expect(formatDuration(59_499)).toBe("59s");
    expect(formatDuration(59_500)).toBe("1m");
    expect(formatDuration(120_000)).toBe("2m");
  });

  it("writes hours, minutes and seconds, leaving out empty steps", () => {
    expect(formatDuration(340)).toBe("340ms");
    expect(formatDuration(4_260)).toBe("4.3s");
    expect(formatDuration(62_000)).toBe("1m 2s");
    expect(formatDuration(3_605_000)).toBe("1h 5s");
    expect(formatDuration(7_260_000)).toBe("2h 1m");
  });
});

describe("work-group collapsing", () => {
  it("keeps only the most recent entries visible by default", () => {
    expect(MAX_VISIBLE_WORK_LOG_ENTRIES).toBe(1);
  });
});

describe("working indicator", () => {
  const thread = (over: Partial<OrchestrationThread>): OrchestrationThread =>
    ({ session: null, latestTurn: null, ...over }) as unknown as OrchestrationThread;

  it("Given a running session, then isWorking is true", () => {
    expect(isWorking(thread({ session: { status: "running" } as never }))).toBe(true);
  });

  it("Given a running latest turn, then isWorking is true", () => {
    expect(isWorking(thread({ latestTurn: { state: "running" } as never }))).toBe(true);
  });

  it("Given an idle session and completed turn, then isWorking is false", () => {
    expect(
      isWorking(
        thread({
          session: { status: "idle" } as never,
          latestTurn: { state: "completed" } as never,
        }),
      ),
    ).toBe(false);
  });

  it("computes whole elapsed seconds from the start time", () => {
    const started = "2026-06-19T00:00:00.000Z";
    const now = Date.parse("2026-06-19T00:00:12.500Z");
    expect(workingElapsedSeconds(started, now)).toBe(12);
  });

  it("counts from the message while the turn has not begun, then from when it began", () => {
    const requestedAt = "2026-06-19T00:00:00.000Z";
    const starting = thread({ latestTurn: { requestedAt, startedAt: null } as never });
    expect(workingStartedAt(starting)).toBe(requestedAt);
    const startedAt = "2026-06-19T00:00:04.000Z";
    const begun = thread({ latestTurn: { requestedAt, startedAt } as never });
    expect(workingStartedAt(begun)).toBe(startedAt);
  });

  it("does not count a promoted queued turn from when it was queued", () => {
    // Queued an hour before the agent got to it; the timer starts when it began.
    const begun = thread({
      latestTurn: {
        requestedAt: "2026-06-19T00:00:00.000Z",
        startedAt: "2026-06-19T01:00:00.000Z",
      } as never,
    });
    expect(workingStartedAt(begun)).toBe("2026-06-19T01:00:00.000Z");
  });

  it("writes the timer in whole seconds, then minutes", () => {
    expect(formatWorkingTimer(12)).toBe("12s");
    expect(formatWorkingTimer(62)).toBe("1m 2s");
  });

  it("returns null when there is no start time", () => {
    expect(workingElapsedSeconds(null, Date.now())).toBeNull();
  });
});

describe("changed files", () => {
  const checkpoint = (
    assistantMessageId: string | null,
    completedAt: string,
    files: Array<{ path: string; additions: number; deletions: number }>,
    checkpointTurnCount = 1,
  ): OrchestrationCheckpointSummary =>
    ({
      assistantMessageId,
      completedAt,
      checkpointTurnCount,
      files: files.map((f) => ({ ...f, kind: "file" })),
    }) as unknown as OrchestrationCheckpointSummary;

  it("reads a diff count that rounds up to the next unit in that unit", () => {
    expect(formatDiffCount(940)).toBe("940");
    expect(formatDiffCount(8_500)).toBe("8.5k");
    expect(formatDiffCount(999_499)).toBe("999k");
    expect(formatDiffCount(999_500)).toBe("1m");
    expect(formatDiffCount(999_950_000)).toBe("1b");
  });

  it("orders checkpoints newest-first for the revert picker", () => {
    const ordered = revertableCheckpoints([
      checkpoint("m1", "2026-06-19T00:00:01.000Z", []),
      checkpoint("m2", "2026-06-19T00:00:09.000Z", []),
      checkpoint("m3", "2026-06-19T00:00:05.000Z", []),
    ]);
    expect(ordered.map((c) => c.completedAt)).toEqual([
      "2026-06-19T00:00:09.000Z",
      "2026-06-19T00:00:05.000Z",
      "2026-06-19T00:00:01.000Z",
    ]);
  });

  it("leaves checkpoints with no diff turn out of the revert picker", () => {
    const ordered = revertableCheckpoints([
      checkpoint("m1", "2026-06-19T00:00:01.000Z", [], 1),
      checkpoint("m2", "2026-06-19T00:00:09.000Z", [], 0),
    ]);
    expect(ordered.map((c) => c.completedAt)).toEqual(["2026-06-19T00:00:01.000Z"]);
  });

  it("maps the latest non-empty checkpoint to its assistant message", () => {
    const map = changedFilesByMessage([
      checkpoint("m1", "2026-06-19T00:00:00.000Z", [{ path: "a", additions: 1, deletions: 0 }]),
      checkpoint("m1", "2026-06-19T00:00:05.000Z", [{ path: "b", additions: 2, deletions: 0 }]),
      checkpoint(null, "2026-06-19T00:00:06.000Z", [{ path: "c", additions: 9, deletions: 9 }]),
      checkpoint("m2", "2026-06-19T00:00:07.000Z", []),
    ]);
    expect(map.get("m1")?.files[0]?.path).toBe("b");
    expect(map.has("m2")).toBe(false);
  });
});
