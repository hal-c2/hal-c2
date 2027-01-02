import { describe, expect, it } from "bun:test";

import type {
  OrchestrationV2Subagent,
  OrchestrationV2SubagentWorkflow,
  OrchestrationV2TurnItem,
} from "@hal-c2/contracts";
import * as DateTime from "effect/DateTime";

import {
  awaitedWorkers,
  namedBackgroundTasks,
  onePerWorker,
  phaseCounts,
  resumedNotification,
  subagentStop,
  workedMs,
  type WorkedTimes,
  workflowMembers,
  subagentPreview,
  withSubagentsOfRows,
} from "./subagents.ts";

const agent = (over: Record<string, unknown>) =>
  ({
    id: "task-1",
    childThreadId: "child-1",
    origin: "app_owned",
    driver: "claudeAgent",
    nativeTaskRef: null,
    runId: "run-1",
    title: "Reader",
    status: "running",
    ...over,
  }) as unknown as OrchestrationV2Subagent;

const item = (over: Record<string, unknown>) => over as unknown as OrchestrationV2TurnItem;

const at = (seconds: number) => new Date(Date.UTC(2026, 11, 28, 10, 0, seconds)).toISOString();

describe("withSubagentsOfRows", () => {
  const row = (id: string, fields: object = {}) => ({
    type: "subagent",
    subagentId: id,
    origin: "provider_native",
    runId: "run-1",
    status: "running",
    title: id,
    ...fields,
  });
  const listed = (turnItems: ReadonlyArray<object>) =>
    withSubagentsOfRows({
      runs: [
        { id: "run-1", status: "completed" },
        { id: "run-2", status: "rolled_back" },
      ],
      subagents: [{ id: "recorded", title: "The record" }],
      turnItems,
    } as unknown as Parameters<typeof withSubagentsOfRows>[0]).subagents.map(({ title }) => title);

  it("lists a provider's subagent the MC keeps only a row for, after the recorded ones", () => {
    expect(listed([row("scout"), row("recorded"), { type: "reasoning" }])).toEqual([
      "The record",
      "scout",
    ]);
  });

  it("lists a subagent with several rows once, as its latest row has it", () => {
    const again = row("scout", { title: "scout again", status: "completed" });
    expect(listed([row("scout"), row("other"), again])).toEqual([
      "The record",
      "scout again",
      "other",
    ]);
    // A rewound row is no news of it.
    expect(listed([row("scout"), row("scout", { title: "gone", runId: "run-2" })])).toEqual([
      "The record",
      "scout",
    ]);
  });

  it("leaves out a task of HAL-C2's own and the row of a rewound turn", () => {
    expect(listed([row("task", { origin: "app_owned" }), row("gone", { runId: "run-2" })])).toEqual(
      ["The record"],
    );
  });
});

describe("onePerWorker", () => {
  const ids = (...tasks: ReadonlyArray<OrchestrationV2Subagent>) =>
    onePerWorker(tasks).map((task) => String(task.id));

  it("lists a worker by its task at work, wherever that task was recorded", () => {
    const working = agent({ id: "follow-up" });
    const ended = agent({ id: "first", status: "completed" });
    expect(ids(ended, working)).toEqual(["follow-up"]);
    expect(ids(working, ended)).toEqual(["follow-up"]);
  });

  it("lists a worker whose tasks all ended by the last one", () => {
    expect(
      ids(
        agent({ id: "first", status: "failed" }),
        agent({ id: "follow-up", status: "completed" }),
      ),
    ).toEqual(["follow-up"]);
  });

  it("keeps subagents that have no thread to tell them apart", () => {
    expect(
      ids(agent({ id: "a", childThreadId: null }), agent({ id: "b", childThreadId: null })),
    ).toEqual(["a", "b"]);
  });
});

