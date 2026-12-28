import { describe, expect, it } from "bun:test";

import type { OrchestrationV2SearchThreadInput } from "@hal-c2/contracts";

import {
  createThreadFind,
  FIND_RECOUNT_MS,
  FIND_TYPING_MS,
  type ThreadFindState,
} from "./threadFind.ts";

/** The bar over an MC the test answers for, and a clock it moves. */
function bar() {
  const asked: OrchestrationV2SearchThreadInput[] = [];
  const answers: Array<{ resolve: (answer: never) => void; reject: (error: Error) => void }> = [];
  const timers = new Set<{ readonly at: number; readonly run: () => void }>();
  const shown: Array<{ place: string | null; stay: boolean }> = [];
  let now = 0;
  let state: ThreadFindState | null = null;
  const find = createThreadFind({
    search: (input) => {
      asked.push(input);
      return new Promise((resolve, reject) => {
        answers.push({ resolve: resolve as never, reject });
      });
    },
    after: (ms, run) => {
      const timer = { at: now + ms, run };
      timers.add(timer);
      return () => timers.delete(timer);
    },
    show: (match, stay) =>
      shown.push({ place: match && `${match.query}@${match.entryId}#${match.occurrence}`, stay }),
    publish: (next) => {
      state = next;
    },
  });
  const settle = () => new Promise<void>((resolve) => setImmediate(resolve));
  return {
    find,
    asked,
    shown,
    state: () => state,
    pass: (ms: number) => {
      now += ms;
      for (const timer of timers) {
        if (timer.at > now) continue;
        timers.delete(timer);
        timer.run();
      }
    },
    /** Search number `which` (from 0) finds match `index` of `total`, all in message "m". */
    answer: async (which: number, index: number, total: number) => {
      answers[which]!.resolve({
        snapshotSequence: 1,
        totalMatches: total,
        activeIndex: index,
        match: total === 0 ? null : { entryId: "m", runId: null, occurrence: index },
      } as never);
      await settle();
    },
    fail: async (which: number, message: string) => {
      answers[which]!.reject(new Error(message));
      await settle();
    },
  };
}

const typed = (text: string) => {
  const on = bar();
  on.find.open("t1");
  on.find.typed(text);
  on.pass(FIND_TYPING_MS);
  return on;
};

describe("createThreadFind", () => {
  it("searches once typing pauses, and shows the first match", async () => {
    const on = bar();
    on.find.open("t1");
    on.find.typed("a");
    on.pass(FIND_TYPING_MS - 1);
    on.find.typed("ab ");
    on.pass(FIND_TYPING_MS - 1);
    expect(on.asked).toEqual([]);
    on.pass(1);
    expect(on.asked).toEqual([{ threadId: "t1", query: "ab", offset: 0 }] as never);
    await on.answer(0, 0, 12);
    expect(on.state()).toMatchObject({ count: "1/12", error: "" });
    expect(on.shown).toEqual([{ place: "ab@m#0", stay: false }]);
    // The same text, spaced otherwise, is not searched for again.
    on.find.typed("ab");
    on.pass(FIND_TYPING_MS);
    expect(on.asked).toHaveLength(1);
  });

  it("steps from the selected match, both ways", async () => {
    const on = typed("ab");
    await on.answer(0, 3, 12);
    on.find.step(1);
    expect(on.asked[1]).toMatchObject({ offset: 1, start: { entryId: "m", occurrence: 3 } });
    await on.answer(1, 4, 12);
    on.find.step(-1);
    expect(on.asked[2]).toMatchObject({ offset: -1, start: { entryId: "m", occurrence: 4 } });
  });

  it("counts every press made while a search is out", async () => {
    const on = typed("ab");
    for (let press = 0; press < 3; press += 1) on.find.step(1);
    expect(on.asked).toHaveLength(1);
    await on.answer(0, 0, 12);
    expect(on.asked[1]).toMatchObject({ offset: 3, start: { occurrence: 0 } });
    expect(on.asked).toHaveLength(2);
  });

  it("a press before typing paused searches at once", () => {
    const on = bar();
    on.find.open("t1");
    on.find.typed("ab");
    on.find.step(1);
    expect(on.asked).toMatchObject([{ query: "ab", offset: 1 }]);
    on.pass(FIND_TYPING_MS);
    expect(on.asked).toHaveLength(1);
  });

  it("drops the answer for a text that was typed over", async () => {
    const on = typed("ab");
    on.find.typed("abc");
    await on.answer(0, 0, 12);
    expect(on.state()!.count).toBe("");
    on.pass(FIND_TYPING_MS);
    await on.answer(1, 0, 2);
    expect(on.state()!.count).toBe("1/2");
    expect(on.shown).toEqual([{ place: "abc@m#0", stay: false }]);
  });

  it("says when nothing matches, and takes the mark of the last text away", async () => {
    const on = typed("ab");
    await on.answer(0, 0, 1);
    on.find.typed("zz");
    expect(on.shown.at(-1)).toEqual({ place: null, stay: true });
    on.pass(FIND_TYPING_MS);
    on.find.step(1);
    await on.answer(1, 0, 0);
    expect(on.state()!.count).toBe("No matches");
    // The press made meanwhile has nothing to go to.
    expect(on.asked).toHaveLength(2);
  });

  it("counts a thread being written again, a second apart, and stays where it is", async () => {
    const on = typed("ab");
    await on.answer(0, 2, 5);
    on.find.threadChanged();
    on.find.threadChanged();
    expect(on.asked).toHaveLength(1);
    on.pass(FIND_RECOUNT_MS);
    expect(on.asked[1]).toMatchObject({ offset: 0, start: { entryId: "m", occurrence: 2 } });
    // It changes once more while that count is out.
    on.find.threadChanged();
    await on.answer(1, 3, 6);
    expect(on.state()!.count).toBe("4/6");
    expect(on.shown.at(-1)).toEqual({ place: "ab@m#3", stay: true });
    on.pass(FIND_RECOUNT_MS);
    expect(on.asked).toHaveLength(3);
  });

  it("a search that failed says why, and next asks again", async () => {
    const on = typed("ab");
    on.find.step(1);
    await on.fail(0, "Could not search this thread. Please retry.");
    expect(on.state()!.error).toBe("Could not search this thread. Please retry.");
    expect(on.asked).toHaveLength(1);
    on.find.step(1);
    expect(on.asked[1]).toMatchObject({ query: "ab", offset: 0 });
    await on.fail(1, "orchestration.searchThread is not served by this MC yet");
    expect(on.state()!.error).toBe("Update the MC to find text in a thread.");
  });

  it("closing it takes the mark away and drops what is out", async () => {
    const on = typed("ab");
    await on.answer(0, 0, 3);
    on.find.step(1);
    on.find.close();
    await on.answer(1, 1, 3);
    expect(on.state()).toBeNull();
    expect(on.shown.at(-1)).toEqual({ place: null, stay: true });
    // Opened again it is empty.
    on.find.open("t1");
    expect(on.state()).toMatchObject({ count: "", error: "" });
    on.find.step(1);
    expect(on.asked).toHaveLength(2);
  });
});
