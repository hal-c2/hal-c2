import { describe, expect, it } from "bun:test";

import { workspacePreparationFailed } from "./workspacePreparation.ts";

const thread = (state: string, title: string | null, runId = "run-1") =>
  ({
    latestTurn: { turnId: "run-1", state },
    activities: [{ turnId: runId, payload: { turnItem: { type: "error", title } } }],
  }) as never;

describe("workspacePreparationFailed", () => {
  it("is true for the latest run's preparation error", () => {
    expect(workspacePreparationFailed(thread("error", "Workspace preparation failed"))).toBe(true);
  });
  it("is false once the run went on, for another failure, or another run's", () => {
    expect(workspacePreparationFailed(thread("running", "Workspace preparation failed"))).toBe(
      false,
    );
    expect(workspacePreparationFailed(thread("error", "Turn failed to start"))).toBe(false);
    expect(
      workspacePreparationFailed(thread("error", "Workspace preparation failed", "run-0")),
    ).toBe(false);
    expect(workspacePreparationFailed(null)).toBe(false);
  });
});
