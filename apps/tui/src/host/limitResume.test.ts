import { describe, expect, it } from "bun:test";

import { DEFAULT_SERVER_SETTINGS } from "@hal-c2/contracts";

import { fakeClient, PROVIDERS, shell, thread } from "../../features/support/fakeClient.ts";
import type { OrchestrationShellSnapshot } from "../connection.ts";
import { CONTINUE_PROMPT } from "../limitedThread.ts";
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

const OPUS = { instanceId: "claude", model: "opus" };
const CODEX = { instanceId: "codex", model: "gpt-5" };

/** Lets every answered promise run its handlers. */
const tick = async () => {
  for (let round = 0; round < 10; round++) await new Promise((resolve) => setImmediate(resolve));
};

/** Port tests (t1), stopped on Claude's limit and open, and Tax rounding (t2), on Codex. */
function limitedHost(change: Record<string, unknown> = {}) {
  const ended = {
    lastErrorClass: "usage_limit",
    latestTurn: {
      turnId: "run-limit",
      state: "error",
      requestedAt: "2099-01-01T11:00:00.000Z",
      startedAt: "2099-01-01T11:00:00.000Z",
      completedAt: "2099-01-01T12:00:00.000Z",
      assistantMessageId: null,
    },
    session: { status: "error", lastError: "You've hit your usage limit" },
    modelSelection: OPUS,
    selectionRevision: 3,
    ...change,
  };
  const rows = [
    { ...thread(), title: "Port tests", ...ended },
    { ...thread(), id: "t2", title: "Tax rounding", modelSelection: CODEX },
  ];
  const fake = fakeClient({
    providers: PROVIDERS as never,
    getServerConfig: async () =>
      ({ settings: DEFAULT_SERVER_SETTINGS, providers: PROVIDERS }) as never,
    shellSnapshot: shell(rows as never),
  });
  /** The messages the MC was asked to take, each answered by the test. */
  const sent: {
    readonly to: Record<string, unknown>;
    readonly text: string;
    readonly selection: unknown;
    readonly base: number | undefined;
    readonly take: () => Promise<void>;
    readonly refuse: (error: Error) => Promise<void>;
  }[] = [];
  fake.override("sendReply", (to, text, _images, selection, _contexts, base) => {
    const { promise, resolve, reject } = Promise.withResolvers<number | undefined>();
    sent.push({
      to: to as never,
      text,
      selection,
      base,
      take: async () => (resolve(undefined), tick()),
      refuse: async (error) => (reject(error), tick()),
    });
    return promise;
  });
  const host = createHost({
    client: fake.client,
    size: { columns: 140, rows: 40 },
    log: () => {},
    now: () => "2099-01-01T12:30:00.000Z",
  });
  const open = async (id: "t1" | "t2") => {
    host.dispatch("thread.open", { key: `local:${id}` });
    fake.emitThread(rows.find((row) => row.id === id) as never);
    await tick();
  };
  const status = () => (host.state.get("status") as { text: string }).text;
  const notice = () => (host.state.get("composer") as { notice?: unknown }).notice;
  return { ...fake, host, sent, open, status, notice, rows };
}

const booted = async (change?: Record<string, unknown>) => {
  const it = limitedHost(change);
  it.connect();
  await tick();
  await it.open("t1");
  return it;
};

const PRESSED = { threadId: "t1", runId: "run-limit" };

