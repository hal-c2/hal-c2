import { describe, expect, it } from "bun:test";

import type { TuiThreadShell } from "../orchestrationV2Adapter.ts";
import { createVisits, VISIT_EVERY_MS } from "./visits.ts";

const START = Date.parse("2026-07-15T12:00:00.000Z");
const at = (seconds: number) => new Date(START + seconds * 1000).toISOString();

const thread = (fields: Partial<Record<keyof TuiThreadShell, unknown>> = {}): TuiThreadShell =>
  ({
    id: "t1",
    updatedAt: at(0),
    lastVisitedAt: at(-60),
    latestTurn: { turnId: "run-1", state: "running", completedAt: null },
    session: { status: "running" },
    snoozedUntil: null,
    snoozedAt: null,
    ...fields,
  }) as unknown as TuiThreadShell;

/** Visits on a clock and a timer the test moves itself. */
function harness(first: TuiThreadShell | null) {
  let open = first;
  let ready = true;
  let nowMs = START;
  let timer: { readonly due: number; readonly run: () => void } | null = null;
  const told: Array<readonly [string, string]> = [];
  const visits = createVisits({
    client: {
      visitThread: async (id, visitedAt) => {
        told.push([id, visitedAt]);
      },
    },
    open: () => open,
    ready: () => ready,
    now: () => new Date(nowMs).toISOString(),
    after: (ms, run) => {
      const mine = { due: nowMs + ms, run };
      timer = mine;
      return () => {
        if (timer === mine) timer = null;
      };
    },
  });
  return {
    told,
    visits,
    show: (next: TuiThreadShell | null) => {
      open = next;
      visits.sync();
    },
    setReady: (value: boolean) => {
      ready = value;
      visits.sync();
    },
    pass: (ms: number) => {
      nowMs += ms;
      if (timer && timer.due <= nowMs) {
        const { run } = timer;
        timer = null;
        run();
      }
    },
    waiting: () => timer !== null,
  };
}

describe("visits", () => {
  it("tell the MC once per change of the open thread", () => {
    const { told, show } = harness(null);
    show(thread());
    show(thread());
    expect(told).toEqual([["t1", at(0)]]);
  });

  it("hold back a running thread's changes, and tell the newest one when the wait is over", () => {
    const { told, show, pass, waiting } = harness(null);
    show(thread());
    pass(1_000);
    show(thread({ updatedAt: at(1) }));
    pass(1_000);
    show(thread({ updatedAt: at(2) }));
    expect(told).toHaveLength(1);
    pass(VISIT_EVERY_MS - 2_000);
    expect(told).toEqual([
      ["t1", at(0)],
      ["t1", at(2)],
    ]);
    expect(waiting()).toBe(false);
  });

  it("tell a finished turn at once, so it never reads Done on another device", () => {
    const { told, show, pass } = harness(null);
    show(thread());
    pass(1_000);
    show(
      thread({
        updatedAt: at(1),
        latestTurn: { turnId: "run-1", state: "completed", completedAt: at(1) },
        session: { status: "ready" },
      }),
    );
    expect(told.at(-1)).toEqual(["t1", at(1)]);
  });

  it("leave a thread marked unread while it is open unread", () => {
    const { told, show } = harness(null);
    const finished = {
      latestTurn: { turnId: "run-1", state: "completed", completedAt: at(0) },
      session: { status: "ready" },
    };
    show(thread(finished));
    show(thread({ ...finished, lastVisitedAt: at(0) }));
    show(thread({ ...finished, lastVisitedAt: at(-1) }));
    expect(told).toHaveLength(1);
  });

  it("say nothing to an MC that keeps no visits, or while it cannot be reached", () => {
    const old = harness(null);
    old.show(thread({ lastVisitedAt: undefined }));
    expect(old.told).toEqual([]);
    const away = harness(null);
    away.setReady(false);
    away.show(thread());
    expect(away.told).toEqual([]);
    away.setReady(true);
    expect(away.told).toEqual([["t1", at(0)]]);
  });

  it("acknowledge a wake when the user opens the thread, not when the client starts on it", () => {
    const woken = thread({
      snoozedAt: at(-600),
      snoozedUntil: at(-30),
      updatedAt: at(-900),
      lastVisitedAt: at(-900),
      latestTurn: { turnId: "run-1", state: "completed", completedAt: at(-900) },
      session: { status: "ready" },
    });
    const started = harness(null);
    started.show(woken);
    expect(started.told).toEqual([]);
    started.show(thread({ id: "t2", lastVisitedAt: at(0) }));
    expect(started.told).toEqual([["t1", at(-30)]]);
    started.show(woken);
    expect(started.told.at(-1)).toEqual(["t1", at(-30)]);
  });

  it("drop the waiting visit with the host", () => {
    const { show, pass, waiting, visits } = harness(null);
    show(thread());
    pass(1_000);
    show(thread({ updatedAt: at(1) }));
    expect(waiting()).toBe(true);
    visits.dispose();
    expect(waiting()).toBe(false);
  });
});
