import { describe, expect, test } from "bun:test";

import { threadWait } from "./spaceAgentLine.ts";

const quiet = {
  id: "t1" as Parameters<typeof threadWait>[0]["id"],
  hasPendingApprovals: false,
  hasPendingUserInput: false,
};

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