describe("workedMs", () => {
  const worked = (over: Partial<WorkedTimes>) =>
    workedMs(
      { status: "running", startedAt: at(0), completedAt: null, updatedAt: at(5), ...over },
      Date.parse(at(60)),
    );

  it("runs until now while at work, and until its end after that", () => {
    expect(worked({})).toBe(60_000);
    expect(worked({ status: "completed", completedAt: at(20) })).toBe(20_000);
    // One that ended without saying when was last heard from at its update.
    expect(worked({ status: "interrupted" })).toBe(5_000);
  });

  it("leaves out the time between an end and a resume", () => {
    expect(worked({ resumedAt: at(50), workedSpans: [{ from: at(0), to: at(20) }] })).toBe(30_000);
  });

  it("says nothing for one still queued or without a start", () => {
    expect(worked({ status: "pending" })).toBeNull();
    expect(worked({ startedAt: null })).toBeNull();
  });

  it("is never negative when the machines' clocks disagree", () => {
    expect(worked({ startedAt: at(90) })).toBe(0);
  });
});

describe("resumedNotification", () => {
  const failed = {
    type: "notification",
    source: { kind: "delegated_task", taskIds: ["task-1"] },
    outcome: "failed",
    workerTitle: "Reader",
    workerThreadId: "child-1",
  };
  const resumed = (
    subagents: ReadonlyArray<OrchestrationV2Subagent>,
    notification: Record<string, unknown> = {},
    turnItems: ReadonlyArray<OrchestrationV2TurnItem> = [],
  ) => resumedNotification(item({ ...failed, ...notification }) as never, { subagents, turnItems });

  it("says a failed worker is at work again, by its own task or a follow-up", () => {
    const row = { title: "Reader", state: "working", childThreadId: "child-1" };
    expect(resumed([agent({})])).toMatchObject(row);
    expect(
      resumed([agent({ status: "failed" }), agent({ id: "follow-up", progress: "Reading" })]),
    ).toMatchObject({ ...row, detail: "Reading" });
  });

  it("says what the worker waits on when its row does", () => {
    expect(
      resumed([agent({ status: "waiting" })], {}, [
        item({ type: "subagent", subagentId: "task-1", status: "waiting", waitingOn: "approval" }),
      ])?.state,
    ).toBe("approval");
  });

  it("lets the news stand while the worker is ended, or when another one works", () => {
    expect(resumed([agent({ status: "failed" })])).toBeNull();
    expect(
      resumed([agent({ status: "failed" }), agent({ id: "other", childThreadId: "child-2" })]),
    ).toBeNull();
  });

  it("never changes the news of a result", () => {
    expect(resumed([agent({})], { outcome: "completed" })).toBeNull();
  });
});

describe("subagentStop", () => {
  const native = { origin: "provider_native", nativeTaskRef: { nativeId: "toolu_1" } };

  it("stops an app-owned subagent by its own thread", () => {
    expect(subagentStop(agent({}))).toEqual({ kind: "thread", threadId: "child-1" });
    expect(subagentStop(agent({ childThreadId: null }))).toBeNull();
  });

  it("stops one task of Claude's run, and of no other provider's", () => {
    expect(subagentStop(agent(native))).toEqual({ kind: "task", runId: "run-1" });
    expect(subagentStop(agent({ ...native, driver: "codex" }))).toBeNull();
    expect(subagentStop(agent({ ...native, nativeTaskRef: null }))).toBeNull();
    expect(subagentStop(agent({ ...native, runId: null }))).toBeNull();
  });
});

describe("a workflow", () => {
  const workflow = {
    phases: [
      { index: 2, title: "Verify" },
      { index: 1, title: "Find" },
    ],
    agents: [
      { index: 3, label: "check", state: "queued", phaseIndex: 2, queuedAt: 1_000 },
      { index: 2, label: "b", state: "failed", phaseIndex: 1 },
      {
        index: 1,
        label: "a",
        state: "running",
        phaseIndex: 1,
        queuedAt: 1_000,
        startedAt: 4_000,
      },
    ],
  } as unknown as OrchestrationV2SubagentWorkflow;

  it("counts the members of each phase that ended, in the order of the phases", () => {
    expect(phaseCounts(workflow)).toBe("Find 1/2 · Verify 0/1");
    expect(phaseCounts({ ...workflow, phases: [] })).toBe("Members 1/3");
    expect(phaseCounts({ phases: [], agents: [] })).toBe("");
  });

  it("lists its members by phase, with the wait of those that started", () => {
    const members = workflowMembers({
      id: "flow",
      driver: "claudeAgent",
      updatedAt: at(0),
      workflow,
    });
    expect(
      members.map(({ title, status, member }) => [title, status, member.phase, member.waitedMs]),
    ).toEqual([
      ["a", "running", "Find", 3_000],
      ["b", "failed", "Find", null],
      ["check", "pending", "Verify", null],
    ]);
    expect(members.every((member) => member.stop === null)).toBe(true);
  });
});

