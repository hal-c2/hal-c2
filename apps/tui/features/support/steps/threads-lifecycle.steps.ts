// The @tui scenarios of features/threads/ that came off the backlog: the empty
// new-thread draft, what an offline environment refuses, and snoozing.
import { expect } from "bun:test";
import type { OrchestrationV2ThreadShell } from "@hal-c2/contracts";
import * as DateTime from "effect/DateTime";

import type { TuiNewThreadState } from "../../../src/host/composerState.ts";
import { presentTuiThreadShell } from "../../../src/orchestrationV2Adapter.ts";
import { step } from "../../steps.ts";
import { addThread, change, flush, threadNamed, ui } from "../environment.ts";
import {
  chooseMenuItem,
  contextMenu,
  listedTitles,
  openMenu,
  sidebar,
  statusText,
} from "../threadUi.ts";
import { settleRun, type TurnWorld } from "../turnWorld.ts";
import { pressKey, settle, snapshot, type World } from "../world.ts";

const status = (ctx: World) => ctx.host!.state.get("status") as { kind: string; text: string };
const statusLabel = (ctx: World) => (ctx.host!.state.get("statusRow") as { label: string }).label;
const callsTo = (ctx: World, method: string) =>
  ctx.fake!.calls.filter((call) => call.method === method);

// --- The empty draft ---------------------------------------------------------

step("the thread list does not list the empty draft", async (ctx: World) => {
  await flush(ctx);
  // The draft is open and holds nothing.
  const draft = ctx.host!.state.get("newThread") as TuiNewThreadState | null;
  expect(draft).not.toBeNull();
  expect((ctx.host!.state.get("composer") as { text: string }).text).toBe("");
  expect(sidebar(ctx).rows.filter((row) => row.kind === "draft")).toEqual([]);
  expect(sidebar(ctx).drafts).toEqual([]);
  expect(await snapshot(ctx)).not.toContain("+ New thread");
  // Its threads are still listed.
  expect(listedTitles(ctx).length).toBeGreaterThan(0);
});

// --- An offline environment ---------------------------------------------------

// The connection was up and is lost: the client keeps what it last knew.
step("the environment is unreachable", async (ctx: World) => {
  await ui(ctx);
  ctx.fake!.emitConnection("connected");
  ctx.fake!.emitConnection("reconnecting");
  await flush(ctx);
  expect((ctx.host!.state.get("connection") as { state: string }).state).toBe("reconnecting");
});

step("{string} is kept", async (ctx: World, title: string) => {
  await flush(ctx);
  expect(listedTitles(ctx)).toContain(title);
  expect(callsTo(ctx, "deleteThread")).toEqual([]);
  // Nothing is left asking, either.
  expect(ctx.host!.state.get("overlay")).toBeNull();
});

step("the user is told the delete failed", async (ctx: World) => {
  expect(status(ctx).kind).toBe("error");
  expect(statusText(ctx)).toBe("Delete failed: the environment is offline.");
  expect(await snapshot(ctx)).toContain(statusLabel(ctx));
});

step("the user is told the environment is offline", async (ctx: World) => {
  expect(status(ctx).kind).toBe("error");
  expect(statusText(ctx)).toBe("The environment is offline.");
  expect(await snapshot(ctx)).toContain(statusLabel(ctx));
});

step("no draft is sent to the environment", async (ctx: World) => {
  expect(ctx.host!.state.get("newThread")).toBeNull();
  expect((ctx.host!.state.get("page") as { kind: string }).kind).not.toBe("draft");
  // Even with Enter pressed where the draft would have been.
  await pressKey(ctx, "Enter");
  await flush(ctx);
  expect(callsTo(ctx, "createThread")).toEqual([]);
});

// --- Snoozing -------------------------------------------------------------------

step("a connected environment with the idle thread {string}", (ctx: World, title: string) => {
  addThread(ctx, title);
});

// "the local time is Wednesday 10:00" is threads-snooze-options.steps.ts' (any day and time).

// The outline's other states are threads.steps.ts' thread states.
step("{string} has a turn queued that has not started", (ctx: World, title: string) => {
  change(ctx, () => {
    const thread = threadNamed(ctx, title);
    // The message was sent ten seconds ago and no turn has picked it up.
    thread.latestUserMessageAt = new Date(ctx.nowMs! - 10_000).toISOString();
    thread.latestTurn = null;
    thread.session = null;
  });
});

