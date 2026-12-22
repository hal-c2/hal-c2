import { describe, expect, it } from "bun:test";

import { fakeClient, shell, thread } from "../../features/support/fakeClient.ts";
import type { OrchestrationShellSnapshot } from "../connection.ts";
import { createHost } from "./host.ts";

const RESET = "2099-01-01T14:00:00.000Z";

/** The MC's row for a run stopped on a usage limit, with `extra` (the stored choice) merged in. */
const limitedRow = (extra: Record<string, unknown> = {}) =>
  shell([
    {
      id: "t1",
      projectId: "p1",
      title: "Port tests",
      updatedAt: "2099-01-01T12:00:00.000Z",
      session: { status: "error", lastError: "You've hit your usage limit" },
      lastErrorClass: "usage_limit",
      usageLimitResetAt: RESET,
      modelSelection: { instanceId: "claude", model: "opus" },
      latestTurn: {
        turnId: "run-limit",
        state: "interrupted",
        requestedAt: "2099-01-01T11:00:00.000Z",
        startedAt: "2099-01-01T11:00:00.000Z",
        completedAt: "2099-01-01T12:00:00.000Z",
        assistantMessageId: null,
      },
      ...extra,
    },
  ] as unknown as OrchestrationShellSnapshot["threads"]);

const armed = (instanceId = "claude") => ({
  limitRecovery: { runId: "run-limit", resetAt: RESET, autoResume: true, instanceId },
});

function boot() {
  const fake = fakeClient();
  const host = createHost({
    client: fake.client,
    size: { columns: 140, rows: 40 },
    log: () => {},
    now: () => "2099-01-01T12:30:00.000Z",
  });
  fake.connect();
  host.dispatch("thread.open", { key: "local:t1" });
  fake.emitThread(thread());
  /** The resume line as drawn: its text and what a click on it sends. */
  const resumeLine = () => {
    const lines = (
      host.state.get("timeline") as {
        items: {
          lines: {
            action: string | null;
            payload: unknown;
            text: { chunks: { text: string }[] };
          }[];
        }[];
      }
    ).items.flatMap((entry) => entry.lines);
    const found = lines.find((row) => row.action === "timeline.limit.resume");
    return (
      found && { text: found.text.chunks.map((part) => part.text).join(""), payload: found.payload }
    );
  };
  const recoveryCalls = () =>
    fake.calls.filter((call) => call.method === "setLimitRecovery").map((call) => call.args);
  return { ...fake, host, resumeLine, recoveryCalls };
}

describe("the usage limit's resume line", () => {
  it("sends the choice it showed, even when another device changed it before the click", () => {
    const { host, emitShell, resumeLine, recoveryCalls } = boot();
    emitShell(limitedRow(armed()));
    const shown = resumeLine();
    expect(shown?.text).toContain("· cancel");
    // Another device cancels it; the row arrives before the click is handled.
    emitShell(limitedRow({ limitRecovery: { ...armed().limitRecovery, autoResume: false } }));
    host.dispatch("timeline.limit.resume", shown!.payload);
    expect(recoveryCalls()).toEqual([
      ["t1", { runId: "run-limit", resetAt: RESET, autoResume: false }],
    ]);
    host.destroy();
  });

  it("does nothing, and says so, once the run or the reset it showed has passed", () => {
    const { host, emitShell, resumeLine, recoveryCalls } = boot();
    emitShell(limitedRow());
    const shown = resumeLine();
    expect(shown?.text).toContain("Resume at the reset");
    emitShell(limitedRow({ usageLimitResetAt: "2099-01-01T15:00:00.000Z" }));
    host.dispatch("timeline.limit.resume", shown!.payload);
    expect(recoveryCalls()).toEqual([]);
    expect((host.state.get("status") as { text: string }).text).toBe(
      "Not set: the thread has moved past that usage limit.",
    );
    host.destroy();
  });

  it("offers a fresh resume, not cancel, once the user switched agents", () => {
    const { host, emitShell, resumeLine, recoveryCalls } = boot();
    emitShell(limitedRow(armed("codex")));
    const shown = resumeLine();
    expect(shown?.text).toContain("Resume at the reset");
    expect(shown?.text).not.toContain("cancel");
    host.dispatch("timeline.limit.resume", shown!.payload);
    expect(recoveryCalls()).toEqual([
      ["t1", { runId: "run-limit", resetAt: RESET, autoResume: true }],
    ]);
    host.destroy();
  });
});
