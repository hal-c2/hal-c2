import { describe, expect, it } from "bun:test";

import { projectCloneProgressSummary } from "./projectClone.ts";

describe("projectCloneProgressSummary", () => {
  const receiving = { stage: "receiving", percent: 45, detail: "12.3 MiB | 5.0 MiB/s" } as const;

  it("shows the transfer rate while git reports progress", () => {
    expect(projectCloneProgressSummary({ ...receiving, stalled: false })).toBe(
      "Receiving objects · 45% · 12.3 MiB | 5.0 MiB/s",
    );
    // An MC from before `stalled` leaves it out.
    expect(projectCloneProgressSummary(receiving)).toBe(
      "Receiving objects · 45% · 12.3 MiB | 5.0 MiB/s",
    );
  });

  it("says a stalled clone is stalled in place of its old transfer rate", () => {
    expect(projectCloneProgressSummary({ ...receiving, stalled: true })).toBe(
      "Receiving objects · 45% · Stalled",
    );
    expect(
      projectCloneProgressSummary({
        stage: "connecting",
        percent: null,
        detail: null,
        stalled: true,
      }),
    ).toBe("Connecting · Stalled");
  });
});
