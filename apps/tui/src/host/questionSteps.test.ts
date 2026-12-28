import { describe, expect, it } from "bun:test";

import type { OrchestrationThread } from "@hal-c2/contracts";

import { fakeClient, shell, thread } from "../../features/support/fakeClient.ts";
import {
  activity,
  checkpoint,
  latestTurn,
  message,
  openThread,
  questionRequest,
  recorded,
  type ThreadWorld,
} from "../../features/support/threadWorld.ts";
import { pressKey, settle, typeText } from "../../features/support/world.ts";
import { createHost } from "./host.ts";
import type { QuestionLines } from "./questionLines.ts";
import { threadKey } from "./sidebarState.ts";
import { plainText } from "./styledText.ts";
import { runText, timelineRuns } from "./timelineRuns.ts";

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

describe("a question's text", () => {
  /** The rows `question` is drawn on. */
  const rowsOf = (question: string) => {
    const fake = fakeClient({
      detail: {
        ...twoQuestions(),
        activities: [questionRequest("req-1", [{ id: "q1", question, options: ["Yes"] }], 1)],
      } as never,
    });
    const host = createHost({
      client: fake.client,
      size: { columns: 140, rows: 40 },
      log: () => {},
      now: () => "2026-07-14T00:00:00.000Z",
    });
    fake.connect();
    const { lines, width } = (host.state.get("userInput") as { drawnQuestion: QuestionLines })
      .drawnQuestion;
    return plainText(runText(timelineRuns(lines, width)[0]!)).split("\n");
  };

  it("takes eight rows at most and says it was cut", () => {
    const rows = rowsOf(Array.from({ length: 20 }, (_, row) => `Point ${row + 1}`).join("\n"));
    expect(rows).toHaveLength(8);
    expect(rows[0]).toBe("Point 1");
    expect(rows[7]).toBe("Point 8 …");
  });

  it("turns the right-to-left words of a question that reads left to right", () => {
    expect(rowsOf("Which label should the button have, שלום עולם or `Save`?")).toEqual([
      "Which label should the button have, םלוע םולש or Save?",
    ]);
  });

  it("is cut at the end it is read to", () => {
    const rows = rowsOf(Array.from({ length: 20 }, () => "שלום עולם").join("\n"));
    expect(rows).toHaveLength(8);
    expect(rows[0]!.trimStart()).toBe("םלוע םולש");
    expect(rows[7]!.trimStart()).toBe("… םלוע םולש");
    expect(rows[7]!.length).toBe(rows[0]!.length);
  });
});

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
          payload: { requestId: "req-1", requestStatus: "resolved" },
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

const AUTH_DIFF = [
  "diff --git a/src/auth.ts b/src/auth.ts",
  "--- a/src/auth.ts",
  "+++ b/src/auth.ts",
  "@@ -9,0 +10,1 @@",
  "+  const token = read();",
].join("\n");

type Asked = Parameters<typeof questionRequest>[1];

const DATABASE_AND_CACHE: Asked = [
  { id: "q1", question: "Which database?", options: ["Postgres", "SQLite"] },
  { id: "q2", question: "Which cache?", options: ["Redis", "None"] },
];

