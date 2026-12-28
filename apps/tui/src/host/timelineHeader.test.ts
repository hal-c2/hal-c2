import { describe, expect, it } from "bun:test";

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
      headerState(detail(status), { approvalCount: 0, goalStatus: "blocked" }).word;
    expect(["ready", "interrupted", "running"].map(word)).toEqual([
      "Blocked",
      "Blocked",
      "Working",
    ]);
  });

  it("colours a usage limit apart from a failure", () => {
    const color = (extras: Partial<Detail>) =>
      headerState(detail("error", extras), { approvalCount: 0 }).color;
    expect([color({}), color({ usageLimited: true })]).toEqual(["red", "yellow"]);
  });
});
