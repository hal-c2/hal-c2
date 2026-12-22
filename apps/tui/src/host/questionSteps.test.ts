import { describe, expect, it } from "bun:test";

import type { OrchestrationThread } from "@hal-c2/contracts";

import { fakeClient, thread } from "../../features/support/fakeClient.ts";
import { latestTurn, questionRequest } from "../../features/support/threadWorld.ts";
import { createHost } from "./host.ts";

const twoQuestions = (): OrchestrationThread =>
  ({
    ...thread(),
    session: { status: "running" },
    latestTurn: latestTurn("turn-1", 0),
    activities: [
      questionRequest(
        "req-1",
        [
          { id: "q1", question: "Which database?", options: ["Postgres", "SQLite"] },
          { id: "q2", question: "Which cache?", options: ["Redis", "None"] },
        ],
        1,
      ),
    ],
  }) as unknown as OrchestrationThread;

describe("stepping between questions", () => {
  it("Shift+Tab goes back to the earlier question with its answer still picked", () => {
    const fake = fakeClient({ detail: twoQuestions() });
    const host = createHost({
      client: fake.client,
      size: { columns: 140, rows: 40 },
      log: () => {},
      now: () => "2026-07-14T00:00:00.000Z",
    });
    fake.connect();
    const get = (key: string) => host.state.get(key) as any;

    expect(get("userInput").question).toBe("Which database?");
    host.dispatch("userInput.move", { delta: 1 });
    host.dispatch("userInput.submit");
    expect(get("userInput").question).toBe("Which cache?");
    host.dispatch("userInput.skip", { delta: -1 });
    expect(get("userInput").question).toBe("Which database?");
    expect(get("userInput").options.filter((option: any) => option.selected)).toEqual([
      expect.objectContaining({ label: "SQLite" }),
    ]);
    // Back at the first question, Shift+Tab goes no further.
    host.dispatch("userInput.skip", { delta: -1 });
    expect(get("userInput").question).toBe("Which database?");
  });
});

describe("a text edit", () => {
  it("sends an emptied editor back as an empty answer", async () => {
    const fake = fakeClient({
      detail: {
        ...thread(),
        session: { status: "running" },
        latestTurn: latestTurn("turn-1", 0),
        activities: [
          questionRequest(
            "req-1",
            [{ id: "edit-1", question: "Edit it", options: [], initialAnswer: "old text" }],
            1,
          ),
        ],
      } as unknown as OrchestrationThread,
    });
    const host = createHost({
      client: fake.client,
      size: { columns: 140, rows: 40 },
      log: () => {},
      now: () => "2026-07-14T00:00:00.000Z",
    });
    fake.connect();

    host.dispatch("userInput.answer.set", { text: "" });
    host.dispatch("userInput.submit");
    await Promise.resolve();
    await Promise.resolve();
    const sent = fake.calls.filter((call) => call.method === "respondUserInput");
    expect(sent.map((call) => [...call.args])).toEqual([["t1", "req-1", { "edit-1": "" }]]);
  });
});
