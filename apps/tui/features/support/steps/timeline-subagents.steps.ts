// features/timeline/plans-and-subagents.feature: moving between a subagent's
// thread and its parent, and a message another agent sent. The subagent's
// thread is in the thread list with its lineage, as the MC lists it.
import { expect } from "bun:test";

import type { OrchestrationV2ShellSnapshot } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import { thread as baseThread } from "../fakeClient.ts";
import * as DateTime from "effect/DateTime";

import { presentTuiShell } from "../../../src/orchestrationV2Adapter.ts";
import { listedTitles } from "../threadUi.ts";
import { clickObject, findObject, pressKey, snapshot } from "../world.ts";
import { clickText, hostState, plain, recorded, settle } from "../threadWorld.ts";
import {
  addCommand,
  addItem,
  lastOf,
  linesOf,
  mcThreadRow,
  NOW_MS,
  setItem,
  setRequest,
  settleRun,
  shownItems,
  startRun,
  sync,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";

const time = (ms: number) => DateTime.makeUnsafe(new Date(ms));

export const CHILD = { id: "thread-child", title: "Tax tests" };

/** The MC lists the subagents' threads under their parent. */
export async function listChildThread(ctx: TurnWorld, children = [CHILD]) {
  await turns(ctx);
  const current = ctx.fake!.latestShell();
  const parent = current.threads[0]!;
  ctx.fake!.emitShell({
    ...current,
    threads: [
      ...current.threads,
      ...children.map((child) => ({
        ...parent,
        ...child,
        lineage: {
          rootThreadId: parent.id,
          parentThreadId: parent.id,
          relationshipToParent: "subagent",
        },
      })),
    ],
  } as never);
  // What each subagent's own thread holds, for when it is opened.
  for (const child of children) ctx.fake!.emitThread({ ...baseThread(), ...child } as never);
  await settle();
}

const openThreadId = (ctx: TurnWorld) => hostState(ctx, "page").threadId as string;

// --- a subagent and its parent ---------------------------------------------------------

step("the agent has a subagent", async (ctx: TurnWorld) => {
  await listChildThread(ctx);
  await startRun(ctx);
  await addItem(ctx, "subagent", {
    subagentId: "task-1",
    origin: "app_owned",
    driver: "codex",
    providerInstanceId: "codex",
    childThreadId: CHILD.id,
    title: CHILD.title,
    prompt: "write the tax tests",
    result: null,
    status: "running",
  });
});

step("the user opens the subagent's thread", async (ctx: TurnWorld) => {
  await clickText(ctx, CHILD.title);
  await settle();
  expect(openThreadId(ctx)).toBe(CHILD.id);
});

step("the thread says it is a subagent of the parent", async (ctx: TurnWorld) => {
  const [first] = shownItems(ctx);
  expect(first).toMatchObject({ kind: "lineage" });
  expect(linesOf(first!)).toEqual(["↳ Subagent of Thread one"]);
  expect(await snapshot(ctx)).toContain("↳ Subagent of Thread one");
});

step("the user opens the parent thread", async (ctx: TurnWorld) => {
  await clickText(ctx, "Subagent of Thread one");
  await settle();
});

step("the parent thread is shown", async (ctx: TurnWorld) => {
  expect(openThreadId(ctx)).toBe("t1");
  expect(hostState(ctx, "page").title).toBe("Thread one");
  // The parent's timeline is back, with the subagent's row and no lineage line.
  expect(shownItems(ctx).some((item) => item.kind === "lineage")).toBe(false);
  expect(await snapshot(ctx)).toContain("write the tax tests");
});

// --- a message from another agent ------------------------------------------------------

step("a subagent sent a message to its parent", async (ctx: TurnWorld) => {
  await listChildThread(ctx);
  await startRun(ctx);
  // The MC records the sending thread on the message (createdBy "agent", senderThreadId).
  const fixture = await turns(ctx);
  Object.assign(fixture.messages.at(-1)!, {
    text: "12 tests added",
    createdBy: "agent",
    senderThreadId: CHILD.id,
  });
  await sync(ctx);
});

step("the user reads the message in the parent thread", async (ctx: TurnWorld) => {
  expect(openThreadId(ctx)).toBe("t1");
  expect(await snapshot(ctx)).toContain("12 tests added");
});

step("it says which thread it came from", async (ctx: TurnWorld) => {
  const bubble = shownItems(ctx).find((item) => item.kind === "message")!;
  // One line, as every message another agent sent.
  expect(linesOf(bubble)).toEqual([`▸ ${CHILD.title} · 12 tests added`]);
  expect(await snapshot(ctx)).toContain(`▸ ${CHILD.title} · 12 tests added`);
});

step("the user can open that thread", async (ctx: TurnWorld) => {
  await clickText(ctx, `▸ ${CHILD.title}`);
  await clickText(ctx, "Open thread");
  await settle();
  expect(openThreadId(ctx)).toBe(CHILD.id);
  expect(hostState(ctx, "page").title).toBe(CHILD.title);
});

// --- what the MC sent the agent for itself ---------------------------------------------

/** A run the MC started for the agent: its message carries the notification its item shows. */
export async function startNotifiedRun(ctx: TurnWorld, text: string, notification: object) {
  const run = await startRun(ctx);
  const fixture = await turns(ctx);
  Object.assign(fixture.messages.at(-1)!, { text, notification });
  await addItem(ctx, "notification", { id: `turn-item:user:message:${run}`, ...notification });
}

step("a task the agent delegated as {string} finished", async (ctx: TurnWorld, title: string) => {
  await listChildThread(ctx);
  // delegation.ex: the agent reads the envelope, the timeline the notification.
  await startNotifiedRun(
    ctx,
    `<delegated_task_result taskId="task-1" title="${title}" status="completed" childThreadId="${CHILD.id}">\n12 tests added\n</delegated_task_result>`,
    {
      source: { kind: "delegated_task", taskIds: ["task-1"] },
      outcome: "completed",
      summary: `${title} finished`,
    },
  );
  const fixture = await turns(ctx);
  Object.assign(fixture.messages.at(-1)!, {
    createdBy: "system",
    creationSource: "server",
    delegatedCompletion: { taskId: "task-1", status: "completed" },
  });
  await sync(ctx);
});

step(
  "a task the agent delegated as {string} finished with {string}",
  async (ctx: TurnWorld, title: string, result: string) => {
    await listChildThread(ctx);
    // delegation.ex: the notification names the worker and carries its result.
    await startNotifiedRun(
      ctx,
      `<delegated_task_result taskId="task-1">\n${result}\n</delegated_task_result>`,
      {
        source: { kind: "delegated_task", taskIds: ["task-1"] },
        outcome: "completed",
        summary: `${title} finished`,
        workerThreadId: CHILD.id,
        workerTitle: title,
        detail: result,
      },
    );
  },
);

// The agent carried on, so the worker's result waits as a queued run (delegation.ex).
step("the agent delegated a task and chose to carry on", async (ctx: TurnWorld) => {
  await listChildThread(ctx);
});

step("the subagent finishes with {string}", async (ctx: TurnWorld, result: string) => {
  const run = await startRun(ctx, 0, "queued");
  const fixture = await turns(ctx);
  const message = fixture.messages.at(-1)!;
  Object.assign(message, {
    text: `<delegated_task_result taskId="task-1">\n${result}\n</delegated_task_result>`,
    createdBy: "system",
    creationSource: "server",
    notification: {
      source: { kind: "delegated_task", taskIds: ["task-1"] },
      outcome: "completed",
      summary: `${CHILD.title} finished`,
      workerThreadId: CHILD.id,
      workerTitle: CHILD.title,
      detail: result,
    },
  });
  Object.assign(
    fixture.runs.find((candidate) => candidate.id === run)!,
    { queuePosition: 1 },
  );
  await sync(ctx);
});

step("the user looks at the result waiting to wake the parent", async (ctx: TurnWorld) => {
  await settle();
  expect(await snapshot(ctx)).toContain("waiting to wake the agent");
});

step("it names the worker", async (ctx: TurnWorld) => {
  const row = shownItems(ctx)
    .flatMap(linesOf)
    .find((line) => line.includes("waiting to wake the agent"));
  expect(row).toContain(`${CHILD.title} finished`);
  expect(await snapshot(ctx)).toContain(`${CHILD.title} finished`);
});

step("the user can open the worker's thread from it", async (ctx: TurnWorld) => {
  await clickText(ctx, `${CHILD.title} finished`);
  await settle();
  expect(openThreadId(ctx)).toBe(CHILD.id);
});

step("the worker's notification reads {string}", async (ctx: TurnWorld, text: string) => {
  expect(
    shownItems(ctx)
      .flatMap(linesOf)
      .some((line) => line.includes(text)),
  ).toBe(true);
  expect(await snapshot(ctx)).toContain(text);
});

step("the notification links to the worker's thread", async (ctx: TurnWorld) => {
  await clickText(ctx, `${CHILD.title} finished`);
  await settle();
  expect(openThreadId(ctx)).toBe(CHILD.id);
});

step("the worker's notification previews {string}", async (ctx: TurnWorld, text: string) => {
  expect(
    shownItems(ctx)
      .flatMap(linesOf)
      .some((line) => line.includes(`${CHILD.title} finished`) && line.includes(text)),
  ).toBe(true);
});

step("the agent's background work woke it up", async (ctx: TurnWorld) => {
  // claude/thread_runtime.ex wake.
  await startNotifiedRun(ctx, "Background task completed.", {
    source: { kind: "background_task" },
    outcome: "updated",
    summary: "Background activity updated",
  });
  const fixture = await turns(ctx);
  Object.assign(fixture.messages.at(-1)!, { createdBy: "agent", creationSource: "provider" });
  await sync(ctx);
});

step(
  "a pull request the thread owns woke its agent because its checks failed",
  async (ctx: TurnWorld) => {
    // pull_requests/wakes.ex wake.
    await startNotifiedRun(ctx, "Pull request acme/app#12 needs your attention.", {
      source: { kind: "pull_request", pullRequests: ["github.com/acme/app#12"] },
      outcome: "failed",
      summary: "acme/app#12: checks failing",
    });
    const fixture = await turns(ctx);
    Object.assign(fixture.messages.at(-1)!, { createdBy: "system", creationSource: "server" });
    await sync(ctx);
  },
);

// --- what a thread stored as a user message --------------------------------------------

/** A run whose user message is all a thread kept: no notification, no older marks. */
async function startStoredRun(ctx: TurnWorld, text: string, fields: Record<string, unknown>) {
  await startRun(ctx);
  const fixture = await turns(ctx);
  Object.assign(fixture.messages.at(-1)!, { text, ...fields });
  await sync(ctx);
}

step(
  "a thread stored the failed result of the delegated task {string} as a user message",
  async (ctx: TurnWorld, title: string) => {
    await listChildThread(ctx);
    await startStoredRun(
      ctx,
      `<delegated_task_result taskId="task-1" title="${title}" status="failed" childThreadId="${CHILD.id}">\nThe tax tests do not compile\n</delegated_task_result>`,
      { createdBy: "system", creationSource: "server" },
    );
  },
);

step("a thread stored the agent's own wake-up as a user message", async (ctx: TurnWorld) => {
  await startStoredRun(ctx, "Background task completed.", {
    createdBy: "agent",
    creationSource: "provider",
  });
});

// --- a subagent's latest word ----------------------------------------------------------

/** The subagent's row, opening the work group it sits in when that is closed. */
export async function subagentRow(ctx: TurnWorld) {
  const find = () =>
    lastOf(ctx, "work")
      .lines.map((line) => plain(line.text))
      .find((line) => line.includes(CHILD.title));
  if (find()) return find();
  const summary = linesOf(lastOf(ctx, "work"))[0]!;
  if (summary.startsWith("▸ ")) await clickText(ctx, summary.slice(2));
  else if (linesOf(lastOf(ctx, "work")).some((line) => line.includes("previous tool call")))
    await clickText(ctx, "previous tool call");
  return find();
}

export const SUBAGENT = {
  subagentId: "task-1",
  origin: "app_owned",
  driver: "codex",
  providerInstanceId: "codex",
  childThreadId: CHILD.id,
  title: CHILD.title,
  prompt: "write the tax tests",
};

step(
  "a subagent that reported {string} and then finished with {string}",
  async (ctx: TurnWorld, progress: string, result: string) => {
    await startRun(ctx);
    await addItem(ctx, "subagent", { ...SUBAGENT, status: "completed", progress, result });
  },
);

step(
  "a subagent that is still working after reporting {string}",
  async (ctx: TurnWorld, progress: string) => {
    await startRun(ctx);
    await addItem(ctx, "subagent", { ...SUBAGENT, status: "running", progress, result: null });
  },
);

step("the subagent's row reads {string}", async (ctx: TurnWorld, text: string) => {
  const row = await subagentRow(ctx);
  if (!row) throw new Error("the timeline shows no subagent");
  // The row's detail is the subagent's latest word, and nothing older.
  expect(row).toEndWith(text);
  expect(row).not.toContain(text === "12 tests added" ? "Reading the tax code" : "12 tests added");
  expect(await snapshot(ctx)).toContain(text);
});

// --- a subagent's work in the parent ---------------------------------------------------

step(
  "a subagent returned its result while background work it started is still running",
  async (ctx: TurnWorld) => {
    await startRun(ctx, 60);
    await addItem(ctx, "subagent", {
      ...SUBAGENT,
      status: "completed",
      result: "Dev server started",
    });
    await settleRun(ctx, "completed", 30);
    // The command the subagent started outlives the turn.
    await addItem(ctx, "command_execution", {
      id: "call-dev",
      status: "running",
      input: "npm run dev",
      output: "",
    });
  },
);

step("the user looks at the parent thread", async (ctx: TurnWorld) => {
  expect(openThreadId(ctx)).toBe("t1");
  // The settled turn folds its work behind how long it took; the user opens it.
  const fold = shownItems(ctx).findLast((item) => item.kind === "fold");
  const label = fold ? linesOf(fold)[0]! : "";
  if (label.startsWith("▸ ")) await clickText(ctx, label.slice(2));
});

step("the subagent's result is shown", async (ctx: TurnWorld) => {
  const row = await subagentRow(ctx);
  expect(row).toContain("Completed");
  expect(row).toContain("Dev server started");
  expect(await snapshot(ctx)).toContain("Dev server started");
});

step("its background work is still shown as running", async (ctx: TurnWorld) => {
  expect(ctx.thread!.latestTurn?.state).toBe("completed");
  // With how long it has run, from the launch the subagent's own items hold.
  expect(linesOf(lastOf(ctx, "background"))).toEqual(["● Running: npm run dev · 59s"]);
  expect(await snapshot(ctx)).toContain("Running: npm run dev");
});

step("a subagent asks for approval to run a command", async (ctx: TurnWorld) => {
  await listChildThread(ctx);
  await startRun(ctx);
  await addItem(ctx, "subagent", { ...SUBAGENT, status: "waiting", result: null });
  // The MC raises the subagent's request on the parent's stream (delegation.ex).
  await addItem(ctx, "approval_request", {
    id: "approval-1",
    requestId: "request-1",
    requestKind: "command",
    prompt: "Bash: npm test",
    status: "waiting",
  });
});

step("the approval is listed there", async (ctx: TurnWorld) => {
  expect(hostState(ctx, "approvals")).toMatchObject({ count: 1, canRespond: true });
  expect(findObject(ctx, "approvals").get("visible")).toBe(true);
  const screen = await snapshot(ctx);
  expect(screen).toContain("Approval required");
  expect(screen).toContain("npm test");
});

/** The MC's answer to an approval, which the TUI does not wait for: steps wait for it. */
let answering: Promise<void> = Promise.resolve();
const answerWith = (ctx: TurnWorld, answer: (requestId: string) => Promise<void>) => {
  ctx.respond!.approve = (_thread, requestId) => {
    answering = answer(String(requestId));
    return answering;
  };
};

interface AnsweringWorld extends TurnWorld {
  /** Set by a scenario whose "it" is a question of its own (opencode-turns.steps.ts). */
  answerIt?: () => Promise<void>;
}

step("the user answers it", async (ctx: AnsweringWorld) => {
  if (ctx.answerIt) return ctx.answerIt();
  // The MC hands the answer to the subagent and closes the request.
  answerWith(ctx, async (requestId) => {
    await setRequest(ctx, requestId, { status: "resolved", resolvedAt: time(NOW_MS) });
    await setItem(ctx, "approval-1", { status: "completed" });
    await setItem(
      ctx,
      (await turns(ctx)).items.find((item) => item.type === "subagent")!.id as string,
      {
        status: "running",
      },
    );
  });
  await pressKey(ctx, "Ctrl+A");
  await answering;
  await settle();
});

step("the subagent continues with the answer", async (ctx: TurnWorld) => {
  expect(recorded(ctx, "approve")).toEqual([["t1", "request-1", "accept"]]);
  expect(hostState(ctx, "approvals").count).toBe(0);
  const row = await subagentRow(ctx);
  expect(row).toContain("Working");
  expect(await snapshot(ctx)).not.toContain("Approval required");
});

// --- several subagents wait at once ------------------------------------------------------

const FIVE = [1, 2, 3, 4, 5];

step("five subagents each wait for approval in the parent thread", async (ctx: TurnWorld) => {
  await listChildThread(ctx);
  await startRun(ctx);
  for (const n of FIVE) {
    await addItem(ctx, "subagent", {
      ...SUBAGENT,
      id: `subagent-${n}`,
      subagentId: `task-${n}`,
      title: `Helper ${n}`,
      status: "waiting",
      result: null,
    });
    await addItem(ctx, "approval_request", {
      id: `approval-${n}`,
      requestId: `request-${n}`,
      requestKind: "command",
      prompt: `Bash: npm test ${n}`,
      status: "waiting",
    });
  }
  expect(hostState(ctx, "approvals").count).toBe(5);
});

step("the user declines the fifth", async (ctx: TurnWorld) => {
  // The MC hands the decline to the fifth subagent alone and closes only its request.
  answerWith(ctx, async (requestId) => {
    const n = requestId.replace("request-", "");
    await setRequest(ctx, requestId, { status: "resolved", resolvedAt: time(NOW_MS) });
    await setItem(ctx, `approval-${n}`, { status: "completed" });
    await setItem(ctx, `subagent-${n}`, { status: "running" });
  });
  for (let i = 0; i < 4; i += 1) await pressKey(ctx, "Down");
  await pressKey(ctx, "Ctrl+R");
  await answering;
  await settle();
  expect(recorded(ctx, "approve")).toEqual([["t1", "request-5", "decline"]]);
});

step("only the fifth subagent goes on", async (ctx: TurnWorld) => {
  await settle();
  // What the TUI shows of it: the fifth's request is answered in the timeline and the
  // other four are not, and the fifth's row reads "Working" where the others still need approval.
  const rows = linesOf(lastOf(ctx, "work")).filter((line) => line.startsWith("◈ Helper"));
  expect(rows.map((row) => /(Working|Needs approval)/.exec(row)?.[1])).toEqual([
    "Needs approval",
    "Needs approval",
    "Needs approval",
    "Needs approval",
    "Working",
  ]);
  const answered = linesOf(lastOf(ctx, "work")).filter((line) =>
    line.startsWith("✦ Approval requested ✓"),
  );
  expect(answered).toEqual(["✦ Approval requested ✓  Bash: npm test 5"]);
});

step("the other four approvals are still listed", async (ctx: TurnWorld) => {
  const { items, count } = hostState(ctx, "approvals");
  expect(count).toBe(4);
  expect(items.map((item: { requestId: string }) => item.requestId)).toEqual([
    "request-1",
    "request-2",
    "request-3",
    "request-4",
  ]);
  const screen = await snapshot(ctx);
  expect(screen).toContain("Approval required  4/4");
  for (const n of [1, 2, 3, 4]) expect(screen).toContain(`command: Bash: npm test ${n}`);
  // The timeline still records the fifth's request; the open list does not.
  expect(screen).not.toContain("command: Bash: npm test 5");
});

step("the user reads the parent thread", (ctx: TurnWorld) => {
  expect(openThreadId(ctx)).toBe("t1");
});

step("the timeline says {string}", async (ctx: TurnWorld, text: string) => {
  expect(
    shownItems(ctx)
      .flatMap(linesOf)
      .some((line) => line.includes(text)),
  ).toBe(true);
  expect(await snapshot(ctx)).toContain(text);
});

step("the result is not shown as a message of the user's", async (ctx: TurnWorld) => {
  expect(shownItems(ctx).filter((item) => item.kind === "message")).toEqual([]);
  expect(await snapshot(ctx)).not.toContain("delegated_task_result");
});

step("nothing says a message was sent by another agent", async (ctx: TurnWorld) => {
  expect(shownItems(ctx).filter((item) => item.kind === "message")).toEqual([]);
  const screen = await snapshot(ctx);
  expect(screen).not.toContain("↩");
  expect(screen).not.toContain("Background task completed.");
});

step(
  "the agent delegated a task and then ran three tool calls in the running turn",
  async (ctx: TurnWorld) => {
    await startRun(ctx);
    await addItem(ctx, "subagent", {
      ...SUBAGENT,
      status: "running",
      progress: null,
      result: null,
    });
    for (let n = 1; n <= 3; n += 1) await addCommand(ctx, n);
  },
);

// --- a turn that only waits for its subagents ---------------------------------------------

step(
  "the parent's only remaining activity is waiting for foreground subagents",
  async (ctx: TurnWorld) => {
    await startRun(ctx, 12);
    await addItem(ctx, "assistant_message", { text: "Dispatching three subagents." });
    for (const n of [1, 2, 3]) {
      await addItem(ctx, "subagent", {
        ...SUBAGENT,
        subagentId: `task-${n}`,
        origin: "provider_native",
        title: `Reader ${n}`,
        progress: null,
        result: null,
        status: n === 2 ? "completed" : "running",
      });
    }
  },
);

step("the user reads the running thread", async (ctx: TurnWorld) => {
  expect(openThreadId(ctx)).toBe("t1");
  expect(hostState(ctx, "timeline").working).not.toBeNull();
});

step(
  "the activity names the wait for subagents instead of showing Thinking",
  async (ctx: TurnWorld) => {
    const waiting = await snapshot(ctx);
    expect(waiting).toContain("● Waiting on 2 subagents · 12s");
    expect(waiting).not.toContain("Thinking");
    expect(waiting).not.toContain("Working for");
    // Once the parent does something of its own again, that is its activity.
    await addCommand(ctx, 1, "running");
    const working = await snapshot(ctx);
    expect(working).not.toContain("Waiting on");
    expect(working).toContain("Working for 12s");
  },
);

step("the subagent's row is shown", async (ctx: TurnWorld) => {
  const row = lastOf(ctx, "work")
    .lines.map((line) => plain(line.text))
    .find((line) => line.includes(CHILD.title));
  expect(row).toBeDefined();
  expect(await snapshot(ctx)).toContain(CHILD.title);
});

step(
  "the latest tool call is shown with {string} beside it",
  async (ctx: TurnWorld, label: string) => {
    const lines = lastOf(ctx, "work").lines;
    const latest = lines.at(-1)!;
    expect(plain(latest.text)).toContain("bun test cart-3");
    expect(plain(latest.right!.text)).toBe(label);
    const screen = await snapshot(ctx);
    expect(screen).toContain(label);
    expect(screen).not.toContain("bun test cart-1");
  },
);

// --- a subagent's question on its parent -----------------------------------------------

export interface AskingWorld extends TurnWorld {
  /** The subagent's own thread, streamed by the same client. */
  child?: TurnWorld;
  sentAnswer?: Promise<void>;
}

/** The MC's rows of the parent and its subagent, with what the client makes of them together. */
export async function sendFamilyRows(ctx: AskingWorld) {
  const { child } = ctx;
  /** The request each thread itself waits on, as the MC lists it. */
  const waitsOn = (world: TurnWorld) => {
    const asked = world.turns!.requests.find((request) => request.status === "pending");
    return asked ? { id: asked.id, kind: asked.kind, createdAt: asked.createdAt } : null;
  };
  const snapshot = ctx.fake!.latestShell();
  ctx.fake!.emitShell({
    ...snapshot,
    threads: presentTuiShell({
      snapshotSequence: 1,
      projects: [],
      threads: [
        mcThreadRow(ctx, { pendingRuntimeRequest: waitsOn(ctx) }),
        mcThreadRow(child!, {
          lineage: {
            rootThreadId: ctx.thread!.id,
            parentThreadId: ctx.thread!.id,
            relationshipToParent: "subagent",
          },
          pendingRuntimeRequest: waitsOn(child!),
        }),
      ],
      archivedThreads: [],
    } as unknown as OrchestrationV2ShellSnapshot).threads,
  } as typeof snapshot);
  await settle();
}

const delegatedRow = async (ctx: TurnWorld) =>
  (await turns(ctx)).items.find((item) => item.type === "subagent")!.id as string;

step(
  "a delegated subagent hidden from the sidebar asks {string}",
  async (ctx: AskingWorld, question: string) => {
    await startRun(ctx, 30);
    await addItem(ctx, "subagent", { ...SUBAGENT, status: "running", result: null });
    const child: TurnWorld = { ...ctx, thread: { ...baseThread(), ...CHILD } as never };
    delete child.turns;
    ctx.child = child;
    await startRun(child, 20);
    await sendFamilyRows(ctx);
    await clickText(ctx, CHILD.title);
    await settle();
    expect(openThreadId(ctx)).toBe(CHILD.id);
    await addItem(child, "user_input_request", {
      requestId: "request-1",
      status: "waiting",
      questions: [
        {
          id: "colour",
          header: "Colour",
          question,
          options: ["Blue", "Green"].map((label) => ({ label, description: label })),
        },
      ],
    });
    // The MC marks the task on its caller (subagent_waits.ex).
    await setItem(ctx, await delegatedRow(ctx), { status: "waiting", waitingOn: "question" });
    await sendFamilyRows(ctx);
  },
);

step(
  "the parent shows that its subagent is waiting on {string}",
  async (ctx: AskingWorld, question: string) => {
    expect(openThreadId(ctx)).toBe("t1");
    const screen = await snapshot(ctx);
    expect(screen).toContain(`⚠ ${CHILD.title} asks: ${question} [Answer]`);
    // The question is said here alone: the subagent has no row of its own.
    expect(listedTitles(ctx)).not.toContain(CHILD.title);
    // The prompt stays the parent's until the user takes the question.
    expect(hostState(ctx, "mode")).toBe("compose");
  },
);

step("the user can answer it from there", async (ctx: AskingWorld) => {
  const child = ctx.child!;
  ctx.respond!.respondUserInput = (_thread, requestId) => {
    ctx.sentAnswer = (async () => {
      await setRequest(child, String(requestId), { status: "resolved", resolvedAt: time(NOW_MS) });
      await setItem(ctx, await delegatedRow(ctx), { status: "running", waitingOn: undefined });
      await sendFamilyRows(ctx);
    })();
    return ctx.sentAnswer;
  };
  await clickObject(ctx, "composerChildRequestOpen");
  await settle();
  expect(openThreadId(ctx)).toBe("t1");
  const screen = await snapshot(ctx);
  expect(screen).toContain(`${CHILD.title} asks · Colour`);
  expect(screen).toContain("Which colour?");
  // Said once: the row gives way to the question itself.
  expect(screen).not.toContain("[Answer]");
  await pressKey(ctx, "Down");
  await pressKey(ctx, "Enter");
  await settle();
  expect(recorded(ctx, "respondUserInput")).toEqual([[CHILD.id, "request-1", { colour: "Green" }]]);
});

step(
  "answering resumes the subagent and clears the notice from the parent",
  async (ctx: AskingWorld) => {
    await ctx.sentAnswer;
    await settle();
    expect(await subagentRow(ctx)).toContain("Working");
    const screen = await snapshot(ctx);
    expect(screen).not.toContain("Which colour?");
    expect(screen).not.toContain(" asks");
    expect(hostState(ctx, "composer").childRequest).toBeNull();
    expect(hostState(ctx, "mode")).toBe("compose");
    expect(openThreadId(ctx)).toBe("t1");
  },
);
