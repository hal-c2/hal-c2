// features/providers/opencode.feature on the terminal client: OpenCode's questions and its
// to-do list, as the MC projects them (apps/server-ex/test/steps/providers/opencode_steps.exs),
// through the client's own adapter.
import { expect } from "bun:test";

import type { TuiPlanStatusState } from "../../../src/host/features/plans.ts";
import { step } from "../../steps.ts";
import { objectRows } from "../design.ts";
import { hostState, recorded, settle } from "../threadWorld.ts";
import {
  NOW_MS,
  addItem,
  setItem,
  setRequest,
  settleRun,
  startRun,
  time,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { findObject, pressKey, snapshot, typeText } from "../world.ts";

interface OpenCodeWorld extends TurnWorld {
  /** How "the user answers it" goes in this scenario (timeline-subagents.steps.ts). */
  answerIt?: () => Promise<void>;
}

const REQUEST = "runtime-request:opencode:q1";
const QUESTION_ITEM = "question-1";

/** The MC's question: a pending request and its waiting item, closed once it is answered. */
async function ask(ctx: OpenCodeWorld, question: Record<string, unknown>, options: string[]) {
  await addItem(ctx, "user_input_request", {
    id: QUESTION_ITEM,
    requestId: REQUEST,
    status: "waiting",
    questions: [
      { id: "q0", ...question, options: options.map((label) => ({ label, description: label })) },
    ],
  });
  ctx.respond!.respondUserInput = async () => {
    await setRequest(ctx, REQUEST, { status: "resolved", resolvedAt: time(NOW_MS) });
    await setItem(ctx, QUESTION_ITEM, { status: "completed" });
  };
}

const picked = (ctx: OpenCodeWorld): string[] =>
  hostState(ctx, "userInput")
    .options.filter((option: { selected: boolean }) => option.selected)
    .map((option: { label: string }) => option.label);

/** Move to an option with the arrow keys. */
async function highlight(ctx: OpenCodeWorld, label: string) {
  const current = () =>
    hostState(ctx, "userInput").options.find(
      (option: { highlighted: boolean }) => option.highlighted,
    )?.label;
  for (let presses = 0; presses < 5 && current() !== label; presses += 1) {
    await pressKey(ctx, "Down");
  }
  expect(current()).toBe(label);
}

// --- a question that takes only its options (upstream #20882) ---------------------------------

step(
  "OpenCode asks a question that allows several answers and no typed answer",
  async (ctx: OpenCodeWorld) => {
    await startRun(ctx, 30);
    await ask(
      ctx,
      {
        header: "Checks",
        question: "Which checks should it run?",
        multiSelect: true,
        allowCustomAnswer: false,
      },
      ["Lint", "Types", "Tests"],
    );
    ctx.answerIt = async () => {
      // What the user types goes nowhere, and Enter alone answers nothing.
      await typeText(ctx, "all");
      await pressKey(ctx, "Enter");
      await settle();
      expect(recorded(ctx, "respondUserInput")).toEqual([]);
      expect(hostState(ctx, "status").text).toBe("Pick an option first.");
      for (const label of ["Lint", "Tests"]) {
        await highlight(ctx, label);
        await pressKey(ctx, "Space");
      }
      expect(picked(ctx)).toEqual(["Lint", "Tests"]);
      const screen = await snapshot(ctx);
      expect(screen).toContain("Which checks should it run?");
      expect(screen).not.toContain("type your own");
      expect(findObject(ctx, "userInputAnswer").get("visible")).toBe(false);
      await pressKey(ctx, "Enter");
      await settle();
    };
  },
);

step("several options can be picked", (ctx: OpenCodeWorld) => {
  expect(recorded(ctx, "respondUserInput")).toEqual([["t1", REQUEST, { q0: ["Lint", "Tests"] }]]);
});

step("no typed answer is offered", async (ctx: OpenCodeWorld) => {
  // The same question open to typed answers does offer the field: only the flag hides it.
  const item = (await turns(ctx)).items.find((entry) => entry.id === QUESTION_ITEM)!;
  const [question] = item.questions as ReadonlyArray<Record<string, unknown>>;
  const offered = async (allowCustomAnswer: boolean) => {
    await setItem(ctx, QUESTION_ITEM, {
      status: "waiting",
      questions: [{ ...question, allowCustomAnswer }],
    });
    await setRequest(ctx, REQUEST, { status: "pending", resolvedAt: null });
    expect(hostState(ctx, "mode")).toBe("userInput");
    return findObject(ctx, "userInputAnswer").get("visible");
  };
  expect(await offered(true)).toBe(true);
  expect(await snapshot(ctx)).toContain("type your own");
  expect(await offered(false)).toBe(false);
  expect(await snapshot(ctx)).toContain("pick an option above, then Enter to submit");
});

// --- a question asked in a turn OpenCode started itself (upstream #32434) ---------------------

step(
  "OpenCode started a turn on its own, without a message from the user",
  async (ctx: OpenCodeWorld) => {
    // The MC adds no run for it: the thread's last run stays the finished one.
    await startRun(ctx, 60);
    await addItem(ctx, "assistant_message", { text: "Built." });
    await settleRun(ctx, "completed", 20);
    expect(hostState(ctx, "timeline").working).toBeNull();
  },
);

step("it asks the user a question in that turn", async (ctx: OpenCodeWorld) => {
  await ask(ctx, { header: "Database", question: "Which database should it use?" }, [
    "SQLite",
    "Postgres",
  ]);
  expect((await turns(ctx)).runs.map((run) => run.status)).toEqual(["completed"]);
});

step("the question is shown and can be answered", async (ctx: OpenCodeWorld) => {
  expect(findObject(ctx, "pendingUserInput").get("visible")).toBe(true);
  expect(await snapshot(ctx)).toContain("Which database should it use?");
  await highlight(ctx, "Postgres");
  await pressKey(ctx, "Enter");
  await settle();
  expect(recorded(ctx, "respondUserInput")).toEqual([["t1", REQUEST, { q0: "Postgres" }]]);
  expect(findObject(ctx, "pendingUserInput").get("visible")).toBe(false);
});

// --- its to-do list (upstream 71a1c49b75a209284ea24617e6a4b0cc339390e7) -----------------------

type Todo = readonly [text: string, status: "pending" | "running" | "completed"];

/** The run's list, as `TurnWriter.write_todo/4` keeps it: a newer one replaces the unfinished. */
export async function writeTodos(ctx: TurnWorld, todos: ReadonlyArray<Todo>, driver = "opencode") {
  const fixture = await turns(ctx);
  const runId = fixture.runs.at(-1)!.id;
  const planId = `plan:${driver}:acp-plan:${String(runId)}`;
  const steps = todos.map(([text, status], index) => ({ id: `step-${index}`, text, status }));
  for (const plan of fixture.plans) if (plan.status === "active") plan.status = "superseded";
  fixture.plans.push({
    id: planId,
    kind: "todo_list",
    threadId: ctx.thread!.id,
    runId,
    nodeId: null,
    status: todos.every(([, status]) => status === "completed") ? "completed" : "active",
    steps,
  });
  await addItem(ctx, "todo_list", { planId, steps });
}

export const planRows = async (ctx: TurnWorld) =>
  (await objectRows(ctx, "planStatus")).map((row) => row.trim());

step("OpenCode's to-do list is shown in the thread", async (ctx: OpenCodeWorld) => {
  await startRun(ctx, 60);
  await writeTodos(ctx, [
    ["Read the code", "running"],
    ["Write the test", "pending"],
  ]);
  expect(await planRows(ctx)).toEqual(["◆ Plan · 0/2 done", "⟳ Read the code", "○ Write the test"]);
  await settleRun(ctx, "completed", 10);
});

step("the MC reconnects to OpenCode", async (ctx: OpenCodeWorld) => {
  ctx.fake!.emitConnection("reconnecting");
  await settle();
  ctx.fake!.emitConnection("connected");
  await startRun(ctx, 40);
  // Until OpenCode reports again, the list is the one from before.
  expect(await planRows(ctx)).toContain("⟳ Read the code");
  await writeTodos(ctx, [
    ["Read the code", "completed"],
    ["Write the test", "running"],
  ]);
});

step("the list shows OpenCode's latest to-dos", async (ctx: OpenCodeWorld) => {
  expect(await planRows(ctx)).toEqual(["◆ Plan · 1/2 done", "✓ Read the code", "⟳ Write the test"]);
  await settleRun(ctx, "completed", 10);
});

export const noList = async (ctx: TurnWorld) => {
  expect(ctx.host!.state.get("planStatus") as TuiPlanStatusState | null).toBeNull();
  expect(findObject(ctx, "planStatus").get("visible")).toBe(false);
  const screen = await snapshot(ctx);
  expect(screen).not.toContain("Write the test");
  expect(screen).not.toContain("done");
};

step("when OpenCode clears its to-dos the list is cleared", async (ctx: OpenCodeWorld) => {
  await startRun(ctx, 20);
  await writeTodos(ctx, []);
  await noList(ctx);
  await settleRun(ctx, "completed", 5);
});

step("a failed to-do update is shown as a failed tool call", async (ctx: OpenCodeWorld) => {
  await startRun(ctx, 10);
  await addItem(ctx, "dynamic_tool", {
    status: "failed",
    toolName: "todowrite",
    title: "todowrite",
    input: { todos: [{ content: "Ship it", status: "pending" }] },
    output: "Disk is full",
  });
  const row = (await snapshot(ctx)).split("\n").find((line) => line.includes("todowrite"));
  expect(row).toContain("✗");
  await noList(ctx);
});