describe("the subagents behind background work", () => {
  const first = agent({ id: "first", status: "completed" });
  const followUp = agent({ id: "follow-up" });
  const native = agent({
    id: "native",
    childThreadId: null,
    nativeTaskRef: { nativeId: "toolu_1" },
  });
  const subagents = [first, followUp, native];
  const turnItems = [item({ id: "row-1", type: "subagent", subagentId: "first" })];
  const named = (...taskIds: ReadonlyArray<string>) =>
    namedBackgroundTasks(
      taskIds.map((taskId) => ({ taskId })),
      { subagents, turnItems },
    );

  it("finds one by its row or the provider's id, as the worker listed now", () => {
    expect(named("row-1", "toolu_1", "dev").map((task) => task.subagentId)).toEqual([
      "follow-up",
      "native",
      undefined,
    ]);
  });

  it("have the launch of anything else, without the control characters an agent wrote", () => {
    const launch = item({
      id: "call-1",
      type: "dynamic_tool",
      toolName: "Monitor",
      input: { command: "tail -f \u001b[2Jlog" },
      nativeItemRef: { nativeId: "toolu_9" },
      startedAt: DateTime.makeUnsafe("2026-12-28T10:00:00.000Z"),
    });
    const [task] = namedBackgroundTasks(
      [{ taskId: "toolu_9", taskType: "monitor", description: "Watch\u001b[2J it" }],
      { subagents, turnItems: [launch] },
    );
    expect(task).toMatchObject({ launchId: "call-1", startedAt: "2026-12-28T10:00:00.000Z" });
    expect(`${task!.description}${task!.command}`).not.toContain("\u001b");
    expect(task!.command).toContain("tail -f ");
  });

  it("say what a command printed and which listed subagent started it", () => {
    const command = (fields: object) =>
      item({
        id: "call-1",
        type: "command_execution",
        input: "npm run dev",
        parentItemId: "row-1",
        ...fields,
      });
    const known = (fields: object) =>
      namedBackgroundTasks([{ taskId: "call-1" }], {
        subagents,
        turnItems: [...turnItems, command(fields)],
      })[0];
    expect(known({ outputSize: 12 })).toMatchObject({ printed: true, startedBy: "follow-up" });
    for (const fields of [{ outputSize: 0 }, {}]) expect(known(fields)!.printed).toBeUndefined();
    for (const parentItemId of [null, "gone"])
      expect(known({ parentItemId })!.startedBy).toBeUndefined();
  });

  it("are what the turn waits on only when nothing else is", () => {
    expect(awaitedWorkers(named("row-1", "toolu_1"), subagents)).toEqual([followUp, native]);
    expect(awaitedWorkers(named("row-1", "row-1"), subagents)).toEqual([followUp]);
    expect(awaitedWorkers(named("row-1", "dev"), subagents)).toBeNull();
    expect(awaitedWorkers([], subagents)).toBeNull();
  });
});

describe("subagentPreview", () => {
  it.each([
    ["![screenshot](screenshots/shot.png) Verified", "screenshot Verified"],
    ["![](shot.png) Verified", "Verified"],
    ["[docs](https://en.wikipedia.org/wiki/T3_(protocol))", "docs"],
    ["[report](outputs/report%20(final).md)", "report"],
    ["[report](outputs/report\\(final.md)", "report"],
    ["[![build](badge.svg)](https://ci.example/run(1)) passed", "build passed"],
    ["- Added `tax()`\n- Fixed\tthe  total", "Added tax() Fixed the total"],
    // Code is no link, and a link still being written is what it is so far.
    ["`calls[0](event)` throws", "calls[0](event) throws"],
    ["See [docs](https://exam", "See [docs](https://exam"],
    ["Child task ended with status failed", ""],
    [null, ""],
  ])("reads %j as %j", (report, words) => {
    expect(subagentPreview(report)).toBe(words);
  });

  it("reads only the start of a long report, and no half of a character", () => {
    expect(subagentPreview("[".repeat(200_000))).toHaveLength(2_000);
    expect(subagentPreview(`${"a".repeat(1_999)}😀`)).toBe("a".repeat(1_999));
  });
});
