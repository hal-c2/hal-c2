import { describe, expect, test } from "bun:test";

import { agentLine, type SpaceAgent, threadWait } from "./spaceAgentLine.ts";

const quiet = {
  id: "t1" as Parameters<typeof threadWait>[0]["id"],
  hasPendingApprovals: false,
  hasPendingUserInput: false,
};

test("a thread the request mentions is named, on one line and without its link", () => {
  const request = "tidy this\n\n[Work](hal-c2-context://v1/thread/thread_t1)";
  const agent = { deckId: "d1", threadId: "t9", status: "running", request };
  expect(agentLine(agent as unknown as SpaceAgent, [])).toStartWith(
    "An agent is working on “tidy this “Work”” · s stops",
  );
});

describe("a request with characters that break a line", () => {
  const lineOf = (request: string) => {
    const agent = { deckId: "d1", threadId: "t9", status: "running", request };
    return agentLine(agent as unknown as SpaceAgent, []);
  };

  test("is one line, without its control characters", () => {
    const line = lineOf("first\rsecond\r\nthird\tfourth\u001b[2J\u0085fifth");
    expect(line).toStartWith("An agent is working on “first second third fourthfifth”");
  });

  test("is drawn as quickly with a long run of spaces in it", () => {
    const started = performance.now();
    for (const request of [`a${" ".repeat(40_000)}b`, `a\n${" ".repeat(40_000)}b`]) lineOf(request);
    // Seconds for each when every space was a new start: one pass takes a few milliseconds.
    expect(performance.now() - started).toBeLessThan(1000);
  });
});

describe("what a thread asks of the user", () => {
  test("nothing, while its row has no request", () => {
    expect(threadWait(quiet)).toBeNull();
  });

  test("an approval, a question, and a secret, which its row also counts as a question", () => {
    const kind = (fields: object) => threadWait({ ...quiet, ...fields })?.kind;
    expect(kind({ hasPendingApprovals: true })).toBe("approval");
    expect(kind({ hasPendingUserInput: true })).toBe("input");
    expect(kind({ hasPendingUserInput: true, hasPendingSecret: true })).toBe("secret");
  });

  test("a subagent's request is answered in the subagent's thread", () => {
    const childRequest = { threadId: "t2", kind: "approval" } as const;
    expect(threadWait({ ...quiet, hasPendingApprovals: true, childRequest })).toEqual({
      kind: "approval",
      threadId: "t2",
    });
  });
});
