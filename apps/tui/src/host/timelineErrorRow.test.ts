import { describe, expect, it } from "bun:test";

import type { OrchestrationThread } from "@hal-c2/contracts";

import { THEME } from "../theme.ts";
import { buildTimelineState, EMPTY_TIMELINE_VIEW } from "./timelineState.ts";

const ROOT_REFUSAL =
  "--dangerously-skip-permissions cannot be used with root/sudo privileges for security reasons";

/** A thread whose one turn ended in an error activity carrying `detail`. */
const failedThread = (detail: string): OrchestrationThread =>
  ({
    id: "thread-1",
    messages: [],
    checkpoints: [],
    proposedPlans: [],
    latestTurn: { turnId: "turn-1", state: "error" },
    activities: [
      {
        id: "a1",
        tone: "error",
        kind: "runtime.error",
        summary: "Claude failed",
        payload: { detail },
        turnId: "turn-1",
        createdAt: "2026-12-21T10:00:00.000Z",
      },
    ],
  }) as unknown as OrchestrationThread;

const rowsOf = (detail: string, paneWidth: number) => {
  const state = buildTimelineState({
    detail: failedThread(detail),
    hasOlderTurns: false,
    loadingOlderTurns: false,
    approvalCount: 0,
    view: EMPTY_TIMELINE_VIEW,
    openTurns: new Set(["turn-1"]),
    paneWidth,
    nowMs: Date.parse("2026-12-21T10:01:00.000Z"),
    palette: THEME,
    emptyHint: "",
  });
  return state.items
    .flatMap((entry) => entry.lines)
    .map((row) => row.text.chunks.map((part) => part.text).join(""));
};

describe("an error row's detail", () => {
  it("is wrapped whole below the row when it does not fit beside it", () => {
    const rows = rowsOf(ROOT_REFUSAL, 50);
    const text = rows.join("\n");
    expect(text).not.toContain("…");
    const detailRows = rows.filter((row) => row.startsWith("    "));
    expect(detailRows.length).toBeGreaterThan(1);
    expect(detailRows.map((row) => row.trim()).join(" ")).toBe(ROOT_REFUSAL);
    for (const row of rows) expect(Bun.stringWidth(row)).toBeLessThanOrEqual(46);
  });

  it("stays on the row's one line when it fits", () => {
    const rows = rowsOf("exit 1", 80);
    expect(rows.some((row) => row.includes("exit 1"))).toBe(true);
    expect(rows.filter((row) => row.startsWith("    "))).toEqual([]);
  });
});
