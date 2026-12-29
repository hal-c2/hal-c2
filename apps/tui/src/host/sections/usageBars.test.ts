import { describe, expect, it } from "bun:test";

import { bars, usageSteps } from "./usageBars.ts";

describe("usage over time", () => {
  it("adds a week up by day, the days without usage too", () => {
    const steps = usageSteps(
      { days: 7, sinceDay: "2026-09-17" },
      [{ day: "2026-09-17" }, { day: "2026-09-19" }, { day: "2026-09-19" }, { day: "2026-09-23" }],
      [1, 2, 3, 8],
    );
    expect(steps).toEqual({ label: "By day", values: [1, 0, 5, 0, 0, 0, 8] });
  });

  it("adds 90 days up in threes, so the line fits a pane", () => {
    // June 26 is day 0; June 28 is in its three days and June 29 in the next.
    const steps = usageSteps(
      { days: 90, sinceDay: "2026-06-26" },
      [{ day: "2026-06-26" }, { day: "2026-06-28" }, { day: "2026-06-29" }, { day: "2026-09-23" }],
      [1, 2, 4, 8],
    )!;
    expect(steps.label).toBe("Every 3 days");
    expect(steps.values).toHaveLength(30);
    expect(steps.values.slice(0, 3)).toEqual([3, 4, 0]);
    expect(steps.values.at(-1)).toBe(8);
  });

  it("adds the past 24 hours up by the clock's hours, and not without them", () => {
    const window = {
      days: 1,
      sinceDay: "2026-09-22",
      sinceTime: "2026-09-22T10:20:00.000Z",
      untilTime: "2026-09-23T10:20:00.000Z",
    };
    const steps = usageSteps(
      window,
      [
        { day: "2026-09-22", hourStart: "2026-09-22T10:00:00Z" },
        { day: "2026-09-23", hourStart: "2026-09-23T10:00:00Z" },
      ],
      [2, 3],
    )!;
    // From 10 o'clock to 10 o'clock the next day, both counted: 25 hours.
    expect(steps.values).toEqual([2, ...Array.from({ length: 23 }, () => 0), 3]);
    expect(usageSteps(window, [{ day: "2026-09-22" }], [2])).toBeNull();
  });

  it("draws each step against the largest, and one without usage as a dot", () => {
    expect(bars([0, 0.01, 4, 8])).toBe("·▁▅█");
  });
});
