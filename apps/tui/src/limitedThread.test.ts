import { describe, expect, it } from "bun:test";

import { limitedRun } from "./limitedThread.ts";

const limited = {
  lastErrorClass: "usage_limit",
  latestTurn: { turnId: "run-1", state: "error" },
  session: { status: "error" },
  hasPendingApprovals: false,
  hasPendingUserInput: false,
};
const run = (change: Record<string, unknown> = {}) =>
  limitedRun({ ...limited, ...change } as never);

describe("limitedRun", () => {
  it("is the run a usage limit ended", () => {
    expect(run()).toBe("run-1");
    expect(run({ session: null })).toBe("run-1");
    expect(run({ settledOverride: "active" })).toBe("run-1");
  });

  it("is none while the thread works, waits on the user, is put away, or stopped otherwise", () => {
    for (const change of [
      { lastErrorClass: "auth" },
      { lastErrorClass: undefined },
      { latestTurn: null },
      { latestTurn: { turnId: "run-1", state: "interrupted" } },
      { latestTurn: { turnId: "run-2", state: "running" } },
      { session: { status: "running" } },
      { session: { status: "starting" } },
      { settledOverride: "settled" },
      { archivedAt: "2026-09-23T10:00:00.000Z" },
      { hasPendingApprovals: true },
      { hasPendingUserInput: true },
    ])
      expect([change, run(change)]).toEqual([change, null]);
    expect(limitedRun(undefined)).toBeNull();
  });
});
