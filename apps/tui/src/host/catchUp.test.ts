import { describe, expect, test } from "bun:test";

import { CATCH_UP_MS, createCatchUp } from "./catchUp.ts";

/** A clock moved by hand, and the status followed on it. */
function world() {
  let now = 0;
  const waits = new Set<{ readonly at: number; readonly run: () => void }>();
  let changes = 0;
  const catchUp = createCatchUp({
    after: (ms, run) => {
      const wait = { at: now + ms, run };
      waits.add(wait);
      return () => waits.delete(wait);
    },
    changed: () => (changes += 1),
  });
  const pass = (ms: number) => {
    const end = now + ms;
    for (;;) {
      const next = [...waits].filter((wait) => wait.at <= end).sort((a, b) => a.at - b.at)[0];
      if (!next) break;
      now = next.at;
      waits.delete(next);
      next.run();
    }
    now = end;
  };
  return { catchUp, pass, waits, changes: () => changes };
}

describe("the status of a thread that catches up", () => {
  test("a catch-up shorter than the wait is never said", () => {
    const { catchUp, pass, waits, changes } = world();
    catchUp.follow("t1", true);
    pass(CATCH_UP_MS - 1);
    catchUp.follow("t1", false);
    pass(CATCH_UP_MS * 3);
    expect([catchUp.shown(), changes(), waits.size]).toEqual([false, 0, 0]);
  });

  test("one that is said stays for its least time, then goes", () => {
    const { catchUp, pass } = world();
    catchUp.follow("t1", true);
    pass(CATCH_UP_MS);
    expect(catchUp.shown()).toBe(true);
    pass(100);
    catchUp.follow("t1", false);
    pass(CATCH_UP_MS - 101);
    expect(catchUp.shown()).toBe(true);
    pass(1);
    expect(catchUp.shown()).toBe(false);
  });

  test("leaving the thread drops the wait and the status", () => {
    for (const at of [CATCH_UP_MS - 1, CATCH_UP_MS + 1]) {
      const { catchUp, pass, waits } = world();
      catchUp.follow("t1", true);
      pass(at);
      catchUp.follow("t2", false);
      expect([catchUp.shown(), waits.size]).toEqual([false, 0]);
    }
  });

  // Every order of eight steps of half the wait, the thread behind or not at each.
  test("it is said only while behind for the whole wait, and never for less than it", () => {
    const half = CATCH_UP_MS / 2;
    for (let order = 0; order < 2 ** 8; order++) {
      const { catchUp, pass } = world();
      const behind = Array.from({ length: 8 }, (_, step) => (order >> step) % 2 === 1);
      const said = behind.map((now) => {
        catchUp.follow("t1", now);
        const at = catchUp.shown();
        pass(half);
        return at;
      });
      said.forEach((shown, step) => {
        if (!shown) return expect(behind.slice(step - 2, step + 1)).not.toEqual([true, true, true]);
        // Since it came it was behind two steps on end, and it went no sooner than two steps after.
        const from = said.lastIndexOf(false, step) + 1;
        expect(behind.slice(from - 2, from)).toEqual([true, true]);
        if (from + 1 < said.length) expect(said[from + 1]).toBe(true);
      });
    }
  });
});
