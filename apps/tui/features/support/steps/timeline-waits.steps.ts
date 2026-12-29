// A turn that waits on another thread (features/timeline/runs-and-queue.feature), and what a
// thread that waits on the user, or is woken by a monitor, tells them
// (features/timeline/notifications.feature). The rows are the MC's (HalC2.Projection.Shell), read
// through the client's own adapter.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { flush, threadNamed } from "../environment.ts";
import { listedRow, openWorking } from "../threadUi.ts";
import { hostState } from "../threadWorld.ts";
import { addItem, currentRun, startRun, type TurnWorld } from "../turnWorld.ts";
import { snapshot, type World } from "../world.ts";
import { ago } from "./threads-lifecycle.steps.ts";
import { idleRun, lookElsewhere, sendRows, syncRow } from "./threads-status.steps.ts";
import { expectRowReads } from "./threads.steps.ts";
import { workingRow } from "./timeline-streaming.steps.ts";

type Fields = Partial<Record<string, unknown>>;

// --- A turn that waits on another thread ---------------------------------------------------------

step(
  "a thread's agent waits for the thread {string} to finish",
  async (ctx: TurnWorld, other: string) => {
    await startRun(ctx, 120);
    await addItem(ctx, "dynamic_tool", {
      id: "call-wait",
      status: "running",
      toolName: "mcp__hal-c2__hal_c2_thread_wait",
      input: { threadIds: [other] },
    });
  },
);

/** What the MC says of the running turn once it is blocked in that call alone. */
const WAITS = { pendingBackgroundTasks: [{ taskId: "call-wait", awaited: true }] };

step("nothing else in the turn is running", async (ctx: TurnWorld) => {
  await addItem(ctx, "command_execution", { input: "npm run build", exitCode: 0 });
  await syncRow(ctx, WAITS);
});

step("the agent also runs a command", async (ctx: TurnWorld) => {
  await syncRow(ctx, WAITS);
  expect(await workingRow(ctx)).toContain("Waiting on another thread");
  await addItem(ctx, "command_execution", { input: "npm run build", status: "running" });
  await syncRow(ctx);
});

step("the thread shows it is waiting on another thread, not working", async (ctx: TurnWorld) => {
  expect(await workingRow(ctx)).toBe("● Waiting on another thread · 2m");
  await expectRowReads(ctx, ctx.thread!.title, "Waiting");
  // The thread's own header; "Working" is only the name of the list's section it stands in.
  const screen = await snapshot(ctx);
  expect(screen).toMatch(/Thread one +Waiting · build/);
  expect(screen).not.toContain("Working for");
  expect(currentRun(ctx)).toBe("run-1");
});

step("the thread shows it is working", async (ctx: TurnWorld) => {
  expect(await workingRow(ctx)).toBe("● Working for 2m");
  await expectRowReads(ctx, ctx.thread!.title, "Working 2m");
  expect(await snapshot(ctx)).not.toContain("Waiting on another thread");
});

// --- What the user is told once ------------------------------------------------------------------

interface AlertWorld extends World {
  /** Every alert raised since the scenario began, one per thread shown at a time. */
  told?: Map<string, string>;
}

const ABOUT = "Fix checkout";
const HELPER = "Read the logs";

/** The MC sends these rows. */
async function send(ctx: AlertWorld, ...rows: Array<readonly [title: string, fields: Fields]>) {
  sendRows(ctx, rows);
  await flush(ctx);
  ctx.told ??= new Map();
  for (const alert of hostState(ctx, "notifications").items) {
    ctx.told.set(alert.id, `${alert.title} · ${alert.description}`);
  }
}

const told = (ctx: AlertWorld) => [...ctx.told!.values()];

/** `title` works while the user looks at another thread. */
async function workUnseen(ctx: AlertWorld, title: string) {
  await lookElsewhere(ctx, title);
  await send(ctx, [title, {}]);
  expect(told(ctx)).toEqual([]);
}

const asked = (ctx: World, id: string, kind = "command", fields: Fields = {}) => ({
  id,
  kind,
  createdAt: ago(ctx, 5),
  ...fields,
});

step(
  "an agent out of view is waiting for the user to approve a command",
  async (ctx: AlertWorld) => {
    await workUnseen(ctx, ABOUT);
    await send(ctx, [ABOUT, { pendingRuntimeRequest: asked(ctx, "ask-1") }]);
    expect(told(ctx)).toEqual([`Approval needed · ${ABOUT}`]);
  },
);

step("the agent replaces it with a new request", (ctx: AlertWorld) =>
  send(ctx, [ABOUT, { pendingRuntimeRequest: asked(ctx, "ask-2") }]),
);

