import { describe, expect, it } from "bun:test";

import type { OrchestrationThread } from "@hal-c2/contracts";

import { THEME } from "../theme.ts";
import type { TuiThreadExtras } from "../orchestrationV2Adapter.ts";
import { buildTimelineState, EMPTY_TIMELINE_VIEW } from "./timelineState.ts";

/** The row under a stopped turn, on a client whose "cursor" cannot go on by itself. */
function stoppedRow(extras: TuiThreadExtras) {
  const { stopped } = buildTimelineState({
    detail: {
      id: "thread-1",
      messages: [],
      checkpoints: [],
      proposedPlans: [],
      latestTurn: { turnId: "run-1", state: "interrupted" },
      activities: [],
      ...extras,
    } as unknown as OrchestrationThread,
    hasOlderTurns: false,
    loadingOlderTurns: false,
    approvalCount: 0,
    view: EMPTY_TIMELINE_VIEW,
    openTurns: new Set(),
    paneWidth: 80,
    nowMs: Date.parse("2026-12-27T10:01:00.000Z"),
    palette: THEME,
    emptyHint: "",
    cannotResume: (instanceId) => instanceId === "cursor",
  });
  return {
    text: stopped?.text.chunks.map((chunk) => chunk.text).join(""),
    offersResume: stopped?.hint !== "",
  };
}

describe("the row under a stopped turn", () => {
  it("offers Resume where the provider can go on", () => {
    expect(stoppedRow({ resumableRunId: "run-1", resumableTakenBy: "claude" })).toEqual({
      text: "■ Stopped  Resume continues the turn.",
      offersResume: true,
    });
  });

  it("asks for a message where the provider took the request and cannot go on", () => {
    expect(stoppedRow({ resumableRunId: "run-1", resumableTakenBy: "cursor" })).toEqual({
      text: "■ Stopped  Send a message to continue.",
      offersResume: false,
    });
  });

  it("offers Resume while no provider had taken the request: the MC sends it again", () => {
    expect(stoppedRow({ resumableRunId: "run-1" }).offersResume).toBe(true);
  });
});
