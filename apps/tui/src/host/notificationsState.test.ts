import { describe, expect, it } from "bun:test";

import type { OrchestrationShellSnapshot } from "../connection.ts";
import { nextThreadAlerts, startedBy, threadTransitions } from "./notificationsState.ts";

type ShellThread = OrchestrationShellSnapshot["threads"][number];

const thread = (id: string, extra: Record<string, unknown> = {}): ShellThread =>
  ({
    id,
    title: `Thread ${id}`,
    latestTurn: { turnId: "turn-1", state: "running" },
    hasPendingApprovals: false,
    hasPendingUserInput: false,
    archivedAt: null,
    ...extra,
  }) as unknown as ShellThread;

const done = (id: string) => thread(id, { latestTurn: { turnId: "turn-1", state: "completed" } });

type Kind = "approval" | "input" | "secret";
const asks = (...requests: ReadonlyArray<string | readonly [string, Kind]>) => ({
  openRequests: requests.map((request) =>
    typeof request === "string"
      ? { id: request, kind: "approval" }
      : { id: request[0], kind: request[1] },
  ),
});

/** What a thread's rows raise, one after the other. */
function raised(...rows: Array<Record<string, unknown>>): string[] {
  const announced = new Set<string>();
  return rows
    .slice(1)
    .flatMap((row, at) =>
      threadTransitions([thread("a", rows[at]!)], [thread("a", row)], announced).map(
        ({ kind }) => `${at + 1}: ${kind}`,
      ),
    );
}

let ids = 0;
const nextId = () => `n${++ids}`;

describe("thread alerts", () => {
  it("raise nothing for the state threads were in when the client connected", () => {
    expect(threadTransitions(null, [done("a")])).toEqual([]);
  });

  it("raise one alert per transition, except for the thread being viewed", () => {
    const before = [thread("a"), thread("b"), thread("c")];
    const after = [done("a"), thread("b", asks("ask-1")), done("c")];
    const alerts = nextThreadAlerts([], threadTransitions(before, after), "c", nextId);
    expect(alerts.map((alert) => [alert.threadId, alert.title])).toEqual([
      ["b", "Approval needed"],
      ["a", "Thread completed"],
    ]);
    expect(alerts[0]!.actions).toEqual([{ id: "open", label: "Open", primary: true }]);
  });

  it("name the thread that delegated, not the subagent that asks", () => {
    const lineage = { rootThreadId: "a", parentThreadId: "a", relationshipToParent: "subagent" };
    const ask = asks("ask-1");
    expect(
      threadTransitions(
        [thread("a"), thread("b", { lineage })],
        [thread("a", ask), thread("b", { ...ask, lineage })],
      ).map((event) => event.thread.id as string),
    ).toEqual(["a"]);
  });

  it("tell each request once, however the row changes while it waits", () => {
    const secret = ["key", "secret"] as const;
    expect(
      raised(
        {},
        asks("one"),
        asks("two"),
        asks(["why", "input"], "two"),
        asks("two"),
        asks(secret, "two"),
        {},
        asks("two"),
      ),
    ).toEqual(["1: approval", "2: approval", "3: input", "5: input"]);
    // Those that waited when the client connected are no news.
    expect(raised(asks("one"), asks("one"), asks("two", "one"))).toEqual(["2: approval"]);
  });

  it("stay silent for a monitor's wakes until it ends", () => {
    const turn = (n: number, state: string, extra = {}) => ({
      latestTurn: { turnId: `turn-${n}`, state },
      ...extra,
    });
    const woken = { latestRunAutomatic: true };
    const watching = { monitored: true };
    expect(
      raised(
        turn(1, "running"),
        turn(1, "completed", watching),
        turn(2, "running", woken),
        turn(2, "completed", { ...woken, ...watching }),
        // Two wakes the client saw one row of.
        turn(4, "completed", { ...woken, ...watching }),
        // The user writes, which is theirs to hear the end of.
        turn(5, "running"),
        turn(5, "completed", watching),
        turn(6, "running", woken),
        turn(6, "completed", woken),
      ),
    ).toEqual(["1: completed", "6: completed", "8: completed"]);
    // A turn held for its subagents ends in a wake: the thread was not done before it.
    expect(
      raised(
        turn(1, "running"),
        turn(1, "completed", { backgroundLiveness: "working", ...watching }),
        turn(2, "running", woken),
        turn(2, "completed", { ...woken, ...watching }),
      ),
    ).toEqual(["3: completed"]);
  });

  it("say what started a run the user did not, and nothing where the MC does not say", () => {
    const by = (kind?: string) =>
      startedBy(thread("a", kind === undefined ? {} : { latestRunWokenBy: kind }));
    expect(by("monitor")).toBe("monitor");
    for (const unknown of ["weather", "constructor"]) {
      expect(by(unknown)).toBe("automatic");
    }
    expect(by()).toBeNull();
    expect(startedBy(thread("a", { latestRunAutomatic: true }))).toBeNull();

    // What a woken run asks for is asked of the user as ever.
    const woken = { latestRunWokenBy: "monitor" };
    const titles = (after: Record<string, unknown>) =>
      nextThreadAlerts(
        [],
        threadTransitions([thread("a", woken)], [thread("a", { ...woken, ...after })]),
        null,
        nextId,
      ).map((alert) => alert.title);
    expect(titles({ latestTurn: { turnId: "turn-1", state: "error" } })).toEqual([
      "Thread failed (monitor)",
    ]);
    expect(titles(asks("one"))).toEqual(["Approval needed"]);
  });

  it("keep the newest alert per thread and drop none for room", () => {
    const failed = thread("a", { latestTurn: { turnId: "turn-2", state: "error" } });
    let alerts = nextThreadAlerts([], threadTransitions([thread("a")], [done("a")]), null, nextId);
    alerts = nextThreadAlerts(alerts, threadTransitions([done("a")], [failed]), null, nextId);
    expect(alerts.map((alert) => alert.title)).toEqual(["Thread failed"]);

    const many = ["b", "c", "d", "e"];
    alerts = nextThreadAlerts(
      alerts,
      threadTransitions(
        many.map((id) => thread(id)),
        many.map(done),
      ),
      null,
      nextId,
    );
    expect(alerts.map((alert) => alert.threadId)).toEqual(["e", "d", "c", "b", "a"]);
  });
});