/** Thread t1 waiting on `questions` as req-1, with a queued message, beside thread t2. */
function ask(questions: Asked = DATABASE_AND_CACHE, respondUserInput?: () => Promise<void>) {
  const detail = {
    ...thread(),
    session: { status: "running" },
    latestTurn: latestTurn("turn-1", 0),
    checkpoints: [checkpoint(1, ["src/auth.ts"], 5, null)],
    messages: [
      ...thread().messages,
      message("queued-a", "user", "fix typo", 5, {
        queued: { runId: "run-a", position: 1, held: false },
      } as never),
    ],
    activities: [questionRequest("req-1", questions, 1)],
  } as unknown as OrchestrationThread;
  const other = { ...thread(), id: "t2", title: "t2" } as unknown as OrchestrationThread;
  const fake = fakeClient({
    detail,
    shellSnapshot: shell([detail, other] as never),
    getFullThreadDiff: async () => AUTH_DIFF,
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
  show(detail);
  const sent = () => fake.calls.filter((call) => call.method === "respondUserInput");
  const type = (text: string) => host.dispatch("userInput.answer.set", { text });
  const submit = () => host.dispatch("userInput.submit");
  const draft = (text: string) => host.dispatch("composer.text.set", { text });
  /** The request ends: "resolved" is answered, anything else closed it unanswered. */
  const ended = (status: string): OrchestrationThread =>
    ({
      ...detail,
      activities: [
        ...detail.activities,
        activity("act-ended", 30, {
          tone: "info",
          kind: "user-input.resolved",
          summary: "User input resolved",
          payload: {
            ...(detail.activities[0]!.payload as object),
            requestStatus: status,
          },
        }),
      ],
    }) as OrchestrationThread;
  /** The same request id asked again (a provider reuses one). */
  const askedAgain = (): OrchestrationThread => {
    const resolved = ended("resolved");
    return {
      ...resolved,
      activities: [
        ...resolved.activities,
        { ...questionRequest("req-1", questions, 40), id: "a2" },
      ],
    } as unknown as OrchestrationThread;
  };
  /** A review comment on the diff, made while the question waits. */
  const comment = async (note: string) => {
    host.dispatch("diff.all");
    await host.idle();
    host.dispatch("context.diffNote");
    host.dispatch("select.confirm");
    host.dispatch("ask.submit", { text: note });
    host.dispatch("diff.close");
  };
  return {
    fake,
    host,
    get,
    show,
    sent,
    type,
    submit,
    draft,
    ended,
    askedAgain,
    comment,
    detail,
    other,
  };
}

const settleSends = () => new Promise<void>((resolve) => setImmediate(resolve));

describe("whether a question has an answer", () => {
  it("has none once the typed text is erased, and nothing is sent", () => {
    const { get, sent, type, submit, host } = ask();
    type("MySQL");
    submit();
    host.dispatch("userInput.skip", { delta: -1 });
    type("");
    submit();
    expect(get("userInput").question).toBe("Which database?");
    expect(get("status").text).toBe("Pick an option or type an answer first.");
    host.dispatch("userInput.skip", { delta: 1 });
    type("Memcached");
    submit();
    expect(sent()).toEqual([]);
    expect(get("userInput").question).toBe("Which database?");
  });

  it("is not met by a review comment alone, which waits for the answer", async () => {
    const { get, sent, type, submit, comment } = ask();
    // The button's colour: dim while Enter would not take the question.
    const button = () => JSON.stringify(get("composer").footer.primary);
    const dimmed = button();
    await comment("Check the token");
    expect(button()).toBe(dimmed);
    submit();
    expect(get("userInput").question).toBe("Which database?");
    expect(get("userInput").comments).toEqual(["▪ src/auth.ts L10"]);
    type("MySQL");
    expect(button()).not.toBe(dimmed);
    submit();
    type("Redis");
    submit();
    await settleSends();
    const [, , answers, context] = sent()[0]!.args as [string, string, any, any];
    expect(answers.q1).toStartWith("MySQL [");
    expect(context.records).toHaveLength(1);
  });

  it("takes typed text over the picks where several answers are allowed", async () => {
    const { get, sent, type, submit, host } = ask([
      { id: "q1", question: "Which database?", options: ["Postgres", "SQLite"], multiSelect: true },
    ]);
    host.dispatch("userInput.toggle");
    type("Both of them");
    expect(get("userInput").options.filter((option: any) => option.selected)).toEqual([]);
    submit();
    await settleSends();
    expect(sent().map((call) => call.args[2])).toEqual([{ q1: "Both of them" }]);
  });

  it("is only a pick where no typed answer is taken, and a comment goes to the prompt", async () => {
    const { get, sent, type, submit, comment, host } = ask([
      {
        id: "q1",
        question: "Which checks?",
        options: ["Lint", "Types"],
        multiSelect: true,
        allowCustomAnswer: false,
      },
    ]);
    type("whatever is quickest");
    submit();
    expect(get("status").text).toBe("Pick an option first.");
    await comment("Check the token");
    expect(get("userInput").comments).toEqual([]);
    expect(get("composer").contexts.map((entry: any) => entry.label)).toEqual(["src/auth.ts L10"]);
    host.dispatch("userInput.toggle");
    submit();
    await settleSends();
    expect(sent().map((call) => call.args[2])).toEqual([{ q1: ["Lint"] }]);
  });

  it("is a secret exactly as typed, and a comment goes to the prompt", async () => {
    const { get, sent, type, submit, comment } = ask([
      { id: "secret", question: "GitHub token", options: [], secret: true },
    ]);
    type(" to ken ");
    await comment("Check the token");
    expect(get("userInput").comments).toEqual([]);
    expect(get("composer").contexts.map((entry: any) => entry.label)).toEqual(["src/auth.ts L10"]);
    submit();
    await settleSends();
    expect(sent().map((call) => call.args.slice(2))).toEqual([[{ secret: " to ken " }]]);
  });

  it("is typed into the field of a question that allows several, spaces and all", async () => {
    const cleanups: Array<() => unknown> = [];
    const ctx = { tags: [], cleanups } as unknown as ThreadWorld;
    await openThread(ctx, {
      ...thread(),
      session: { status: "running" },
      latestTurn: latestTurn("turn-1", 0),
      activities: [
        questionRequest(
          "req-1",
          [{ id: "q1", question: "Which?", options: ["Postgres", "SQLite"], multiSelect: true }],
          1,
        ),
      ],
    } as unknown as OrchestrationThread);
    // Space ticks while the field is empty, and is the field's own once something is typed.
    await pressKey(ctx, "Space");
    await typeText(ctx, "my own");
    await pressKey(ctx, "Enter");
    await settle(ctx);
    expect(recorded(ctx, "respondUserInput").map((call) => call[2])).toEqual([{ q1: "my own" }]);
    for (const cleanup of cleanups.toReversed()) await cleanup();
  });

  it("loses its last review comment to Remove last context chip, before the prompt's", async () => {
    const { get, sent, type, submit, comment, host } = ask([DATABASE_AND_CACHE[0]!]);
    const prompt = () => get("composer").contexts.map((entry: any) => entry.label);
    // With the question set aside, the comment is the prompt's.
    host.dispatch("userInput.defer");
    await comment("on the prompt");
    expect(prompt()).toEqual(["src/auth.ts L10"]);
    host.dispatch("userInput.reopen");
    await comment("first");
    await comment("second");
    expect(get("userInput").comments).toHaveLength(2);
    host.dispatch("composer.context.remove");
    expect(get("userInput").comments).toHaveLength(1);
    type("MySQL");
    submit();
    await settleSends();
    const [, , answers, context] = sent()[0]!.args as [string, string, any, any];
    // Neither the removed comment's link nor its record goes with the answer.
    expect(context.records.map((record: any) => record.text)).toEqual(["first"]);
    expect(answers.q1.split("](")).toHaveLength(2);
    expect(prompt()).toEqual(["src/auth.ts L10"]);
  });
});

describe("an answer that was sent", () => {
  it("is let go of once the request resolves", async () => {
    const { fake, get, type, submit, ended, askedAgain } = ask([DATABASE_AND_CACHE[0]!]);
    type("MySQL");
    submit();
    await settleSends();
    fake.emitThread(ended("resolved"));
    fake.emitThread(askedAgain());
    expect(get("userInput")).toMatchObject({ active: true, customAnswer: "" });
  });

  it("is let go of when another client answered, also while the thread is not shown", () => {
    const { get, show, type, ended, askedAgain, other, fake } = ask();
    type("MySQL");
    show(other);
    show(ended("resolved"));
    fake.emitThread(askedAgain());
    expect(get("userInput")).toMatchObject({ active: true, customAnswer: "" });
  });
  it("is let go of when it resolves before the MC took the send", async () => {
    let took: () => void = () => {};
    const { fake, get, type, submit, ended, askedAgain } = ask(
      [DATABASE_AND_CACHE[0]!],
      () => new Promise<void>((resolve) => (took = resolve)),
    );
    type("MySQL");
    submit();
    await settleSends();
    fake.emitThread(ended("resolved"));
    took();
    await settleSends();
    fake.emitThread(askedAgain());
    expect(get("userInput")).toMatchObject({ active: true, customAnswer: "" });
  });

  it("is let go of when the MC takes it while another thread is shown", async () => {
    let took: () => void = () => {};
    const { fake, get, show, type, submit, ended, askedAgain, other } = ask(
      [DATABASE_AND_CACHE[0]!],
      () => new Promise<void>((resolve) => (took = resolve)),
    );
    type("MySQL");
    submit();
    await settleSends();
    show(other);
    took();
    await settleSends();
    // It ended while away, so the thread comes back already without it.
    fake.emitThread(ended("resolved"));
    show(ended("resolved"));
    fake.emitThread(askedAgain());
    expect(get("userInput")).toMatchObject({ active: true, customAnswer: "" });
  });
});

describe("a question closed without an answer", () => {
  it("gives the typed answers back to the draft in the order asked", () => {
    const { fake, get, type, submit, draft, ended, host } = ask();
    draft("also check caching");
    host.dispatch("userInput.skip", { delta: 1 });
    type("Memcached");
    host.dispatch("userInput.skip", { delta: -1 });
    type("Use Postgres");
    submit();
    fake.emitThread(ended("cancelled"));
    expect(get("composer").text).toBe("also check caching\n\nUse Postgres\n\nMemcached");
  });

  it("does not copy a suggested answer the user left alone", () => {
    const { fake, get, ended } = ask([
      { id: "q1", question: "Edit it", options: [], initialAnswer: "suggested" },
    ]);
    fake.emitThread(ended("expired"));
    expect(get("composer").text).toBe("");
  });

  it("never puts a secret in the draft, and sends it exactly as typed", async () => {
    const secret: Asked = [{ id: "secret", question: "The token", options: [], secret: true }];
    const closed = ask(secret);
    closed.type("sesame");
    closed.fake.emitThread(closed.ended("cancelled"));
    expect(closed.get("composer").text).toBe("");

    const answered = ask(secret);
    answered.type(" sesame ");
    answered.submit();
    await settleSends();
    expect(answered.sent()[0]!.args[2]).toEqual({ secret: " sesame " });
  });

  it("gives nothing back once it was answered elsewhere", () => {
    const { fake, get, type, ended } = ask();
    type("MySQL");
    fake.emitThread(ended("resolved"));
    expect(get("composer").text).toBe("");
  });

  it("gives back when the thread is opened again", () => {
    const { get, show, type, ended, other } = ask();
    type("MySQL");
    show(other);
    expect(get("composer").text).toBe("");
    show(ended("cancelled"));
    expect(get("composer").text).toBe("MySQL");
    show(other);
    show(ended("cancelled"));
    expect(get("composer").text).toBe("MySQL");
  });

  it("gives the review comments back to the draft", async () => {
    const { fake, get, comment, ended } = ask();
    await comment("Check the token");
    fake.emitThread(ended("cancelled"));
    expect(get("composer").contexts.map((entry: any) => entry.label)).toEqual(["src/auth.ts L10"]);
  });

  for (const [how, end] of [
    ["cancelled", "composer.queue.cancelEdit"],
    ["saved", "composer.submit"],
    ["gone from the queue", null],
  ] as const) {
    it(`keeps a queued message's edit as it is until it is ${how}`, async () => {
      const { fake, get, type, draft, comment, ended, host } = ask();
      draft("also check caching");
      host.dispatch("composer.queue.edit", { runId: "run-a" });
      type("Use Postgres");
      await comment("Check the token");
      const closed = ended("cancelled");
      fake.emitThread(closed);
      expect(get("composer").text).toBe("fix typo");
      expect(get("composer").contexts).toEqual([]);
      if (end) host.dispatch(end);
      else {
        fake.emitThread({ ...closed, messages: thread().messages } as OrchestrationThread);
      }
      await host.idle();
      expect(get("composer").text).toBe("also check caching\n\nUse Postgres");
      expect(get("composer").contexts).toHaveLength(1);
    });
  }

  it("keeps given-back comments through a later edit of a queued message", async () => {
    const { fake, get, comment, ended, host } = ask();
    await comment("Check the token");
    fake.emitThread(ended("cancelled"));
    host.dispatch("composer.queue.edit", { runId: "run-a" });
    host.dispatch("composer.queue.cancelEdit");
    expect(get("composer").contexts).toHaveLength(1);
  });

  it("keeps given-back comments out of an edit whose save failed", async () => {
    const { fake, get, comment, ended, host } = ask();
    fake.override("editQueued", () => Promise.reject(new Error("connection dropped")));
    host.dispatch("composer.queue.edit", { runId: "run-a" });
    await comment("Check the token");
    fake.emitThread(ended("cancelled"));
    host.dispatch("composer.submit");
    await host.idle();
    expect(get("composer").text).toBe("fix typo");
    expect(get("composer").contexts).toEqual([]);
    host.dispatch("composer.queue.cancelEdit");
    expect(get("composer").contexts).toHaveLength(1);
  });

  it("keeps a changed edit that left the queue over an empty draft", () => {
    const { fake, get, type, draft, ended, host } = ask();
    host.dispatch("composer.queue.edit", { runId: "run-a" });
    draft("fix all typos");
    type("Use Postgres");
    const closed = ended("cancelled");
    fake.emitThread(closed);
    fake.emitThread({ ...closed, messages: thread().messages } as OrchestrationThread);
    expect(get("composer").text).toBe("fix all typos\n\nUse Postgres");
  });

  it("waits for a send in flight to fail before giving the answer back", async () => {
    let fail: (error: Error) => void = () => {};
    const { fake, get, type, submit, ended } = ask(
      [DATABASE_AND_CACHE[0]!],
      () => new Promise<void>((_, reject) => (fail = reject)),
    );
    type("MySQL");
    submit();
    await settleSends();
    fake.emitThread(ended("cancelled"));
    expect(get("composer").text).toBe("");
    fail(new Error("the request is closed"));
    await settleSends();
    expect(get("composer").text).toBe("MySQL");
  });
});
