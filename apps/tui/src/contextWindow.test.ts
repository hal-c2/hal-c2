import { describe, expect, it } from "bun:test";

import type { OrchestrationThreadActivity } from "@hal-c2/contracts";
import {
  deriveContextWindow,
  formatContextWindow,
  formatTokens,
  meterBar,
} from "./contextWindow.ts";

const ctxActivity = (
  usedTokens: number,
  maxTokens: number | null,
  createdAt: string,
): OrchestrationThreadActivity =>
  ({
    id: createdAt,
    tone: "info",
    kind: "context-window.updated",
    summary: "ctx",
    payload: { usedTokens, maxTokens },
    turnId: null,
    createdAt,
  }) as OrchestrationThreadActivity;

describe("deriveContextWindow", () => {
  it("Given context-window activities, then it uses the most recent and computes the percentage", () => {
    const snapshot = deriveContextWindow([
      ctxActivity(50_000, 200_000, "2026-06-19T00:00:00.000Z"),
      ctxActivity(144_000, 200_000, "2026-06-19T00:00:05.000Z"),
    ]);
    expect(snapshot).toEqual({
      usedTokens: 144_000,
      maxTokens: 200_000,
      remainingTokens: 56_000,
      usedPercentage: 72,
      autoCompactThreshold: null,
      totals: null,
    });
  });

  it("Given a compaction threshold in the payload, then the snapshot carries it", () => {
    const activity = ctxActivity(1000, 1_000_000, "2026-06-19T00:00:00.000Z");
    (activity.payload as Record<string, unknown>).autoCompactThreshold = 617_000;
    expect(deriveContextWindow([activity])?.autoCompactThreshold).toBe(617_000);
  });

  it("Given a threshold at or past the window's end, then the snapshot drops it", () => {
    const at = (threshold: number, maxTokens: number | null) => {
      const activity = ctxActivity(1000, maxTokens, "2026-06-19T00:00:00.000Z");
      (activity.payload as Record<string, unknown>).autoCompactThreshold = threshold;
      return deriveContextWindow([activity])?.autoCompactThreshold;
    };
    expect(at(200_000, 200_000)).toBeNull();
    expect(at(250_000, 200_000)).toBeNull();
    expect(at(250_000, null)).toBe(250_000);
  });

  it("Given no max, then the percentage and remaining are null", () => {
    const snapshot = deriveContextWindow([ctxActivity(1234, null, "2026-06-19T00:00:00.000Z")]);
    expect(snapshot?.usedPercentage).toBeNull();
    expect(snapshot?.remainingTokens).toBeNull();
  });

  it("Given no context-window activities, then it returns null", () => {
    expect(
      deriveContextWindow([{ kind: "tool.updated" } as OrchestrationThreadActivity]),
    ).toBeNull();
  });
});

describe("formatting", () => {
  it("formats token counts compactly", () => {
    expect(formatTokens(940)).toBe("940");
    expect(formatTokens(8_500)).toBe("8.5k");
    expect(formatTokens(999_499)).toBe("999k");
    expect(formatTokens(999_500)).toBe("1m");
    expect(formatTokens(144_000)).toBe("144k");
    expect(formatTokens(1_200_000)).toBe("1.2m");
  });

  it("shows a run's token totals beside the fill, as separate numbers", () => {
    const [activity] = [
      {
        ...ctxActivity(9150, 200_000, "2026-06-19T00:00:00.000Z"),
        payload: {
          usedTokens: 9150,
          maxTokens: 200_000,
          inputTokens: 1200,
          cachedInputTokens: 7900,
          outputTokens: 340,
        },
      } as OrchestrationThreadActivity,
    ];
    const text = formatContextWindow(deriveContextWindow([activity!])!);
    expect(text).toContain("5% · 9.2k/200k");
    expect(text).toContain("in 1.2k · cached 7.9k · out 340");
  });

  it("renders a proportional bar", () => {
    expect(meterBar(50, 10)).toBe("▓▓▓▓▓░░░░░");
    expect(meterBar(null, 4)).toBe("░░░░");
  });

  it("formats the full meter and falls back when the max is unknown", () => {
    expect(
      formatContextWindow({
        usedTokens: 144_000,
        maxTokens: 200_000,
        remainingTokens: 56_000,
        usedPercentage: 72,
        autoCompactThreshold: null,
        totals: null,
      }),
    ).toContain("72% · 144k/200k");
    expect(
      formatContextWindow({
        usedTokens: 1234,
        maxTokens: null,
        remainingTokens: null,
        usedPercentage: null,
        autoCompactThreshold: null,
        totals: null,
      }),
    ).toBe("1.2k used");
    expect(
      formatContextWindow({
        usedTokens: 144_000,
        maxTokens: 1_000_000,
        remainingTokens: 856_000,
        usedPercentage: 14.4,
        autoCompactThreshold: 617_000,
        totals: null,
      }),
    ).toEndWith("14% · 144k/1m · compacts ~617k");
  });
});
