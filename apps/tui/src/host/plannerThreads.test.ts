import { describe, expect, test } from "bun:test";

import {
  createPlannerThreads,
  rowMark,
  type PlannerThreadsPort,
  type ThreadRun,
  type TuiPlannerHeader,
} from "./plannerThreads.ts";

const run = (extra: Partial<ThreadRun> = {}): ThreadRun => ({
  runId: "r1",
  kind: "action",
  label: "Reschedule",
  status: "running",
  items: ["API"],
  changes: 0,
  ...extra,
});

describe("the row mark", () => {
  test("says where the run is, in the words the desktop uses", () => {
    expect(rowMark(run(), "action")).toBe("Working");
    expect(rowMark(run({ kind: "work" }), "work")).toBe("Working");
    expect(rowMark(run({ status: "proposed", changes: 1 }), "action")).toBe("1 change");
    expect(rowMark(run({ status: "proposed", changes: 3 }), "action")).toBe("3 changes");
    expect(rowMark(run({ status: "proposed", health: "at-risk" }), "action")).toBe("Status update");
    expect(rowMark(run({ status: "done" }), "work")).toBe("Done");
  });

  test("keeps the kind's name once the run is gone", () => {
    expect(rowMark(undefined, "work")).toBe("Task");
    expect(rowMark(undefined, "action")).toBe("Planner");
  });
});

function setup() {
  const topics = new Map<string, (value: unknown) => void>();
  const watching: string[] = [];
  const headers: Array<TuiPlannerHeader | null> = [];
  const calls: Array<{ input: unknown; done: (error: string | null) => void }> = [];
  const port: PlannerThreadsPort = {
    watch: (topic, onValue) => {
      topics.set(topic, onValue);
      watching.push(topic);
      return () => {
        topics.delete(topic);
        watching.splice(watching.indexOf(topic), 1);
      };
    },
    call: (_method, input, done) => calls.push({ input, done }),
    marksChanged: () => undefined,
    headerChanged: (header) => headers.push(header),
  };
  const threads = createPlannerThreads(port);
  return { threads, topics, watching, headers, calls };
}

describe("the header", () => {
  test("says what the run proposes and offers to apply it", () => {
    const { threads, topics, headers } = setup();
    threads.show("t1");
    topics.get("threads")!({ t1: run({ status: "proposed", changes: 1 }) });
    expect(headers.at(-1)).toMatchObject({
      title: "Reschedule",
      status: "API · Proposes 1 change",
      apply: "Apply",
      problem: "",
    });
  });

  test("says an agent is working, on a task or on an action", () => {
    const { threads, topics, headers } = setup();
    threads.show("t1");
    topics.get("threads")!({ t1: run() });
    expect(headers.at(-1)?.status).toBe("API · The agent is working");
    topics.get("threads")!({ t1: run({ kind: "work" }) });
    expect(headers.at(-1)?.status).toBe("The agent is working on it");
  });

  test("follows the plan only while a work thread is open", () => {
    const { threads, topics, watching, headers } = setup();
    topics.get("threads")!({
      t1: run({ kind: "work", itemId: "api", items: ["API"] }),
      t2: run({ runId: "r2" }),
    });
    threads.show("t1");
    expect(watching).toEqual(["threads", "plan"]);
    topics.get("plan")!({ items: [{ id: "api", title: "API", status: "doing", progress: 40 }] });
    expect(headers.at(-1)).toMatchObject({ title: "API", task: "In progress · 40% done" });
    threads.show("t2");
    expect(watching).toEqual(["threads"]);
  });

  test("a refusal stays with the run that was applied", () => {
    const { threads, topics, headers, calls } = setup();
    topics.get("threads")!({
      t1: run({ status: "proposed", changes: 1 }),
      t2: run({ runId: "r2", label: "Validate progress", status: "proposed", changes: 1 }),
    });
    threads.show("t1");
    threads.apply();
    expect(headers.at(-1)?.apply).toBe("Applying…");
    threads.show("t2");
    calls[0]!.done("Nope");
    expect(headers.at(-1)).toMatchObject({
      title: "Validate progress",
      apply: "Apply",
      problem: "",
    });
    threads.show("t1");
    expect(headers.at(-1)?.problem).toBe("Nope");
  });

  test("an apply answered after the planner went leaves the header alone", () => {
    const { threads, topics, headers, calls } = setup();
    topics.get("threads")!({ t1: run({ status: "proposed", changes: 1 }) });
    threads.show("t1");
    threads.apply();
    const count = headers.length;
    threads.dispose();
    calls[0]!.done("Nope");
    expect(headers.length).toBe(count);
  });
});
