import { afterEach, describe, expect, it } from "bun:test";

import type { OrchestrationThreadActivity } from "@hal-c2/contracts";
import { openThread, type ThreadWorld } from "../features/support/threadWorld.ts";
import { addItem, startRun, sync, type TurnWorld } from "../features/support/turnWorld.ts";
import { findObject, pressKey, settle, snapshot } from "../features/support/world.ts";
import { derivePendingApprovals, fullAccessExplanation, PROVIDER_GONE } from "./approvals.ts";

/** Minimal activity fixture — only the fields derivePendingApprovals reads. */
const activity = (
  kind: string,
  payload: Record<string, unknown>,
  sequence: number,
): OrchestrationThreadActivity =>
  ({
    kind,
    payload,
    sequence,
    createdAt: new Date(Date.UTC(2020, 0, 1, 0, 0, sequence)).toISOString(),
  }) as unknown as OrchestrationThreadActivity;

describe("derivePendingApprovals", () => {
  it("Given an approval.requested with no matching resolved, then it stays open", () => {
    const open = derivePendingApprovals([
      activity("approval.requested", { requestId: "r1", requestKind: "command", detail: "ls" }, 1),
    ]);
    expect(open).toHaveLength(1);
    expect(open[0]).toMatchObject({ requestId: "r1", requestKind: "command", detail: "ls" });
  });

  it("Given a request then a matching approval.resolved, then it is closed", () => {
    const open = derivePendingApprovals([
      activity("approval.requested", { requestId: "r1", requestKind: "command" }, 1),
      activity("approval.resolved", { requestId: "r1" }, 2),
    ]);
    expect(open).toHaveLength(0);
  });

  it("Given a request then a TRANSIENT respond.failed, then it stays open for retry", () => {
    // A network blip / provider hiccup leaves the request open server-side; the
    // prompt must stay visible so the user can respond again (matches web).
    const open = derivePendingApprovals([
      activity("approval.requested", { requestId: "r1", requestKind: "command" }, 1),
      activity(
        "provider.approval.respond.failed",
        { requestId: "r1", detail: "connection reset by peer" },
        2,
      ),
    ]);
    expect(open).toHaveLength(1);
  });

  it("Given a request then a STALE-request respond.failed, then it is closed", () => {
    const open = derivePendingApprovals([
      activity("approval.requested", { requestId: "r1", requestKind: "command" }, 1),
      activity(
        "provider.approval.respond.failed",
        { requestId: "r1", detail: "Unknown pending approval request: r1" },
        2,
      ),
    ]);
    expect(open).toHaveLength(0);
  });

  it("Given two open requests, then both are returned in creation order", () => {
    const open = derivePendingApprovals([
      activity("approval.requested", { requestId: "r2", requestKind: "file-change" }, 2),
      activity("approval.requested", { requestId: "r1", requestKind: "command" }, 1),
    ]);
    expect(open.map((a) => a.requestId)).toEqual(["r1", "r2"]);
  });

  it("orders legacy unsequenced requests before their sequenced resolution", () => {
    const requested = activity(
      "approval.requested",
      { requestId: "r1", requestKind: "command" },
      1,
    ) as OrchestrationThreadActivity & { sequence?: number };
    delete requested.sequence;
    expect(
      derivePendingApprovals([
        {
          ...activity("approval.resolved", { requestId: "r1" }, 2),
          createdAt: "2026-01-02T00:00:00.000Z",
        },
        { ...requested, createdAt: "2026-01-01T00:00:00.000Z" },
      ]),
    ).toEqual([]);
  });
});

describe("why a request was asked", () => {
  it("carries Claude's reason and which check Full access still obeyed", () => {
    const [open] = derivePendingApprovals([
      activity(
        "approval.requested",
        {
          requestId: "r1",
          requestKind: "command",
          reason: "flagged",
          fullAccessOverride: "ask_rule",
        },
        1,
      ),
    ]);
    expect(open).toMatchObject({ reason: "flagged", fullAccessOverride: "ask_rule" });
    expect(fullAccessExplanation("ask_rule")).toBe("Full access still asks: your ask rule");
    expect(fullAccessExplanation("provider_check")).toBe(
      "Full access still asks: Claude's own safety check",
    );
  });
});

const worlds: (ThreadWorld & TurnWorld)[] = [];

afterEach(async () => {
  for (const ctx of worlds.splice(0))
    for (const cleanup of ctx.cleanups.toReversed()) await cleanup();
});

