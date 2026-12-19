import { describe, expect, it } from "bun:test";

import { parseDays, settleOverridden, settleValue } from "./autoSettle.ts";

describe("auto-settle values", () => {
  it("keeps only whole days from 1 to 90", () => {
    expect(["0", "91", "3.5", "", "abc", "-2"].map(parseDays)).toEqual([
      null,
      null,
      null,
      null,
      null,
      null,
    ]);
    expect([" 1 ", "90", "7"].map(parseDays)).toEqual([1, 90, 7]);
  });

  it("reads a project's override over the environment, and the default when neither is stored", () => {
    const settings = {
      sidebarAutoSettleAfterDays: 5,
      projectSettingsOverrides: { api: { sidebarAutoSettleAfterDays: null } },
    };
    // null is a real override: this project never settles for inactivity.
    expect(settleValue(settings, "sidebarAutoSettleAfterDays", "api")).toBeNull();
    expect(settleValue(settings, "sidebarAutoSettleAfterDays", "web")).toBe(5);
    expect(settleOverridden(settings, "sidebarAutoSettleAfterDays", "api")).toBe(true);
    expect(settleOverridden(settings, "sidebarAutoSettleAfterDays", null)).toBe(false);
    expect(settleValue({}, "sidebarAutoSettleOnMerge", null)).toBe(true);
    expect(settleValue({}, "sidebarAutoSettleKeepPullRequests", "api")).toBe(false);
  });
});
