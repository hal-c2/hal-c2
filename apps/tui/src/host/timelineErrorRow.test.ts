import { describe, expect, it } from "bun:test";

import type { OrchestrationThread } from "@hal-c2/contracts";

import { THEME } from "../theme.ts";
import { buildTimelineState, EMPTY_TIMELINE_VIEW, tailLines } from "./timelineState.ts";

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

  it("shows 40 rows then says the rest is cut, however long the detail is", () => {
    const lines = Array.from({ length: 100 }, (_, i) => `line ${i}`);
    const rows = rowsOf(lines.join("\n"), 50);
    const at = rows.findIndex((row) => row.includes("line 0"));
    expect(rows.slice(at, at + 40).map((row) => row.trim())).toEqual(lines.slice(0, 40));
    expect(rows[at + 40]?.trim()).toBe("… more lines");
    expect(rows.length).toBe(at + 41);
  });

  it("keeps a detail of exactly 40 rows whole", () => {
    const lines = Array.from({ length: 40 }, (_, i) => `line ${i}`);
    const text = rowsOf(lines.join("\n"), 50).join("\n");
    expect(text).toContain("line 39");
    expect(text).not.toContain("more lines");
  });

  it("caps one huge unbroken token", () => {
    const rows = rowsOf("x".repeat(2_000_000), 50);
    expect(rows.filter((row) => row.startsWith("    ")).length).toBe(41);
    expect(rows.at(-1)?.trim()).toBe("… more lines");
  });
});

it("an opened command shows at most 200 rows, however its last lines wrap", () => {
  const short = Array.from({ length: 199 }, (_, at) => `line ${at}`);
  const rows = tailLines(["first", "x".repeat(4000), ...short].join("\n"), 20);
  expect(rows).toHaveLength(201);
  expect(rows[0]).toBe("… 1 earlier lines");
  expect(rows[1]).toEndWith("…");
  expect(rows.at(-1)).toBe("line 198");
});
