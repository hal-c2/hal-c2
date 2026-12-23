import { describe, expect, it } from "bun:test";

import type { OrchestrationThread } from "@hal-c2/contracts";

import { fakeClient, shell, thread } from "../../features/support/fakeClient.ts";
import { activity, latestTurn, questionRequest } from "../../features/support/threadWorld.ts";
import { createHost } from "./host.ts";
import { threadKey } from "./sidebarState.ts";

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
    host.dispatch("userInput.move", { delta: -1 });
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

describe("an answer that is not sent yet", () => {
  const idle = (id: string) => ({ ...thread(), id, title: id }) as OrchestrationThread;
  const answered = (detail: OrchestrationThread) =>
    ({
      ...detail,
      activities: [
        ...detail.activities,
        activity("act-resolved", 30, {
          tone: "info",
          kind: "user-input.resolved",
          summary: "User input resolved",
          payload: { requestId: "req-1" },
        }),
      ],
    }) as OrchestrationThread;

  function open(respondUserInput?: () => Promise<void>) {
    const detail = twoQuestions();
    const other = idle("t2");
    const fake = fakeClient({
      detail,
      shellSnapshot: shell([detail, other] as never),
      ...(respondUserInput && { respondUserInput }),
    });
    const host = createHost({
      client: fake.client,
      size: { columns: 140, rows: 40 },
      log: () => {},
      now: () => "2026-07-14T00:00:00.000Z",
    });
    fake.connect();
    const get = (key: string) => host.state.get(key) as any;
    const show = (next: OrchestrationThread) => {
      host.dispatch("thread.open", { key: threadKey(next.id) });
      fake.emitThread(next);
    };
    const sent = () => fake.calls.filter((call) => call.method === "respondUserInput");
    const type = (text: string) => host.dispatch("userInput.answer.set", { text });
    show(detail);
    expect(get("userInput").question).toBe("Which database?");
    return { fake, host, get, show, sent, type, detail, other };
  }
  const flush = () => new Promise<void>((resolve) => setImmediate(resolve));

  it("is kept through a failed send, and sent again", async () => {
    let fail = true;
    const { host, get, sent, type } = open(() =>
      fail ? Promise.reject(new Error("connection dropped")) : Promise.resolve(),
    );
    type("MySQL");
    host.dispatch("userInput.submit");
    type("Memcached");
    host.dispatch("userInput.submit");
    await flush();
    expect(get("userInput")).toMatchObject({ active: true, customAnswer: "Memcached" });
    fail = false;
    host.dispatch("userInput.submit");
    await flush();
    expect(sent().map((call) => call.args[2])).toEqual([
      { q1: "MySQL", q2: "Memcached" },
      { q1: "MySQL", q2: "Memcached" },
    ]);
  });

  it("is not sent, and does not move to the prompt, once another client answered", () => {
    const { fake, host, get, sent, type, detail } = open();
    type("MySQL");
    fake.emitThread(answered(detail));
    expect(get("mode")).toBe("compose");
    expect(get("composer").text).toBe("");
    host.dispatch("userInput.submit");
    expect(sent()).toEqual([]);
  });

  it("stays with its question while another thread is shown", () => {
    const { host, get, show, type, detail, other } = open();
    type("MySQL");
    host.dispatch("userInput.submit");
    type("Memcached");
    show(other);
    expect(get("userInput").active).toBe(false);
    show(detail);
    expect(get("userInput")).toMatchObject({
      question: "Which cache?",
      customAnswer: "Memcached",
    });
    host.dispatch("userInput.skip", { delta: -1 });
    expect(get("userInput").customAnswer).toBe("MySQL");
  });

  it("is not sent twice when the thread is reopened before the MC answered", async () => {
    const { host, show, sent, type, detail, other } = open(() => new Promise<void>(() => {}));
    type("MySQL");
    host.dispatch("userInput.submit");
    type("Memcached");
    host.dispatch("userInput.submit");
    show(other);
    show(detail);
    host.dispatch("userInput.submit");
    await flush();
    expect(sent()).toHaveLength(1);
  });
});
