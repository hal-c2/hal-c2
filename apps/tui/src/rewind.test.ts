import { describe, expect, it } from "bun:test";
import type { OrchestrationThread } from "@hal-c2/contracts";

import { promptAfter, REWIND_REFUSALS, rewindPoint, whyNoRewind, whyNoRoom } from "./rewind.ts";

const at = (seconds: number) => new Date(Date.UTC(2026, 0, 1, 0, 0, seconds)).toISOString();

const thread = (extra: Partial<OrchestrationThread> = {}) =>
  ({
    session: { status: "idle" },
    latestTurn: null,
    messages: [1, 2, 3].map((turn) => ({
      id: `u${turn}`,
      role: "user",
      text: ` Request ${turn} `,
      createdAt: at(turn * 100),
      streaming: false,
      attachments: turn === 2 ? [{ id: "i", name: "a.png", mimeType: "image/png" }] : undefined,
    })),
    checkpoints: [1, 2, 3].map((turn) => ({
      turnId: `turn-${turn}`,
      checkpointTurnCount: turn,
      checkpointRef: `ref-${turn}`,
      status: "ready",
      files: [],
      assistantMessageId: null,
      completedAt: at(turn * 100 + 50),
    })),
    ...extra,
  }) as unknown as OrchestrationThread;

describe("rewindPoint", () => {
  it("goes back to the last turn that finished before the message", () => {
    const point = rewindPoint(thread(), "u2")!;
    expect(point.turnCount).toBe(1);
    expect(point.turn).toBe(2);
    expect(point.attachments.map((entry) => entry.name)).toEqual(["a.png"]);
  });

  it("has nowhere to go before the first turn finished", () => {
    expect(rewindPoint(thread(), "u1")!.turnCount).toBeNull();
  });

  it("knows no message that is not shown", () => {
    expect(rewindPoint(thread(), "nope")).toBeNull();
  });
});

describe("refusals", () => {
  const point = rewindPoint(thread(), "u2")!;

  it("names the provider first, then a running turn", () => {
    const working = thread({ session: { status: "running" } } as never);
    expect(whyNoRewind(thread(), point, true)).toBe(REWIND_REFUSALS.provider);
    expect(whyNoRewind(working, point, false)).toBe(REWIND_REFUSALS.working);
    expect(whyNoRewind(thread(), point, false)).toBeNull();
  });

  it("refuses a first message with no checkpoint before it", () => {
    expect(whyNoRewind(thread(), rewindPoint(thread(), "u1")!, false)).toBe(
      REWIND_REFUSALS.noCheckpoint,
    );
  });

  it("waits for images being prepared, then counts the room left", () => {
    expect(whyNoRoom(point, { pending: true, attachments: 0 })).toBe(REWIND_REFUSALS.pending);
    expect(whyNoRoom(point, { pending: false, attachments: 99 })).toBeNull();
    expect(whyNoRoom(point, { pending: false, attachments: 100 })).toBe(REWIND_REFUSALS.noRoom);
  });
});

describe("promptAfter", () => {
  it("adds the prompt after a blank line, or alone when the draft is empty", () => {
    expect(promptAfter("also check tax", " fix totals ")).toBe("also check tax\n\nfix totals");
    expect(promptAfter("", "fix totals")).toBe("fix totals");
    expect(promptAfter("keep", "  ")).toBe("keep");
  });
});
