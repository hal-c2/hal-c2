import { describe, expect, it } from "bun:test";

import type { OrchestrationThread } from "@hal-c2/contracts";

import { THEME } from "../theme.ts";
import { buildTimelineState, EMPTY_TIMELINE_VIEW } from "./timelineState.ts";

/** The rows of a thread whose one turn changed `files`, as its checkpoint lists them. */
const linesOf = (checkpoint: object, closed = new Set<string>()) => {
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
    view: { ...EMPTY_TIMELINE_VIEW, collapsedDirs: new Map([[1, closed]]) },
    openTurns: new Set(["turn-1"]),
    paneWidth: 80,
    nowMs: Date.parse("2026-12-21T10:01:00.000Z"),
    palette: THEME,
    emptyHint: "",
  }).items.flatMap((entry) => entry.lines);
};

const textOf = (row: ReturnType<typeof linesOf>[number]) =>
  row.text.chunks.map((part) => part.text).join("");

/** The same rows as they read. */
const rowsOf = (checkpoint: object, closed?: Set<string>) =>
  linesOf(checkpoint, closed).map(textOf);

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
    expect(listed).toBe(40);
  });

  it("say nothing of the full diff when the MC sent them all", () => {
    for (const checkpoint of [
      { files: files(3) },
      { files: files(3), filesTotal: { count: 3, additions: 3, deletions: 0 } },
    ]) {
      expect(rowsOf(checkpoint).join("\n")).not.toContain("full diff");
    }
  });

  it("say one more file is in the full diff", () => {
    const rows = rowsOf({
      files: files(3),
      filesTotal: { count: 4, additions: 4, deletions: 0 },
    });
    expect(rows.at(-1)!.trim()).toBe("1 more file in the full diff");
  });

  it("end with a line that opens the full diff", () => {
    const last = linesOf({
      files: files(3),
      filesTotal: { count: 53, additions: 53, deletions: 0 },
    }).at(-1)!;
    expect(textOf(last).trim()).toBe("50 more files in the full diff");
    expect(last.action).toBe("diff.open");
    expect(last.payload).toEqual({ turnCount: 1 });
  });

  it("keep the rows folded away apart from the files only the full diff has", () => {
    const rows = rowsOf({
      files: files(200),
      filesTotal: { count: 250, additions: 250, deletions: 0 },
    });
    expect(rows.slice(-2).map((row) => row.trim())).toEqual([
      "+160 more",
      "50 more files in the full diff",
    ]);
  });

  it("count as folded away only files, those of a closed folder included", () => {
    const inFolder = (folder: string, count: number) =>
      files(count).map((file) => ({ ...file, path: `${folder}/${file.path}` }));
    // 39 files of "a" and its own row fill the list; then "b/" and its 5 files.
    const rows = rowsOf({ files: [...inFolder("a", 39), ...inFolder("b", 5)] });
    expect(rows.at(-1)!.trim()).toBe("+5 more");
    const closed = rowsOf({ files: [...inFolder("a", 39), ...inFolder("b", 5)] }, new Set(["b"]));
    expect(closed.at(-1)!.trim()).toBe("+5 more");
  });
});
