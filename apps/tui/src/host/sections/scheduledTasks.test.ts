import { describe, expect, it } from "bun:test";

import { localDateTime, parseLocalDateTime } from "./scheduledTasks.ts";

describe("one-time run dates", () => {
  it("round-trips a date and time through the editor's text", () => {
    const at = parseLocalDateTime("2099-06-01 09:30");
    expect(at).not.toBeNull();
    expect(localDateTime(at!)).toBe("2099-06-01 09:30");
  });

  it("writes and reads years under 1000 as four digits, not the 1900s", () => {
    for (const text of ["0042-03-04 05:06", "0999-12-31 23:59"]) {
      const at = parseLocalDateTime(text);
      expect(at).not.toBeNull();
      expect(at!.getFullYear()).toBe(Number(text.slice(0, 4)));
      expect(localDateTime(at!)).toBe(text);
    }
  });

  it("refuses an impossible day", () => {
    expect(parseLocalDateTime("2026-02-30 09:00")).toBeNull();
  });

  it("refuses a time the clock skips, in a host zone that has such a night", () => {
    // Each place in 2026 where this zone's clocks go forward, the wall time half an
    // hour after the last one before the jump never happened. Run under a zone with
    // daylight saving (TZ=Europe/Berlin) to see it refused; UTC has none.
    for (let ms = Date.UTC(2026, 0, 1); ms < Date.UTC(2027, 0, 1); ms += 30 * 60_000) {
      const before = new Date(ms);
      const after = new Date(ms + 30 * 60_000);
      if (after.getTimezoneOffset() >= before.getTimezoneOffset()) continue;
      const wall = new Date(
        Date.UTC(
          before.getFullYear(),
          before.getMonth(),
          before.getDate(),
          before.getHours(),
          before.getMinutes() + 30,
        ),
      );
      const text = wall.toISOString().slice(0, 16).replace("T", " ");
      expect(parseLocalDateTime(text)).toBeNull();
    }
  });
});