step("the user is notified of the new request", async (ctx: AlertWorld) => {
  expect(told(ctx)).toEqual([`Approval needed · ${ABOUT}`, `Approval needed · ${ABOUT}`]);
  // The newer alert takes the older one's place.
  expect(hostState(ctx, "notifications").items).toHaveLength(1);
  expect(await snapshot(ctx)).toContain(`Approval needed · ${ABOUT}`);
});

step(
  "thread {string} is waiting on an approval or input request and has announced it",
  async (ctx: AlertWorld, title: string) => {
    await workUnseen(ctx, title);
    await send(ctx, [title, { pendingRuntimeRequest: asked(ctx, "ask-1") }]);
    expect(told(ctx)).toEqual([`Approval needed · ${title}`]);
  },
);

step(
  "another message is queued onto {string} while that same request is still waiting",
  async (ctx: AlertWorld, title: string) => {
    const pendingRuntimeRequest = asked(ctx, "ask-1");
    const latestUserMessageAt = ago(ctx, 1);
    await send(ctx, [title, { pendingRuntimeRequest, latestUserMessageAt }]);
    // It also waits under a question asked since, and is the newest again once that is answered.
    const question = asked(ctx, "ask-2", "user_input");
    await send(ctx, [
      title,
      {
        latestUserMessageAt,
        pendingRuntimeRequest: question,
        pendingRuntimeRequests: [question, pendingRuntimeRequest],
      },
    ]);
    await send(ctx, [title, { pendingRuntimeRequest, latestUserMessageAt }]);
  },
);

step("HAL-C2 does not re-announce that pending request", (ctx: AlertWorld) => {
  expect(told(ctx)).toEqual(["Approval needed · t1", "Input needed · t1"]);
});

// --- A monitor -----------------------------------------------------------------------------------

const MONITOR = { runningBackgroundTasks: [{ taskId: "watch-1", taskType: "monitor" }] };

step("Claude watches a command with a monitor", async (ctx: AlertWorld) => {
  await workUnseen(ctx, ABOUT);
  // The turn that set it ends, which is news; the monitor runs on.
  await send(ctx, [ABOUT, { ...idleRun(ctx, 60), ...MONITOR }]);
  expect(told(ctx)).toEqual([`Thread completed · ${ABOUT}`]);
});

step("the monitor wakes the thread with each new line", async (ctx: AlertWorld) => {
  for (const run of ["run-2", "run-3", "run-4"]) {
    const wake = { latestRunId: run, latestRunAutomatic: true };
    await send(ctx, [ABOUT, { ...wake, activeRunId: run }]);
    await send(ctx, [ABOUT, { ...idleRun(ctx, 1), ...wake, ...MONITOR }]);
  }
});

step("the user gets no completion alert for those wakes", async (ctx: AlertWorld) => {
  expect(told(ctx)).toEqual([`Thread completed · ${ABOUT}`]);
  // The wake that finds the monitor over is news.
  const wake = { latestRunId: "run-5", latestRunAutomatic: true };
  await send(ctx, [ABOUT, { ...wake, activeRunId: "run-5" }]);
  await send(ctx, [ABOUT, { ...idleRun(ctx, 0), ...wake }]);
  expect(told(ctx)).toEqual([`Thread completed · ${ABOUT}`, `Thread completed · ${ABOUT}`]);
});

// --- A delegated agent's secret ------------------------------------------------------------------

const helperAsks = (ctx: AlertWorld, request: Fields | null) =>
  send(
    ctx,
    [ABOUT, {}],
    [
      HELPER,
      {
        lineage: {
          rootThreadId: threadNamed(ctx, ABOUT).id,
          parentThreadId: threadNamed(ctx, ABOUT).id,
          relationshipToParent: "subagent",
        },
        pendingRuntimeRequest: request,
      },
    ],
  );

step(
  "a thread has a delegated background agent that requests a user-only secret or link card",
  async (ctx: AlertWorld) => {
    await lookElsewhere(ctx, ABOUT, HELPER);
    await helperAsks(ctx, null);
    expect(told(ctx)).toEqual([]);
    await helperAsks(ctx, asked(ctx, "secret-1", "user_input", { secret: true }));
  },
);

step(
  "the parent thread surfaces an {string} notification and publishes a waiting-for-input status",
  async (ctx: AlertWorld, title: string) => {
    expect(told(ctx)).toEqual([`${title} · ${ABOUT}`]);
    expect(await snapshot(ctx)).toContain(`${title} · ${ABOUT}`);
    await expectRowReads(ctx, ABOUT, "Needs answer");
  },
);

step(
  "ordinary delegated questions that route to the parent agent do not trigger a user notification",
  async (ctx: AlertWorld) => {
    const before = told(ctx);
    await helperAsks(ctx, null);
    await helperAsks(ctx, asked(ctx, "question-1", "user_input"));
    expect(told(ctx)).toEqual(before);
    await openWorking(ctx);
    expect(listedRow(ctx, ABOUT)!.thread.statusLabel).toStartWith("Working");
  },
);
