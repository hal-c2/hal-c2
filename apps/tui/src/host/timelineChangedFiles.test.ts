import { describe, expect, it } from "bun:test";

import type { OrchestrationThread } from "@hal-c2/contracts";

import { THEME } from "../theme.ts";
import { buildTimelineState, EMPTY_TIMELINE_VIEW } from "./timelineState.ts";

/** The rows of a thread whose one turn changed `files`, as its checkpoint lists them. */
const rowsOf = (checkpoint: object) => {
  const detail = {
    id: "thread-1",
    messages: [
      {
        id: "m1",
        role: "assistant",
        text: "Vendored.",
        turnId: "turn-1",
        streaming: false,
        createdAt: "2026-12-21T10:00:00.000Z",
        updatedAt: "2026-12-21T10:00:00.000Z",
      },
    ],
    checkpoints: [
      {
        turnId: "turn-1",
        checkpointTurnCount: 1,
        checkpointRef: "refs/1",
        status: "ready",
        assistantMessageId: "m1",
        completedAt: "2026-12-21T10:00:01.000Z",
        ...checkpoint,
      },
    ],
    proposedPlans: [],
    latestTurn: { turnId: "turn-1", state: "completed" },
    activities: [],
  } as unknown as OrchestrationThread;
  return buildTimelineState({
    detail,
    hasOlderTurns: false,
    loadingOlderTurns: false,
    approvalCount: 0,
    view: EMPTY_TIMELINE_VIEW,
    openTurns: new Set(["turn-1"]),
    paneWidth: 80,
    nowMs: Date.parse("2026-12-21T10:01:00.000Z"),
    palette: THEME,
    emptyHint: "",
  })
    .items.flatMap((entry) => entry.lines)
    .map((row) => row.text.chunks.map((part) => part.text).join(""));
};

const files = (count: number) =>
  Array.from({ length: count }, (_, n) => ({
    path: `f${n}.txt`,
    kind: "added",
    additions: 1,
    deletions: 0,
  }));

describe("a turn's changed files", () => {
  it("are counted from the list when it is whole", () => {
    const text = rowsOf({ files: files(3) }).join("\n");
    expect(text).toMatch(/changed files \(3\)\s+\+3/);
    expect(text).not.toContain(" more");
  });

  it("count the ones the MC did not send", () => {
    const rows = rowsOf({
      files: files(200),
      filesTotal: { count: 15_000, additions: 14_999, deletions: 1 },
    });
    expect(rows.join("\n")).toMatch(/changed files \(15000\)\s+\+15k\s+-1/);
    const listed = rows.filter((row) => row.includes(".txt")).length;
    expect(listed).toBeGreaterThan(0);
    expect(rows.some((row) => row.trim() === `+${15_000 - listed} more`)).toBe(true);
  });
});