describe("resuming a limited thread", () => {
  it("is sent once however often it is pressed, with the model shown and nothing of the draft", async () => {
    const { host, sent, status } = await booted();
    host.dispatch("composer.text.set", { text: "and the docs" });
    host.dispatch("composer.run.resume", PRESSED);
    host.dispatch("composer.run.resume", PRESSED);
    await tick();
    host.dispatch("composer.run.resume");
    await tick();
    expect(sent.map(({ to, text, selection, base }) => [to.id, text, selection, base])).toEqual([
      ["t1", CONTINUE_PROMPT, OPUS, 3],
    ]);
    await sent[0]!.take();
    expect(status()).toBe("Resumed Port tests.");
    // The row still says limited until the MC's update: pressing it again sends nothing.
    host.dispatch("composer.run.resume", PRESSED);
    await tick();
    expect(sent).toHaveLength(1);
    host.destroy();
  });

  it("goes to the thread and on the model it was pressed with, wherever the user goes meanwhile", async () => {
    const { host, override, sent, open, status } = await booted();
    const saved = Promise.withResolvers<number | undefined>();
    override("setRuntimeMode", () => saved.promise);
    host.dispatch("composer.runtimeMode.set", { mode: "approval-required" });
    host.dispatch("composer.run.resume", PRESSED);
    await tick();
    expect(sent).toEqual([]);
    await open("t2");
    saved.resolve(4);
    await tick();
    expect(sent.map(({ to, selection, base }) => [to.id, selection, base])).toEqual([
      ["t1", OPUS, 4],
    ]);
    await sent[0]!.take();
    expect(status()).toBe("Resumed Port tests.");
    host.destroy();
  });

  it("does not run in a mode the user changed away from when that change was not saved", async () => {
    const { host, override, sent, notice } = await booted();
    const saved = Promise.withResolvers<number | undefined>();
    override("setRuntimeMode", () => saved.promise);
    host.dispatch("composer.runtimeMode.set", { mode: "approval-required" });
    host.dispatch("composer.run.resume", PRESSED);
    saved.reject(new Error("connection lost"));
    await tick();
    expect(sent).toEqual([]);
    expect(JSON.stringify(notice())).toContain("Not resumed: the mode chosen for it was not saved");
    host.destroy();
  });

  it("runs on the model just picked, though saving the pick failed", async () => {
    const { host, override, sent } = await booted();
    const saved = Promise.withResolvers<number | undefined>();
    override("setThreadModel", () => saved.promise);
    host.dispatch("composer.model.select", CODEX);
    host.dispatch("composer.run.resume", PRESSED);
    await tick();
    expect(sent).toEqual([]);
    saved.reject(new Error("connection lost"));
    await tick();
    expect(sent.map(({ to, selection, base }) => [to.id, selection, base])).toEqual([
      ["t1", expect.objectContaining(CODEX), 3],
    ]);
    host.destroy();
  });

  it("says once why it failed, and can be pressed again", async () => {
    const { host, sent, status, notice } = await booted();
    host.dispatch("composer.run.resume", PRESSED);
    await tick();
    await sent[0]!.refuse(new Error("signed out"));
    expect(status()).toBe("Not resumed.");
    expect(JSON.stringify(notice())).toContain("Not resumed: signed out");
    host.dispatch("composer.run.resume", PRESSED);
    await tick();
    expect(sent).toHaveLength(2);
    expect(JSON.stringify(notice() ?? null)).not.toContain("signed out");
    host.destroy();
  });

  it("names the thread that was not resumed once the user is in another", async () => {
    const { host, sent, open, status, notice } = await booted();
    host.dispatch("composer.run.resume", PRESSED);
    await tick();
    await open("t2");
    await sent[0]!.refuse(new Error("signed out"));
    expect(status()).toBe("Port tests was not resumed: signed out");
    expect(JSON.stringify(notice() ?? null)).not.toContain("signed out");
    host.destroy();
  });

  it("is refused when the thread's model changed elsewhere, and says to what", async () => {
    const { host, sent, notice } = await booted();
    host.dispatch("composer.run.resume", PRESSED);
    await tick();
    const message = "This thread changed elsewhere. Check it and send again.";
    await sent[0]!.refuse(
      Object.assign(new Error(message), {
        cause: {
          message,
          detail: { code: "selection-stale", selectionRevision: 5, modelSelection: CODEX },
        },
      }),
    );
    expect(sent).toHaveLength(1);
    expect(JSON.stringify(notice())).toMatch(
      /Not resumed: This thread moved to .*5.* on Codex elsewhere\. Check it and resume again\./,
    );
    host.destroy();
  });

  it("resumes a thread that is not open, from its menu", async () => {
    const { host, sent, open } = await booted();
    await open("t2");
    host.dispatch("composer.run.resume", { threadId: "t1" });
    await tick();
    expect(sent.map(({ to, selection }) => [to.id, selection])).toEqual([["t1", OPUS]]);
    host.destroy();
  });

  it("resumes nothing for a run the thread has moved past, or a thread no limit stopped", async () => {
    const { host, sent, open, status } = await booted();
    host.dispatch("composer.run.resume", { threadId: "t1", runId: "run-before" });
    expect(status()).toBe("Nothing to resume.");
    await open("t2");
    host.dispatch("composer.run.resume");
    await tick();
    expect(status()).toBe("Nothing to resume.");
    expect(sent).toEqual([]);
    host.destroy();
  });

  it("is not sent beside a message already on its way, which goes on from the limit too", async () => {
    const { host, sent } = await booted();
    host.dispatch("composer.text.set", { text: "carry on" });
    host.dispatch("composer.submit");
    await tick();
    host.dispatch("composer.run.resume", PRESSED);
    await tick();
    expect(sent.map(({ text }) => text)).toEqual(["carry on"]);
    host.destroy();
  });
});
