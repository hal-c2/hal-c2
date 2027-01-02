import { describe, expect, it } from "bun:test";

import type { OrchestrationThread, OrchestrationV2ProviderThread } from "@hal-c2/contracts";

import { fakeClient, thread } from "../features/support/fakeClient.ts";
import { goalControls, goalStopped, goalUsage } from "./goal.ts";
import { createHost } from "./host/host.ts";
import { CLEAR_GOAL, RESUME_GOAL } from "./keymap.ts";

const goal = { objective: "ship the fix", status: "paused" as const };
const withGoal = (session: string, extra: object = {}) =>
  ({
    ...thread(),
    session: { status: session },
    goal: { ...goal, ...extra },
  }) as unknown as OrchestrationThread;

it("says what a goal spent, of a budget when it has one, and Claude's checks", () => {
  expect(goalUsage({ ...goal, tokensUsed: 999_500, tokenBudget: 2_000_000 })).toBe(
    "1m / 2m tokens",
  );
  expect(goalUsage({ ...goal, tokensUsed: 12_300 })).toBe("12k tokens");
  expect(goalUsage({ ...goal, checks: 1 })).toBe("1 check");
  expect(goalUsage({ ...goal, tokenBudget: 2_000_000 })).toBe("");
});

it("can be gone on with where its agent stopped short of it, but for Claude", () => {
  const stopped = (driver: string, status: string) =>
    goalStopped({ driver, goal: { ...goal, status } } as unknown as OrchestrationV2ProviderThread);
  expect(
    ["paused", "blocked", "usage_limited", "budget_limited"].map((s) => stopped("codex", s)),
  ).toEqual([true, true, true, true]);
  expect(["active", "complete"].map((status) => stopped("codex", status))).toEqual([false, false]);
  expect(stopped("opencode", "paused")).toBe(true);
  expect(stopped("claudeAgent", "paused")).toBe(false);
});

it("is cleared at any time, and resumed once the turn is over", () => {
  const stopped = { resumable: true };
  expect(goalControls(withGoal("running", stopped))).toEqual({ clear: true, resume: false });
  expect(goalControls(withGoal("ready", stopped))).toEqual({ clear: true, resume: true });
  expect(goalControls(withGoal("ready"))).toEqual({ clear: true, resume: false });
  expect(goalControls(thread())).toEqual({ clear: false, resume: false });
  expect(goalControls(null)).toEqual({ clear: false, resume: false });
});

describe("a goal command", () => {
  function opened(detail: OrchestrationThread) {
    const fake = fakeClient();
    const host = createHost({
      client: fake.client,
      size: { columns: 140, rows: 40 },
      log: () => {},
    });
    fake.connect();
    host.dispatch("thread.open", { key: "local:t1" });
    fake.emitThread(detail);
    const sent = () =>
      fake.calls.filter(({ method }) => method === "sendReply").map(({ args }) => args[1]);
    const status = () => JSON.stringify(host.state.get("status"));
    return { fake, host, sent, status };
  }

  it("goes once while its answer is out, and again after it", async () => {
    const { fake, host, sent } = opened(withGoal("running"));
    const answer = Promise.withResolvers<never>();
    const now = fake.override("sendReply", () => answer.promise);
    host.dispatch(CLEAR_GOAL);
    host.dispatch(CLEAR_GOAL);
    answer.resolve(undefined as never);
    await host.settled();
    expect(sent()).toEqual(["/goal clear"]);
    fake.override("sendReply", now);
    host.dispatch(CLEAR_GOAL);
    await host.settled();
    expect(sent()).toEqual(["/goal clear", "/goal clear"]);
    host.destroy();
  });

  it("says why it came to nothing", async () => {
    const { fake, host, sent, status } = opened(withGoal("running", { resumable: true }));
    host.dispatch(RESUME_GOAL);
    await host.settled();
    expect(status()).toContain("once the turn ends");
    expect(sent()).toEqual([]);
    fake.override("sendReply", () => Promise.reject(new Error("the MC refused it")));
    host.dispatch(CLEAR_GOAL);
    await host.settled();
    expect(status()).toContain("Failed to clear the goal. the MC refused it");
    fake.emitThread(thread());
    host.dispatch(CLEAR_GOAL);
    expect(status()).toContain("There is no goal to clear.");
    host.destroy();
  });
});
