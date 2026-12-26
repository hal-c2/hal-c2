import { describe, expect, it } from "bun:test";

import type { OrchestrationThreadActivity } from "@hal-c2/contracts";
import { derivePendingUserInputs, type UserInputQuestion } from "./userInput.ts";

let seq = 0;
function activity(kind: string, payload: Record<string, unknown>): OrchestrationThreadActivity {
  seq += 1;
  return {
    id: `a${seq}`,
    tone: "info",
    kind,
    summary: kind,
    payload,
    turnId: null,
    sequence: seq,
    createdAt: `2026-06-19T00:00:0${seq}.000Z`,
  } as OrchestrationThreadActivity;
}

const question = (over: Partial<UserInputQuestion> = {}): UserInputQuestion => ({
  id: "q1",
  header: "Database",
  question: "Which driver?",
  options: [
    { label: "Postgres", description: "pg" },
    { label: "SQLite", description: "sqlite" },
  ],
  multiSelect: false,
  ...over,
});

const requestPayload = (requestId: string, questions: ReadonlyArray<UserInputQuestion>) => ({
  requestId,
  questions: questions.map((q) => ({ ...q, options: q.options.map((o) => ({ ...o })) })),
});

describe("derivePendingUserInputs", () => {
  it("Given a user-input.requested activity, then it parses the request and its questions", () => {
    const pending = derivePendingUserInputs([
      activity("user-input.requested", requestPayload("r1", [question()])),
    ]);
    expect(pending).toHaveLength(1);
    expect(pending[0]!.requestId).toBe("r1");
    expect(pending[0]!.questions[0]!.options.map((o) => o.label)).toEqual(["Postgres", "SQLite"]);
  });

  it("keeps the text a question starts from, whitespace and all", () => {
    const pending = derivePendingUserInputs([
      activity(
        "user-input.requested",
        requestPayload("r1", [question({ options: [], initialAnswer: "  a\n\n" })]),
      ),
    ]);
    expect(pending[0]!.questions[0]!.initialAnswer).toBe("  a\n\n");
  });

  it("keeps that a question takes only its options, and drops one with none to pick", () => {
    const pending = derivePendingUserInputs([
      activity(
        "user-input.requested",
        requestPayload("r1", [
          question({ allowCustomAnswer: false }),
          question({ id: "q2", options: [], allowCustomAnswer: false }),
          question({ id: "q3", allowCustomAnswer: true }),
        ]),
      ),
    ]);
    const kept = pending[0]!.questions;
    expect(kept.map((entry) => [entry.id, entry.allowCustomAnswer !== false])).toEqual([
      ["q1", false],
      ["q3", true],
    ]);
  });

  it("Given a later user-input.resolved, then the request is closed", () => {
    const pending = derivePendingUserInputs([
      activity("user-input.requested", requestPayload("r1", [question()])),
      activity("user-input.resolved", { requestId: "r1" }),
    ]);
    expect(pending).toHaveLength(0);
  });

  it("Given a malformed request (no questions), then it is ignored", () => {
    expect(
      derivePendingUserInputs([activity("user-input.requested", { requestId: "r1" })]),
    ).toHaveLength(0);
  });

  it("orders legacy unsequenced requests before their sequenced resolution", () => {
    const requested = activity(
      "user-input.requested",
      requestPayload("r1", [question()]),
    ) as OrchestrationThreadActivity & { sequence?: number };
    delete requested.sequence;
    const resolved = activity("user-input.resolved", { requestId: "r1" });
    expect(derivePendingUserInputs([resolved, requested])).toEqual([]);
  });
});
