import { describe, expect, it } from "bun:test";

import type { TuiThreadShell } from "../orchestrationV2Adapter.ts";
import { resolveThreadStatus } from "../theme.ts";
import { headerState } from "./timelineState.ts";

type Detail = Parameters<typeof headerState>[0];
const detail = (status: string | null, extras: Partial<Detail> = {}) =>
  ({ session: status === null ? null : { status }, ...extras }) as Detail;

describe("headerState", () => {
  it.each([
    [detail("running"), "Working"],
    [detail("starting"), "Starting"],
    [detail("starting", { startingAs: "preparing" }), "Setting up"],
    [detail("starting", { startingAs: "queued" }), "Queued"],
    [detail("error"), "Failed"],
    [detail("error", { usageLimited: true }), "Limited"],
    [detail("interrupted"), "Stopped"],
    [detail("ready"), "Idle"],
    [detail(null), "Idle"],
  ])("words the session %o", (given, word) => {
    expect(headerState(given, { approvalCount: 0 }).word).toBe(word);
  });

  it("says what the thread waits on over what the session does, an approval first", () => {
    const all = { approvalCount: 1, questionCount: 1, waitingOnBackground: true };
    const word = (waits: typeof all) => headerState(detail("running"), waits).word;
    expect(word(all)).toBe("Needs approval");
    expect(word({ ...all, approvalCount: 0 })).toBe("Needs answer");
    expect(word({ ...all, approvalCount: 0, questionCount: 0 })).toBe("Waiting");
  });

  it("says why the goal of a thread at rest stopped, and nothing of it while a turn runs", () => {
    const word = (status: string) =>
      headerState(detail(status), {
        approvalCount: 0,
        row: { goalStatus: "blocked", latestTurn: null },
      }).word;
    expect(["ready", "interrupted", "running"].map(word)).toEqual([
      "Blocked",
      "Blocked",
      "Working",
    ]);
  });

  it.each([
    ["a failure the user saw", "error", "10:06", {}, "Blocked"],
    ["a failure nobody saw", "error", "10:04", {}, "Failed"],
    ["a failure where the MC keeps no visits", "error", undefined, {}, "Failed"],
    ["a usage limit the user saw", "error", "10:06", { usageLimited: true }, "Limited"],
    ["a stop the user saw", "interrupted", "10:06", {}, "Blocked"],
    ["a stop nobody saw", "interrupted", "10:04", {}, "Stopped"],
  ] as const)("reads as the thread's row does after %s", (_, status, visited, extras, word) => {
    const at = (time: string) => `2026-12-28T${time}:00.000Z`;
    const row = {
      goalStatus: "blocked",
      latestTurn: { completedAt: at("10:05") } as TuiThreadShell["latestTurn"],
      ...(visited ? { lastVisitedAt: at(visited) } : {}),
    } as const;
    const listed = resolveThreadStatus({
      ...row,
      session: { status },
      ...("usageLimited" in extras ? { lastErrorClass: "usage_limit" as const } : {}),
    });
    const header = headerState(detail(status, extras), { approvalCount: 0, row });
    expect([listed.label, header.word]).toEqual([word, word]);
    expect(header.color).toBe(listed.color);
  });

  it("keeps saying a run failed once the user saw it, where the row has no word", () => {
    const row = {
      latestTurn: { completedAt: "2026-12-28T10:05:00.000Z" } as TuiThreadShell["latestTurn"],
      lastVisitedAt: "2026-12-28T10:06:00.000Z",
    };
    expect(headerState(detail("error"), { approvalCount: 0, row })).toEqual({
      word: "Failed",
      color: "red",
    });
  });

  it("colours a usage limit apart from a failure", () => {
    const color = (extras: Partial<Detail>) =>
      headerState(detail("error", extras), { approvalCount: 0 }).color;
    expect([color({}), color({ usageLimited: true })]).toEqual(["red", "yellow"]);
  });
});