step("the user tries to snooze {string}", async (ctx: World, title: string) => {
  await openMenu(ctx, title);
});

step("snoozing is unavailable", async (ctx: World) => {
  const menu = contextMenu(ctx)!;
  const item = menu.rows.find((row) => row.kind === "item" && row.id === "snooze");
  expect(item).toMatchObject({ kind: "item", label: "Snooze", disabled: true });
  expect(await snapshot(ctx)).toContain("Snooze");
  // Choosing it anyway does nothing: no times are offered and nothing is sent.
  ctx.host!.dispatch("contextMenu.select", { requestId: menu.requestId, id: "snooze" });
  await flush(ctx);
  expect(contextMenu(ctx)?.requestId).toBe(menu.requestId);
  expect(callsTo(ctx, "snoozeThread")).toEqual([]);
});

/** Seconds before the scenario's clock, as the MC's rows carry times. */
export const ago = (ctx: World, seconds: number) =>
  DateTime.makeUnsafe(new Date(ctx.nowMs! - seconds * 1000));

/** The MC's row (HalC2.Projection.Shell) of thread `title`, through the TUI's own adapter. */
export const rowFromMc = (ctx: World, title: string, fields: Partial<Record<string, unknown>>) =>
  presentTuiThreadShell(mcRow(ctx, title, fields));

/** The MC's row of thread `title` as it is sent, its run started a minute ago by default. */
export function mcRow(ctx: World, title: string, fields: Partial<Record<string, unknown>>) {
  const thread = threadNamed(ctx, title);
  return {
    id: thread.id,
    projectId: thread.projectId,
    title: thread.title,
    providerInstanceId: "codex",
    runtimeMode: "full-access",
    pullRequests: [],
    activeProviderThreadId: "provider-thread-1",
    latestRunId: "run-1",
    latestRunRequestedAt: ago(ctx, 60),
    latestRunStartedAt: ago(ctx, 59),
    latestRunCompletedAt: null,
    activeRunId: "run-1",
    activityRunStatus: "running",
    status: "running",
    pendingRuntimeRequest: null,
    latestUserMessageAt: ago(ctx, 60),
    hasActionableProposedPlan: false,
    createdAt: ago(ctx, 3600),
    updatedAt: ago(ctx, 20),
    archivedAt: null,
    settledOverride: null,
    settledAt: null,
    ...fields,
  } as unknown as OrchestrationV2ThreadShell;
}

// Steering a queued message cancels the queued run and hands the message to the running
// one, so the MC's row keeps that run as its latest, under a message sent after it
// started.
function steeredRow(ctx: World, completedSecondsAgo: number | null): void {
  change(ctx, () => {
    const row = rowFromMc(ctx, "Refactor cart", {
      latestUserMessageAt: ago(ctx, 20),
      ...(completedSecondsAgo === null
        ? {}
        : {
            latestRunCompletedAt: ago(ctx, completedSecondsAgo),
            activeRunId: null,
            activityRunStatus: null,
            status: "completed",
            updatedAt: ago(ctx, completedSecondsAgo),
          }),
    });
    Object.assign(threadNamed(ctx, "Refactor cart"), {
      latestTurn: row.latestTurn,
      latestUserMessageAt: row.latestUserMessageAt,
      session: row.session,
    });
  });
}

step("the user steered a running turn with a queued message", (ctx: World) => {
  steeredRow(ctx, null);
});

step("the turn finishes", async (ctx: World & TurnWorld) => {
  if (ctx.turns) return settleRun(ctx, "completed", 30);
  steeredRow(ctx, 2);
});

step("the user can snooze the thread immediately", async (ctx: World) => {
  await openMenu(ctx, "Refactor cart");
  expect(contextMenu(ctx)!.rows).toContainEqual(
    expect.objectContaining({ id: "snooze", disabled: false }),
  );
  await chooseMenuItem(ctx, "Snooze");
  await settle(ctx);
  const times = contextMenu(ctx)!;
  expect(times.rows[0]).toMatchObject({ label: "Snooze Refactor cart until" });
  const first = times.rows.slice(1).find((row) => row.kind === "item")!;
  await chooseMenuItem(ctx, (first as { label: string }).label);
  await settle(ctx);
  expect(callsTo(ctx, "snoozeThread")).toHaveLength(1);
});