/** A thread with a running turn. */
async function running() {
  const ctx = { tags: [], cleanups: [] } as unknown as ThreadWorld & TurnWorld;
  worlds.push(ctx);
  await openThread(ctx);
  await startRun(ctx);
  return ctx;
}

const call = (ctx: TurnWorld, id: string, input: string, status = "running") =>
  addItem(ctx, "command_execution", { id, status, input, output: "" });

const ask = (ctx: TurnWorld, requestId: string, prompt: string) =>
  addItem(ctx, "approval_request", {
    id: `ask-${requestId}`,
    status: "waiting",
    requestId,
    requestKind: "command",
    prompt,
  });

const panelShown = (ctx: TurnWorld) => findObject(ctx, "approvals").get("visible");
const panelItems = (ctx: TurnWorld) =>
  (ctx.host!.state.get("approvals") as { items: { label: string }[] }).items.map(
    (entry) => entry.label,
  );

async function frames(ctx: TurnWorld) {
  for (let n = 0; n < 4; n += 1) await settle(ctx);
}

describe("a request on a row that is off screen", () => {
  it("is not in the panel while its row is in view", async () => {
    const ctx = await running();
    await call(ctx, "call-1", "npm test");
    await ask(ctx, "r1", "npm test");
    await frames(ctx);
    expect(panelShown(ctx)).toBe(false);
  });

  it("is in the panel once later output pushes the row away", async () => {
    const ctx = await running();
    await call(ctx, "call-1", "npm test");
    await ask(ctx, "r1", "npm test");
    for (let n = 0; n < 30; n += 1)
      await addItem(ctx, "assistant_message", { id: `reply-${n}`, text: `Reply ${n}` });
    await frames(ctx);
    expect(panelShown(ctx)).toBe(true);
    expect(panelItems(ctx)).toEqual(["command: npm test"]);
    expect(await snapshot(ctx)).toContain("command: npm test");
  });

  it("is in the panel when the row is taller than the view", async () => {
    const ctx = await running();
    const long = `echo ${"cart ".repeat(600)}`;
    await call(ctx, "call-1", long);
    await ask(ctx, "r1", long);
    await frames(ctx);
    expect(panelShown(ctx)).toBe(true);
  });

  it("is in the panel while the user is scrolled away", async () => {
    const ctx = await running();
    for (let n = 0; n < 30; n += 1)
      await addItem(ctx, "assistant_message", { id: `reply-${n}`, text: `Reply ${n}` });
    await call(ctx, "call-1", "npm test");
    await ask(ctx, "r1", "npm test");
    await frames(ctx);
    expect(panelShown(ctx)).toBe(false);
    await pressKey(ctx, "PageUp");
    await frames(ctx);
    expect(panelShown(ctx)).toBe(true);
    await pressKey(ctx, "Ctrl+End");
    await frames(ctx);
    expect(panelShown(ctx)).toBe(false);
  });
});

describe("a command that does not say which call waits", () => {
  const prefix = `echo ${"x".repeat(400)}`;
  const rowed = async (ctx: TurnWorld) => (await snapshot(ctx)).includes("Waiting for approval");

  it("stays in the panel when two running calls fit the request", async () => {
    const ctx = await running();
    await call(ctx, "call-1", `${prefix} one`);
    await call(ctx, "call-2", `${prefix} two`);
    await ask(ctx, "r1", `Bash: ${`${prefix} one`.slice(0, 400)}`);
    await frames(ctx);
    expect(await rowed(ctx)).toBe(false);
    expect(panelShown(ctx)).toBe(true);
  });

  it("stays in the panel when two requests fit the call", async () => {
    const ctx = await running();
    await call(ctx, "call-1", "npm test");
    await ask(ctx, "r1", "npm test");
    await ask(ctx, "r2", "npm test");
    await frames(ctx);
    expect(await rowed(ctx)).toBe(false);
    expect(panelItems(ctx)).toHaveLength(2);
  });

  it("keeps a decided approval's row when two calls fit it", async () => {
    const ctx = await running();
    await call(ctx, "call-1", "npm test", "completed");
    await call(ctx, "call-2", "npm test", "completed");
    await ask(ctx, "r1", "npm test");
    Object.assign(ctx.turns!.requests[0]!, { status: "resolved", decision: "accept" });
    Object.assign(ctx.turns!.items.at(-1)!, { status: "completed" });
    await sync(ctx);
    await frames(ctx);
    const rows = (ctx.host!.state.get("timeline") as { items: unknown[] }).items;
    expect(JSON.stringify(rows)).toContain("Approval");
  });
});

