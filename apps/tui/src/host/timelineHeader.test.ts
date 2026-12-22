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
    expect<string>(headerState(given, 0)).toBe(word);
  });

  it("says an approval is needed over what the session does", () => {
    expect(headerState(detail("running"), 1)).toBe("Needs approval");
  });
});
