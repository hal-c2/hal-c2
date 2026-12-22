import { describe, expect, it } from "bun:test";

import {
  readSession,
  SESSION_WAITS_MS,
  SessionRefused,
  type SessionTimers,
} from "./sessionRead.ts";

/** A clock that only moves when the test moves it. */
function testClock() {
  let now = 0;
  let nextId = 1;
  const timers = new Map<number, { due: number; run: () => void }>();
  const clock: SessionTimers & { advance: (ms: number) => void; pending: () => number } = {
    set: (run, ms) => {
      const id = nextId++;
      timers.set(id, { due: now + ms, run });
      return id;
    },
    clear: (handle) => void timers.delete(handle as number),
    advance: (ms) => {
      const until = now + ms;
      for (;;) {
        const next = [...timers.entries()]
          .filter(([, timer]) => timer.due <= until)
          .toSorted(([, a], [, b]) => a.due - b.due)[0];
        if (!next) break;
        timers.delete(next[0]);
        now = next[1].due;
        next[1].run();
      }
      now = until;
    },
    pending: () => timers.size,
  };
  return clock;
}

/** Asks that the test answers by hand, in any order. */
function heldAsks<T>() {
  const asks: Array<{
    resolve: (value: T) => void;
    reject: (cause: unknown) => void;
    signal: AbortSignal;
  }> = [];
  const ask = (signal: AbortSignal) =>
    new Promise<T>((resolve, reject) => asks.push({ resolve, reject, signal }));
  return { asks, ask };
}

const flush = () => new Promise((resolve) => setImmediate(resolve));

function outcome<T>(read: Promise<T>) {
  const seen: { value?: T; error?: string } = {};
  read.then(
    (value) => (seen.value = value),
    (cause: unknown) => (seen.error = (cause as Error).message),
  );
  return seen;
}

describe("readSession", () => {
  it("asks again with each longer wait, and the first answer from any ask settles it", async () => {
    const clock = testClock();
    const { asks, ask } = heldAsks<string>();
    const seen = outcome(readSession(ask, clock));
    clock.advance(SESSION_WAITS_MS[0]! + SESSION_WAITS_MS[1]!);
    expect(asks).toHaveLength(3);
    // The first ask answers late; it still counts, and the others are let go.
    asks[0]!.resolve("scopes");
    await flush();
    expect(seen).toEqual({ value: "scopes" });
    expect(asks.every((each) => each.signal.aborted)).toBe(true);
    expect(clock.pending()).toBe(0);
  });

  it("fails once the last wait runs out unanswered", async () => {
    const clock = testClock();
    const { asks, ask } = heldAsks<string>();
    const seen = outcome(readSession(ask, clock));
    const total = SESSION_WAITS_MS.reduce((sum, wait) => sum + wait, 0);
    clock.advance(total - 1);
    await flush();
    expect(seen).toEqual({});
    expect(asks).toHaveLength(SESSION_WAITS_MS.length);
    clock.advance(1);
    await flush();
    expect(seen.error).toBe("This environment did not describe your session within 60 seconds.");
    asks[0]!.resolve("too late");
    await flush();
    expect(seen.value).toBeUndefined();
  });

  it("fails at once on a refusal, and waits out a request that was lost", async () => {
    const clock = testClock();
    const { asks, ask } = heldAsks<string>();
    const seen = outcome(readSession(ask, clock));
    asks[0]!.reject(new TypeError("fetch failed"));
    await flush();
    expect(seen).toEqual({});
    expect(asks).toHaveLength(1);
    clock.advance(SESSION_WAITS_MS[0]!);
    expect(asks).toHaveLength(2);
    asks[1]!.reject(new SessionRefused("Unauthorized."));
    await flush();
    expect(seen.error).toBe("This environment refused to describe your session: Unauthorized.");
    expect(clock.pending()).toBe(0);
  });
});