describe("the panel beside a request selected on its row", () => {
  it("names the request it holds and says how to reach it", async () => {
    const ctx = await running();
    await call(ctx, "call-1", "npm test");
    await ask(ctx, "r1", "npm test");
    await ask(ctx, "r2", "rm -rf dist");
    const answered: unknown[] = [];
    ctx.respond!.approve = async (_thread: unknown, requestId: unknown) => {
      answered.push(requestId);
    };
    await frames(ctx);
    const panel = () =>
      ctx.host!.state.get("approvals") as { title: string; hint: string; countText: string };
    expect(panelItems(ctx)).toEqual(["command: rm -rf dist"]);
    expect(panel().title).toBe("Command approval");
    expect(panel().countText).toBe("2/2");
    expect(panel().hint).toBe("↑/↓ select it to answer");
    expect(await snapshot(ctx)).toContain("↑/↓ select it to answer");

    await pressKey(ctx, "Down");
    await frames(ctx);
    expect(panel().hint).toContain("^A");
    await pressKey(ctx, "Ctrl+A");
    await frames(ctx);
    expect(answered).toEqual(["r2"]);
  });
});

describe("the keys an approval names", () => {
  it("are the ones bound now, on its row and in the panel", async () => {
    const ctx = await running();
    await call(ctx, "call-1", "npm test");
    await ask(ctx, "r1", "npm test");
    await ask(ctx, "r2", "rm -rf dist");
    await frames(ctx);
    expect(await snapshot(ctx)).toContain("^A Approve");

    for (const [action, chord] of [
      ["approval.approve", "Alt+Y"],
      ["approval.reply", "Alt+N"],
      ["approval.next", "Alt+J"],
    ])
      ctx.host!.dispatch("keymap.rebind", { action, chord });
    await frames(ctx);
    const row = await snapshot(ctx);
    expect(row).toContain("Alt+Y Approve");
    expect(row).toContain("Alt+N Deny with reply");
    expect(row).not.toContain("^A Approve");
    expect(row).toContain("Alt+J select it to answer");

    ctx.host!.dispatch("approval.next");
    await frames(ctx);
    const { hint } = ctx.host!.state.get("approvals") as { hint: string };
    expect(hint).toContain("Alt+Y Approve");
    expect(hint).toContain("Alt+N Deny with reply");
  });
});

describe("an answer the MC never settled", () => {
  async function answered() {
    const ctx = await running();
    await call(ctx, "call-1", "npm test");
    await ask(ctx, "r1", "npm test");
    const sent: unknown[] = [];
    ctx.respond!.approve = (...args: unknown[]) => {
      sent.push(args);
      return new Promise<never>(() => {});
    };
    await frames(ctx);
    ctx.held = 1;
    await pressKey(ctx, "Ctrl+A");
    await frames(ctx);
    expect(await snapshot(ctx)).toContain("Sending your answer");
    return { ctx, sent };
  }

  it("can be answered again after the connection drops", async () => {
    const { ctx, sent } = await answered();
    ctx.fake!.emitConnection("reconnecting");
    ctx.fake!.emitConnection("connected");
    await frames(ctx);
    expect(await snapshot(ctx)).not.toContain("Sending your answer");
    await pressKey(ctx, "Ctrl+A");
    await frames(ctx);
    expect(sent).toHaveLength(2);
  });

  it("says why when the request can no longer be answered", async () => {
    const { ctx, sent } = await answered();
    Object.assign(ctx.turns!.requests[0]!, {
      responseCapability: { type: "not_resumable", reason: "gone" },
    });
    await sync(ctx);
    await frames(ctx);
    const said = () => (ctx.host!.state.get("status") as { text: string }).text;
    // Put away what was said when the request went, so the key has to say it again.
    ctx.host!.dispatch("status.dismiss");
    await frames(ctx);
    expect(said()).not.toBe(PROVIDER_GONE);
    await pressKey(ctx, "Ctrl+A");
    await frames(ctx);
    expect(await snapshot(ctx)).not.toContain("Sending your answer");
    expect(said()).toBe(PROVIDER_GONE);
    expect(sent).toHaveLength(1);
  });
});
