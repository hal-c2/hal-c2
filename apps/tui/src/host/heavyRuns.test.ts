import { describe, expect, it } from "bun:test";

import type { TuiThreadShell } from "../orchestrationV2Adapter.ts";
import type { Store } from "../store.ts";
import type { PickRequest } from "./composerState.ts";
import { createHeavyRuns, HEAVY_STOP_ACTION, type TuiHeavyUseState } from "./heavyRuns.ts";

const heavyUse = { memory: { used: 3 * 1024 ** 3, total: 4 * 1024 ** 3 } };

/** A thread whose `run` works, or with none one between turns after `latest`. */
const thread = (run: string | null, latest = run, heavy = true) =>
  ({
    id: "t1",
    title: "Thread one",
    session: { activeTurnId: run },
    latestTurn: { turnId: latest },
    ...(heavy ? { heavyUse } : {}),
  }) as unknown as TuiThreadShell;

function heavyRuns(first: TuiThreadShell, options: { reads?: boolean; offline?: boolean } = {}) {
  let threads = [first];
  let shown: TuiHeavyUseState | null = null;
  const seen = { status: "", stopped: [] as string[][], questions: [] as PickRequest[], sets: 0 };
  const scopes = Promise.resolve(options.reads !== true);
  const heavy = createHeavyRuns({
    client: {
      forceStop: async (...asked) => void seen.stopped.push(["forceStop", ...asked]),
      stopSession: async (...asked) => void seen.stopped.push(["stopSession", ...asked]),
    },
    store: {
      getState: () => ({ shell: { threads }, selection: { kind: "thread", id: "t1" } }),
      setStatus: (status: string) => {
        seen.status = status;
      },
    } as unknown as Store,
    state: {
      set: (_key: string, value: TuiHeavyUseState | null) => {
        shown = value;
        seen.sets += 1;
      },
    } as never,
    menu: (request) => void seen.questions.push(request),
    offline: () => options.offline === true,
    mayOperate: () => scopes,
    track: () => {},
    keyName: () => "^X h",
  });
  heavy.publish();
  return {
    heavy,
    seen,
    scopes,
    shown: () => shown,
    ask: () => heavy.dispatch(HEAVY_STOP_ACTION),
    change: (...next: TuiThreadShell[]) => {
      threads = next;
      heavy.publish();
    },
    answer: (choice: string) => seen.questions.at(-1)!.onChoose(choice),
  };
}

describe("stopping a thread that uses a lot", () => {
  it("force stops the run it asked about, and ends the session of an idle one", () => {
    const running = heavyRuns(thread("run-1"));
    running.ask();
    // The safe answer is the one under the cursor.
    expect(running.seen.questions[0]!.options[running.seen.questions[0]!.index!]!.value).toBe(
      "keep",
    );
    running.answer("keep");
    expect(running.seen.stopped).toEqual([]);
    running.ask();
    running.answer("stop");
    expect(running.seen.stopped).toEqual([["forceStop", "t1", "run-1"]]);

    const idle = heavyRuns(thread(null, "run-1"));
    idle.ask();
    idle.answer("stop");
    expect(idle.seen.stopped).toEqual([["stopSession", "t1"]]);
  });

  const meanwhile: ReadonlyArray<readonly [string, TuiThreadShell, TuiThreadShell[]]> = [
    ["the run ended and another started", thread("run-1"), [thread("run-2")]],
    ["the run ended", thread("run-1"), [thread(null, "run-1")]],
    ["an idle thread started a run", thread(null, "run-1"), [thread("run-2")]],
    ["it calmed down", thread("run-1"), [thread("run-1", "run-1", false)]],
    ["the thread went away", thread("run-1"), []],
  ];
  for (const [what, before, after] of meanwhile) {
    it(`stops nothing when, with the question open, ${what}`, () => {
      const { ask, change, answer, seen } = heavyRuns(before);
      ask();
      change(...after);
      answer("stop");
      expect(seen.stopped).toEqual([]);
      expect(seen.status).toContain("nothing was stopped");
    });
  }

  it("asks nothing while offline, for a calm thread, or for a client that only reads", async () => {
    const offline = heavyRuns(thread("run-1"), { offline: true });
    offline.ask();
    expect(offline.seen.questions).toEqual([]);

    // A calm thread, as every thread of an older MC is.
    const calm = heavyRuns(thread("run-1", "run-1", false));
    calm.ask();
    expect(calm.seen.questions).toEqual([]);
    expect(calm.shown()).toBeNull();
    expect(calm.heavy.commands()).toEqual([]);

    const reader = heavyRuns(thread("run-1"), { reads: true });
    await reader.scopes;
    expect(reader.shown()).toEqual({ text: "Using a lot of memory: 3.0 GB of 4.0 GB", stop: "" });
    reader.ask();
    expect(reader.seen.questions).toEqual([]);
    expect(reader.heavy.commands()).toEqual([]);
    expect(reader.heavy.offered(thread("run-1"))).toBeNull();
  });

  it("draws the line again only when it says something else", () => {
    const { change, seen } = heavyRuns(thread("run-1"));
    const drawn = seen.sets;
    change({ ...thread("run-1"), title: "Renamed" });
    expect(seen.sets).toBe(drawn);
    change(thread(null, "run-1"));
    expect(seen.sets).toBe(drawn + 1);
  });
});
