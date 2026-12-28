import type { InteractionUpdate, SendOptions, StoredSdkCredentials } from "@cursor/sdk";
import { describe, expect, it } from "bun:test";

import type { AgentOptions } from "@cursor/sdk";

import {
  findActiveRun,
  makeCursorAcp,
  makeUpdateTranslator,
  type CursorSdk,
  type RunPage,
} from "./agent.ts";
import type { Host } from "./host.ts";

const credentials: StoredSdkCredentials = {
  version: 1,
  backendUrl: "https://api.cursor.test",
  apiKey: "key-1",
  createdAtMs: 0,
};

/** A Cursor SDK whose runs replay `updates` and finish (or wait for cancel). */
function fakeSdk(updates: ReadonlyArray<InteractionUpdate>) {
  let stored: StoredSdkCredentials | undefined;
  const sent: Array<{ message: string; options: SendOptions }> = [];
  let finishLogin = () => {};
  const sdk: CursorSdk = {
    version: "test",
    envApiKey: undefined,
    store: {
      load: async () => stored,
      save: async (next) => {
        stored = next;
      },
      clear: async () => {
        stored = undefined;
      },
    },
    listModels: async () => [{ id: "gpt-9", displayName: "GPT 9" }],
    login: ({ store, signal, onLoginUrl }) =>
      new Promise((resolve, reject) => {
        signal.addEventListener("abort", () => reject(new Error("login declined")));
        onLoginUrl("https://cursor.test/login");
        finishLogin = () => void store.save(credentials).then(resolve);
      }),
    createAgent: async () => agent,
    resumeAgent: async () => agent,
    useHttp1: () => {},
    isAuthError: () => false,
  };
  let cancelled: (() => void) | undefined;
  const agent = {
    agentId: "agent-1",
    close: () => {},
    send: async (given: string | { text: string }, options: SendOptions) => {
      const message = typeof given === "string" ? given : given.text;
      sent.push({ message, options });
      for (const update of updates) await options.onDelta?.({ update });
      // A run cancelled before anyone waits on it still ends cancelled.
      const stopped = new Promise<{ status: string }>((resolve) => {
        cancelled = () => resolve({ status: "cancelled" });
      });
      return {
        // What the client asked last decides, not an interrupted request carried before it.
        wait: () =>
          !message.startsWith("/") && message.split("\n\n").at(-1)?.includes("wait")
            ? stopped
            : Promise.resolve({ status: "finished" }),
        cancel: async () => cancelled?.(),
      };
    },
  };
  // The user finishing the sign-in page.
  return { sdk, sent, finishLogin: () => finishLogin() };
}

/** Lets pending promise callbacks run. */
const settle = async () => {
  for (let i = 0; i < 20; i++) await Promise.resolve();
};

/** Drives the sidecar like a client: requests get ids, replies are collected. */
function client(
  sdk: CursorSdk,
  mode: "full-access" | "text-generation" | "text-generation-unsandboxed" = "full-access",
  trusted = true,
  host: Host = { env: { HOME: "/nonexistent" } },
) {
  const out: Array<Record<string, unknown>> = [];
  const acp = makeCursorAcp({ sdk, mode, trusted, host, write: (m) => out.push(m as never) });
  let id = 0;
  const call = async (method: string, params: object = {}) => {
    const mine = ++id;
    await acp.receive({ id: mine, method, params: params as Record<string, unknown> });
    return out.find((m) => m.id === mine) as { result?: any; error?: any };
  };
  return { acp, out, call };
}

describe("Cursor over ACP", () => {
  it("asks for a sign-in, signs in through a URL the client opens, then opens sessions", async () => {
    const { sdk, finishLogin } = fakeSdk([]);
    const { acp, out, call } = client(sdk);

    const init = await call("initialize");
    expect(init.result.authMethods).toEqual([expect.objectContaining({ id: "cursor-login" })]);
    expect((await call("session/new", { cwd: "/work" })).error.code).toBe(-32000);

    const signingIn = acp.receive({ id: 100, method: "authenticate", params: {} });
    await settle();
    const elicitation = out.find((m) => m.method === "elicitation/create") as any;
    expect(elicitation.params).toMatchObject({ mode: "url", url: "https://cursor.test/login" });
    await acp.receive({ id: elicitation.id, result: { action: "accept" } });
    finishLogin();
    await signingIn;
    expect(out.find((m) => m.id === 100)).toMatchObject({ result: {} });

    const session = await call("session/new", { cwd: "/work" });
    expect(session.result.sessionId).toBe("agent-1");
    expect(session.result.configOptions[0].options).toEqual([
      { value: "default", name: "Auto" },
      { value: "gpt-9", name: "GPT 9" },
    ]);
  });

  it("streams a run as messages and tool calls, split around each tool", async () => {
    const shell = { type: "shell", args: { command: "ls" } };
    const { sdk, sent } = fakeSdk([
      { type: "text-delta", text: "Let me look." },
      { type: "tool-call-started", callId: "c1", toolCall: shell },
      {
        type: "tool-call-completed",
        callId: "c1",
        toolCall: {
          ...shell,
          result: { status: "success", value: { stdout: "a.txt", stderr: "" } },
        },
      },
      { type: "text-delta", text: "Found a.txt." },
    ] as unknown as ReadonlyArray<InteractionUpdate>);
    await sdk.store.save(credentials);
    const { out, call } = client(sdk);
    await call("session/new", { cwd: "/work" });
    await call("session/set_config_option", {
      sessionId: "agent-1",
      configId: "model",
      value: "gpt-9",
    });

    const reply = await call("session/prompt", {
      sessionId: "agent-1",
      prompt: [{ type: "text", text: "list files" }],
    });

    expect(reply.result).toEqual({ stopReason: "end_turn" });
    expect(sent[0]).toMatchObject({ message: "list files", options: { model: { id: "gpt-9" } } });
    const updates = out
      .filter((m) => m.method === "session/update")
      .map((m: any) => m.params.update);
    expect(updates.map((u) => [u.sessionUpdate, u.messageId ?? u.toolCallId])).toEqual([
      ["agent_message_chunk", "segment-1"],
      ["tool_call", "c1"],
      ["tool_call_update", "c1"],
      ["agent_message_chunk", "segment-3"],
    ]);
    expect(updates[2]).toMatchObject({
      status: "completed",
      kind: "execute",
      rawInput: { command: "ls" },
      content: [{ type: "content", content: { type: "text", text: "a.txt" } }],
    });
  });

  it("reports a subagent's result as what the subagent said", async () => {
    const task = { type: "task", args: { description: "Survey", prompt: "List the modules" } };
    const { sdk } = fakeSdk([
      { type: "tool-call-started", callId: "t1", toolCall: task },
      {
        type: "tool-call-completed",
        callId: "t1",
        toolCall: {
          ...task,
          result: {
            status: "success",
            value: {
              conversationSteps: [
                { type: "assistantMessage", message: { text: "lib has three modules" } },
                { type: "toolCall" },
              ],
              resultSuffix: "Agent finished.",
            },
          },
        },
      },
    ] as unknown as ReadonlyArray<InteractionUpdate>);
    await sdk.store.save(credentials);
    const { out, call } = client(sdk);
    await call("session/new", { cwd: "/work" });
    await call("session/prompt", {
      sessionId: "agent-1",
      prompt: [{ type: "text", text: "survey the code" }],
    });

    const updates = out
      .filter((m) => m.method === "session/update")
      .map((m: any) => m.params.update);
    expect(updates[0]).toMatchObject({ sessionUpdate: "tool_call", title: "task" });
    expect(updates[1]).toMatchObject({
      status: "completed",
      rawInput: { prompt: "List the modules" },
      content: [
        {
          type: "content",
          content: { type: "text", text: "lib has three modules\nAgent finished." },
        },
      ],
    });
  });

  it("streams ordinary text before its first newline, and still hides a pure transport error", () => {
    const shown: Array<string> = [];
    const updates = makeUpdateTranslator((update) => {
      const text = (update as { content?: { text?: string } }).content?.text;
      if (text !== undefined) shown.push(text);
    });
    const delta = (text: string) =>
      updates({ type: "text-delta", text } as unknown as InteractionUpdate);

    // No newline yet, and already not a transport error: it streams at once.
    delta("Hello there");
    expect(shown).toEqual(["Hello there"]);

    // Still a possible transport error prefix: held, until it proves ordinary.
    shown.length = 0;
    const held = makeUpdateTranslator((update) => {
      const text = (update as { content?: { text?: string } }).content?.text;
      if (text !== undefined) shown.push(text);
    });
    const heldDelta = (text: string) =>
      held({ type: "text-delta", text } as unknown as InteractionUpdate);
    heldDelta("Error: Retr");
    expect(shown).toEqual([]);
    heldDelta("iableError: [internal] a note about errors");
    expect(shown).toEqual(["Error: RetriableError: [internal] a note about errors"]);

    // The server error itself, in pieces, is never shown as a reply.
    shown.length = 0;
    const failed = makeUpdateTranslator((update) => {
      const text = (update as { content?: { text?: string } }).content?.text;
      if (text !== undefined) shown.push(text);
    });
    failed({
      type: "text-delta",
      text: "Something went wrong communicating with the server. Please try again.",
    } as unknown as InteractionUpdate);
    expect(shown).toEqual([]);
    expect(failed.finish({ status: "finished" })).toMatchObject({
      message: "Provider turn failed.",
    });
  });

  // Review of #1284.
  it("keeps only a file's reference as a read's result, not its content", () => {
    const sent: Array<Record<string, unknown>> = [];
    const updates = makeUpdateTranslator((update) => sent.push(update as never));
    const toolCall = (result: unknown) => ({
      type: "read",
      args: { path: "/work/big.txt" },
      result,
    });
    updates({
      type: "tool-call-completed",
      callId: "r1",
      toolCall: toolCall({ status: "success", value: { content: "x".repeat(50_000) } }),
    } as unknown as InteractionUpdate);
    const done = sent.find((u) => u.sessionUpdate === "tool_call_update") as any;
    expect(done.rawOutput.results).toEqual([{ fileName: "/work/big.txt" }]);
  });

  it("still fails the turn on a transport error while /compact hides the reply", () => {
    const sent: Array<Record<string, unknown>> = [];
    const updates = makeUpdateTranslator(
      (update) => sent.push(update as never),
      () => {},
      { suppressText: true },
    );
    updates({
      type: "text-delta",
      text: "Something went wrong communicating with the server. Please try again.",
    } as unknown as InteractionUpdate);
    expect(updates.finish({ status: "finished" })).toMatchObject({
      message: "Provider turn failed.",
    });
    expect(sent).toEqual([]);
  });

  it("fails a /compact whose only reply is a transport error in the run's result", () => {
    const sent: Array<Record<string, unknown>> = [];
    const updates = makeUpdateTranslator(
      (update) => sent.push(update as never),
      () => {},
      { suppressText: true },
    );
    expect(
      updates.finish({
        status: "finished",
        result: "Something went wrong communicating with the server. Please try again.",
      }),
    ).toMatchObject({ message: "Provider turn failed." });
    expect(sent).toEqual([]);
  });

  it("shows nothing of a late-resumed /compact reply either", () => {
    const sent: Array<Record<string, unknown>> = [];
    const updates = makeUpdateTranslator(
      (update) => sent.push(update as never),
      () => {},
      { suppressText: true },
    );
    updates({ type: "turn-ended" } as unknown as InteractionUpdate);
    expect(
      updates.finish({
        status: "error",
        result: "Compacted.",
        error: { message: "repeated resume attempts made no progress" },
      }),
    ).toBeUndefined();
    expect(sent).toEqual([]);
  });

  const failure = "Something went wrong communicating with the server. Please try again.";
  const translator = () => {
    const sent: Array<Record<string, any>> = [];
    const updates = makeUpdateTranslator((update) => sent.push(update as never));
    const push = (update: object) => updates(update as unknown as InteractionUpdate);
    return { sent, updates, push };
  };

  it("keeps an earlier transport failure through a whitespace-only segment", () => {
    const { updates, push } = translator();
    push({ type: "text-delta", text: "Commentary" });
    push({ type: "thinking-delta", text: "hm" });
    push({ type: "text-delta", text: failure });
    push({ type: "thinking-delta", text: "hm" });
    push({ type: "text-delta", text: "  \n" });
    push({ type: "turn-ended" });
    expect(updates.finish({ status: "finished" })).toMatchObject({
      message: "Provider turn failed.",
    });
  });

  it("does not turn a transport failure into a late-resumed success", () => {
    const { updates, push } = translator();
    push({ type: "text-delta", text: failure });
    push({ type: "turn-ended" });
    expect(
      updates.finish({
        status: "error",
        error: { message: "repeated resume attempts made no progress" },
      }),
    ).toMatchObject({ message: "repeated resume attempts made no progress" });
  });

  it("does not close an unfinished plan or todo list as an interrupted tool", () => {
    const { sent, updates, push } = translator();
    push({
      type: "tool-call-started",
      callId: "p1",
      toolCall: { type: "createPlan", args: { plan: "Do it" } },
    });
    push({
      type: "tool-call-started",
      callId: "t1",
      toolCall: { type: "updateTodos", args: { todos: [] } },
    });
    updates.finish({ status: "cancelled" });
    expect(sent.map((update) => update.sessionUpdate)).toEqual(["proposed_plan", "plan"]);
  });

  it("times out the post-login catalog request instead of hanging the sign-in", async () => {
    const { sdk, finishLogin } = fakeSdk([]);
    const hanging: CursorSdk = { ...sdk, listModels: () => new Promise(() => {}) };
    const out: Array<Record<string, unknown>> = [];
    const acp = makeCursorAcp({
      host: { env: { HOME: "/nonexistent" } },
      sdk: hanging,
      mode: "full-access",
      catalogTimeoutMs: 20,
      write: (m) => out.push(m as never),
    });
    const signingIn = acp.receive({ id: 100, method: "authenticate", params: {} });
    await settle();
    finishLogin();
    await signingIn;
    expect(out.find((m) => m.id === 100)).toMatchObject({ result: {} });
  });

  it("gives a probe's model list the longer wait its checks are given", async () => {
    const open = async (_meta: object) => {
      const { sdk } = fakeSdk([]);
      await sdk.store.save(credentials);
      const answers: Array<() => void> = [];
      const out: Array<Record<string, unknown>> = [];
      const acp = makeCursorAcp({
        host: { env: { HOME: "/nonexistent" } },
        sdk: {
          ...sdk,
          listModels: async (key) => {
            await new Promise<void>((resolve) => answers.push(resolve));
            return sdk.listModels(key);
          },
        },
        mode: "full-access",
        catalogTimeoutMs: 1,
        write: (m) => out.push(m as never),
      });
      const opening = acp.receive({
        id: 1,
        method: "session/new",
        params: { cwd: "/work", _meta },
      });
      // Both of the short waits are over by now; the longer one is not.
      // @effect-diagnostics-next-line globalTimers:off - a plain timer outlasts the agent's own.
      await new Promise((resolve) => setTimeout(resolve, 30));
      for (const answer of answers) answer();
      await opening;
      return (out.find((m) => m.id === 1) as { result?: any }).result._meta.catalogError;
    };

    expect(await open({ probe: true })).toBe("timeout");
    expect(await open({ probe: true, catalogTimeoutMs: 60_000 })).toBeUndefined();
    // A thread's own session never waits longer.
    expect(await open({ catalogTimeoutMs: 60_000 })).toBe("timeout");
  });

  it("asks for a model list that timed out once more, for a probe alone", async () => {
    // What each read does, in turn: hang, fail or (when none is left) answer.
    const open = async (reads: Array<"hang" | "fail">, params: object) => {
      const { sdk } = fakeSdk([]);
      await sdk.store.save(credentials);
      let asked = 0;
      const out: Array<Record<string, unknown>> = [];
      const acp = makeCursorAcp({
        host: { env: { HOME: "/nonexistent" } },
        sdk: {
          ...sdk,
          listModels: (key) => {
            const read = reads[asked++];
            if (read === "hang") return new Promise(() => {});
            if (read === "fail") return Promise.reject(new Error("socket hang up"));
            return sdk.listModels(key);
          },
        },
        mode: "full-access",
        catalogTimeoutMs: 5,
        write: (m) => out.push(m as never),
      });
      await acp.receive({ id: 1, method: "session/new", params: { cwd: "/work", ...params } });
      const { result } = out.find((m) => m.id === 1) as { result?: any };
      return {
        asked,
        error: result._meta.catalogError,
        models: result.configOptions[0].options.map((option: { value: string }) => option.value),
      };
    };
    const probe = { _meta: { probe: true } };

    expect(await open(["hang"], probe)).toEqual({
      asked: 2,
      error: undefined,
      models: ["default", "gpt-9"],
    });
    expect(await open(["hang", "hang"], probe)).toMatchObject({ asked: 2, error: "timeout" });
    expect(await open(["fail"], probe)).toMatchObject({ asked: 1, error: "failed" });
    expect(await open(["hang"], {})).toMatchObject({ asked: 1, error: "timeout" });
  });

  it("passes on what a running shell prints as it prints it, and nothing twice", () => {
    const seen: Array<unknown> = [];
    const updates = makeUpdateTranslator((update) => seen.push(update));
    const push = (update: unknown) => updates(update as InteractionUpdate);
    const shell = { type: "shell", args: { command: "npm test" } };
    push({ type: "shell-output-delta", event: { case: "stdout", value: { data: "too early" } } });
    push({ type: "tool-call-started", callId: "s1", toolCall: shell });
    seen.length = 0;
    // The shapes the SDK sends: an empty chunk has no `data`.
    push({ type: "shell-output-delta", event: { case: "start", value: {} } });
    push({ type: "shell-output-delta", event: { case: "stdout", value: { data: "one\n" } } });
    push({ type: "shell-output-delta", event: { case: "stdout", value: {} } });
    push({ type: "shell-output-delta", event: { case: "stderr", value: { data: "two\n" } } });
    push({ type: "shell-output-delta", event: { case: "exit", value: { code: 1 } } });
    push({ type: "shell-output-delta", event: {} });

    const printed = (outputDelta: string) => ({
      sessionUpdate: "tool_call_update",
      toolCallId: "s1",
      status: "in_progress",
      _meta: { outputDelta },
    });
    expect(seen).toEqual([printed("one\n"), printed("two\n")]);
  });

  it("forwards Cursor's error code, and only rewrites a model the account does not offer", async () => {
    const { sdk } = fakeSdk([]);
    await sdk.store.save(credentials);
    let failure: { message: string; code?: string } = { message: "boom" };
    const failing: CursorSdk = {
      ...sdk,
      createAgent: async () => ({
        agentId: "agent-1",
        close: () => {},
        send: async () => ({
          wait: async () => ({ status: "error", error: failure }),
          cancel: async () => {},
        }),
      }),
    };
    const { call } = client(failing);
    await call("session/new", { cwd: "/work" });
    const prompt = () =>
      call("session/prompt", {
        sessionId: "agent-1",
        prompt: [{ type: "text", text: "go" }],
      });

    failure = { message: "Model Blocked by your admin", code: "model_blocked" };
    const blocked = await prompt();
    expect(blocked.error.data).toEqual({ code: "model_blocked" });
    expect(blocked.error.message).toBe("Model Blocked by your admin");

    // A transient failure is not rewritten as "choose another model".
    failure = { message: "The model is temporarily unavailable" };
    expect((await prompt()).error.message).toBe("The model is temporarily unavailable");
    failure = { message: "model produced invalid tool call" };
    expect((await prompt()).error.message).toBe("model produced invalid tool call");

    failure = { message: "Invalid parameters for registry model: model not found" };
    expect((await prompt()).error.message).toContain("is not one this Cursor account offers");
  });

  it("names every setting source and passes HAL-C2's MCP servers at creation", async () => {
    const { sdk, sent } = fakeSdk([]);
    await sdk.store.save(credentials);
    const created: Array<AgentOptions> = [];
    const counting: CursorSdk = {
      ...sdk,
      createAgent: async (options) => {
        created.push(options);
        return sdk.createAgent(options);
      },
    };
    const { call } = client(counting);
    await call("session/new", {
      cwd: "/work",
      mcpServers: [{ type: "http", name: "hal-c2", url: "http://127.0.0.1:3780/mcp", headers: [] }],
    });

    expect(created).toHaveLength(1);
    // Without sources the SDK loads no CLI settings at all — the user's own
    // MCP servers, rules and skills with them.
    expect(created[0]?.local?.settingSources).toEqual([
      "project",
      "user",
      "team",
      "mdm",
      "plugins",
    ]);
    expect(Object.keys(created[0]?.mcpServers ?? {})).toEqual(["hal-c2"]);

    // A send names no servers: the SDK would turn them into an override
    // replacing the settings' own instead of joining them.
    await call("session/prompt", {
      sessionId: "agent-1",
      prompt: [{ type: "text", text: "hello" }],
    });
    expect(sent).toHaveLength(1);
    expect(sent[0]?.options.mcpServers).toBeUndefined();
  });

  it("defers Cursor's project setting source while the workspace is untrusted", async () => {
    const { sdk } = fakeSdk([]);
    await sdk.store.save(credentials);
    const created: Array<AgentOptions> = [];
    const counting: CursorSdk = {
      ...sdk,
      createAgent: async (options) => {
        created.push(options);
        return sdk.createAgent(options);
      },
    };
    const { call } = client(counting, "full-access", false);
    await call("session/new", {
      cwd: "/work",
      mcpServers: [
        { type: "http", name: "hal-c2", url: "http://127.0.0.1:3780/mcp", headers: [] },
        { name: "github", command: "github-mcp", args: [], env: [] },
      ],
    });

    expect(created[0]?.local?.settingSources).toEqual(["user", "team", "mdm", "plugins"]);
    // Trust defers the repository's servers, never the MC's: HAL-C2's and the user's connectors stay.
    expect(Object.keys(created[0]?.mcpServers ?? {}).toSorted()).toEqual(["github", "hal-c2"]);
  });

  it("reads the account only for a probe, and refuses it before any agent exists", async () => {
    const { sdk } = fakeSdk([]);
    await sdk.store.save(credentials);
    let meCalls = 0;
    let agentsCreated = 0;
    const counting: CursorSdk = {
      ...sdk,
      me: async () => {
        meCalls++;
        throw new Error("network unreachable");
      },
      createAgent: async (options) => {
        agentsCreated++;
        return sdk.createAgent(options);
      },
    };
    const { call } = client(counting);

    // A real thread's session never asks the account endpoint.
    const session = await call("session/new", { cwd: "/work" });
    expect(session.result.sessionId).toBe("agent-1");
    expect(meCalls).toBe(0);
    expect(agentsCreated).toBe(1);

    // The probe does, and a sign-in it cannot confirm fails the probe —
    // before a second agent is created and orphaned.
    const probe = await call("session/new", { cwd: "/work", _meta: { probe: true } });
    expect(probe.error.message).toBe("Could not verify the Cursor sign-in. Try again.");
    expect(meCalls).toBe(1);
    expect(agentsCreated).toBe(1);
  });

  // The words of `@cursor/sdk` 1.2.0 itself, which gives this failure no code or class.
  const refusal =
    "Local SDK sandboxing was requested, but sandboxing is not supported in this environment. " +
    "Disable local.sandboxOptions.enabled or remove ~/.cursor/sandbox.json to run without sandboxing.";

  /** Text generation whose SDK fails with `message` at one step of the run. */
  const failing = async (step: "create" | "send" | "wait" | "result", message: string) => {
    const base = fakeSdk([]);
    await base.sdk.store.save(credentials);
    const fail = async () => {
      throw new Error(message);
    };
    const { call } = client(
      {
        ...base.sdk,
        createAgent: async (options) =>
          step === "create"
            ? fail()
            : {
                ...(await base.sdk.createAgent(options)),
                send: async () =>
                  step === "send"
                    ? fail()
                    : {
                        wait: async () =>
                          step === "wait" ? fail() : { status: "error", error: { message } },
                        cancel: async () => {},
                      },
              },
      },
      "text-generation",
    );
    const opened = await call("session/new", { cwd: "/work" });
    return step === "create"
      ? opened.error
      : (
          await call("session/prompt", {
            sessionId: "agent-1",
            prompt: [{ type: "text", text: "title" }],
          })
        ).error;
  };

  it("marks the failure in which Cursor's own sandbox refused to start, whichever step meets it", async () => {
    for (const step of ["create", "send", "wait", "result"] as const)
      expect(await failing(step, refusal)).toMatchObject({
        message: refusal,
        data: { sandboxRefused: true },
      });
  });

  it("marks no failure that only mentions a sandbox", async () => {
    for (const step of ["create", "send", "wait", "result"] as const)
      for (const message of [
        "getaddrinfo ENOTFOUND api.sandbox.example.test",
        `The model said: ${refusal}`,
      ]) {
        const error = await failing(step, message);
        expect(error.message).toBe(message);
        expect(error.data?.sandboxRefused).toBeUndefined();
      }
  });

  it("explains a usage limit on the unsandboxed text-generation retry too", async () => {
    const { sdk } = fakeSdk([]);
    await sdk.store.save(credentials);
    const limited: CursorSdk = {
      ...sdk,
      createAgent: async () => ({
        agentId: "agent-1",
        close: () => {},
        send: async () => ({
          wait: async () => ({
            status: "error",
            error: { message: "You have reached your usage limit" },
          }),
          cancel: async () => {},
        }),
      }),
    };
    const { call } = client(limited, "text-generation-unsandboxed");
    await call("session/new", { cwd: "/work" });
    const reply = await call("session/prompt", {
      sessionId: "agent-1",
      prompt: [{ type: "text", text: "title please" }],
    });
    expect(reply.error.message).toBe(
      "Cursor usage limit reached. Try again later or choose another text-generation provider.",
    );
  });

  it("cancels a running prompt", async () => {
    const { sdk } = fakeSdk([]);
    await sdk.store.save(credentials);
    const { acp, out, call } = client(sdk);
    await call("session/new", { cwd: "/work" });

    const running = acp.receive({
      id: 50,
      method: "session/prompt",
      params: { sessionId: "agent-1", prompt: [{ type: "text", text: "wait here" }] },
    });
    await settle();
    await acp.receive({ method: "session/cancel", params: { sessionId: "agent-1" } });
    await running;
    expect(out.find((m) => m.id === 50)).toMatchObject({ result: { stopReason: "cancelled" } });
  });

  it("stops a run that a Stop came for while it was being sent", async () => {
    const { sdk: base, sent } = fakeSdk([]);
    let release = () => {};
    const gate = new Promise<void>((resolve) => (release = resolve));
    const slow = async (options: AgentOptions) => {
      const agent = await base.createAgent(options);
      return {
        ...agent,
        send: async (message: string | { text: string }, sendOptions: SendOptions) => {
          await gate;
          return agent.send(message as string, sendOptions);
        },
      };
    };
    const sdk = { ...base, createAgent: slow };
    await sdk.store.save(credentials);
    const { acp, out, call } = client(sdk);
    await call("session/new", { cwd: "/work" });
    const running = acp.receive({
      id: 50,
      method: "session/prompt",
      params: { sessionId: "agent-1", prompt: [{ type: "text", text: "wait here" }] },
    });
    await settle();
    await acp.receive({ method: "session/cancel", params: { sessionId: "agent-1" } });
    release();
    await running;
    expect(sent.map((s) => s.message)).toEqual(["wait here"]);
    expect(out.find((m) => m.id === 50)).toMatchObject({ result: { stopReason: "cancelled" } });
  });

  // Upstream #32583: Cursor drops a cancelled run, its prompt too, from the agent's history.
  describe("a prompt that was interrupted", () => {
    const opened = async () => {
      const { sdk, sent } = fakeSdk([]);
      await sdk.store.save(credentials);
      const { acp, call } = client(sdk);
      await call("session/new", { cwd: "/work" });
      const params = (text: string) => ({
        sessionId: "agent-1",
        prompt: [{ type: "text", text }],
      });
      const interrupt = async (text: string) => {
        const running = call("session/prompt", params(text));
        await settle();
        await acp.receive({ method: "session/cancel", params: { sessionId: "agent-1" } });
        await running;
      };
      const say = (text: string) => call("session/prompt", params(text));
      return { sent: () => sent.map((s) => s.message), interrupt, say, call };
    };

    it("goes with the next message, and with that one alone", async () => {
      const { sent, interrupt, say } = await opened();
      await interrupt("a story about a dog, wait");
      await say("no, a pig");
      await say("now a cow");
      const [, steer, later] = sent();
      expect(steer).toMatch(/was interrupted[\s\S]*a story about a dog, wait[\s\S]*\n\nno, a pig$/);
      expect(later).toBe("now a cow");
    });

    it("is carried on by a steer that is interrupted too", async () => {
      const { sent, interrupt, say } = await opened();
      await interrupt("a story about a dog, wait");
      await interrupt("a pig, wait");
      await say("in verse");
      expect(sent()[2]).toMatch(/a dog, wait[\s\S]*a pig, wait[\s\S]*\n\nin verse$/);
      expect(String(sent()[2]).match(/was interrupted/g)).toHaveLength(1);
    });

    it("waits out a compaction, and follows a slash command", async () => {
      const { sent, interrupt, say } = await opened();
      await interrupt("a story about a dog, wait");
      await say("/compact");
      await say("/review");
      await say("/review");
      expect(sent()[1]).toBe("/compress");
      expect(sent()[2]).toMatch(/^\/review\n\n[\s\S]*was interrupted[\s\S]*a dog, wait$/);
    });

    it("is still there once the client opened the session again", async () => {
      const { sent, interrupt, say, call } = await opened();
      await interrupt("a story about a dog, wait");
      await call("session/load", { sessionId: "agent-1", cwd: "/work" });
      await say("no, a pig");
      expect(sent()[1]).toContain("a story about a dog, wait");
    });
  });
});

/** A run list of `runs` in pages of `size`, with cursors that are page offsets. */
function pagedRuns(runs: ReadonlyArray<{ id: string; status: string }>, size: number) {
  const asked: Array<string | undefined> = [];
  const list = async (cursor: string | undefined): Promise<RunPage> => {
    asked.push(cursor);
    const start = cursor === undefined ? 0 : Number(cursor);
    const next = start + size;
    return {
      items: runs.slice(start, next),
      ...(next < runs.length ? { nextCursor: String(next) } : {}),
    };
  };
  return { list, asked };
}

describe("finding the run a restart left running", () => {
  // Every run-list length and page size up to the bounds, with the running run at
  // every position (or none): the walk reads each page once and finds the newest
  // running run wherever it sits (upstream #24540).
  it("finds the current run for any page count and position", async () => {
    for (const size of [1, 2, 3, 7, 50]) {
      for (let total = 0; total <= 130; total++) {
        for (let at = -1; at < total; at++) {
          const runs = Array.from({ length: total }, (_, i) => ({
            id: `run-${i}`,
            status: i === at ? "running" : i % 5 === 0 ? "cancelled" : "finished",
          }));
          const { list, asked } = pagedRuns(runs, size);
          const found = await findActiveRun(list);
          expect(found?.id).toBe(at < 0 ? undefined : `run-${at}`);
          expect(asked.length).toBe(Math.max(1, Math.ceil(total / size)));
        }
      }
    }
  });

  it("takes the newest of several running runs", async () => {
    const runs = Array.from({ length: 120 }, (_, i) => ({
      id: `run-${i}`,
      status: i === 3 || i === 77 ? "running" : "finished",
    }));
    expect((await findActiveRun(pagedRuns(runs, 50).list))?.id).toBe("run-77");
  });

  // A list whose cursor leads back to a page already read, after any number of
  // pages, ends the walk instead of reading pages forever.
  it("never loops on a repeated cursor", async () => {
    for (let pages = 1; pages <= 12; pages++) {
      for (let back = 0; back < pages; back++) {
        let calls = 0;
        const found = await findActiveRun(async (cursor) => {
          calls++;
          if (calls > 100) throw new Error("the walk looped");
          const page = cursor === undefined ? 0 : Number(cursor);
          const next = page + 1 < pages ? page + 1 : back;
          return {
            items: [{ id: `run-${page}`, status: page === pages - 1 ? "running" : "finished" }],
            nextCursor: String(next),
          };
        });
        expect(found?.id).toBe(`run-${pages - 1}`);
        expect(calls).toBeLessThanOrEqual(pages + 1);
      }
    }
  });
});

describe("a resumed Cursor session whose run outlived its process", () => {
  /**
   * An agent whose store still lists `orphan` as running among `older` runs; each
   * cancel of a run first waits for `cancelling`.
   */
  function blocked(older: number, cancelling: () => Promise<void> = async () => {}) {
    const { sdk, sent } = fakeSdk([]);
    const runs = [
      ...Array.from({ length: older }, (_, i) => ({ id: `old-${i}`, status: "finished" })),
      { id: "orphan", status: "running" },
    ];
    const cancelled: string[] = [];
    const make = async () => {
      const agent = await sdk.createAgent({} as AgentOptions);
      return {
        ...agent,
        send: async (message: string | { text: string }, options: SendOptions) => {
          if (runs.some((run) => run.status === "running"))
            throw new Error("Agent agent-1 already has active run orphan");
          return agent.send(message as string, options);
        },
        listRuns: pagedRuns(runs, 50).list,
        cancelRun: async (runId: string) => {
          await cancelling();
          cancelled.push(runId);
          for (const run of runs) if (run.id === runId) run.status = "cancelled";
        },
      };
    };
    return { sdk: { ...sdk, createAgent: make, resumeAgent: make }, sent, cancelled };
  }

  const prompt = { sessionId: "agent-1", prompt: [{ type: "text", text: "hello" }] };

  it("cancels the run on the last page of a long history and sends again", async () => {
    const { sdk, sent, cancelled } = blocked(60);
    await sdk.store.save(credentials);
    const { call } = client(sdk);
    await call("session/resume", { sessionId: "agent-1", cwd: "/work" });
    expect((await call("session/prompt", prompt)).result).toEqual({ stopReason: "end_turn" });
    expect(cancelled).toEqual(["orphan"]);
    expect(sent.map((s) => s.message)).toEqual(["hello"]);
  });

  it("does not send again after a Stop that came while the old run was cancelled", async () => {
    let release = () => {};
    const gate = new Promise<void>((resolve) => (release = resolve));
    const { sdk, sent, cancelled } = blocked(60, () => gate);
    await sdk.store.save(credentials);
    const { acp, out, call } = client(sdk);
    await call("session/resume", { sessionId: "agent-1", cwd: "/work" });
    const running = acp.receive({ id: 50, method: "session/prompt", params: prompt });
    await settle();
    await acp.receive({ method: "session/cancel", params: { sessionId: "agent-1" } });
    release();
    await running;
    expect(out.find((m) => m.id === 50)).toMatchObject({ result: { stopReason: "cancelled" } });
    expect(cancelled).toEqual(["orphan"]);
    expect(sent).toEqual([]);
  });

  it("leaves a new session's refused send to fail", async () => {
    const { sdk, cancelled } = blocked(0);
    await sdk.store.save(credentials);
    const { call } = client(sdk);
    await call("session/new", { cwd: "/work" });
    expect((await call("session/prompt", prompt)).error.message).toMatch(/already has active run/);
    expect(cancelled).toEqual([]);
  });
});

describe("a Cursor session whose thread moved into a worktree", () => {
  function resumes() {
    const { sdk } = fakeSdk([]);
    const resumed: Array<{
      agentId: string;
      cwd: string | undefined;
      storeCwd: string | undefined;
    }> = [];
    const resumeAgent: CursorSdk["resumeAgent"] = async (agentId, options, storeCwd) => {
      resumed.push({ agentId, cwd: options.local?.cwd, storeCwd });
      return sdk.resumeAgent(agentId, options, storeCwd);
    };
    return { sdk: { ...sdk, resumeAgent }, resumed };
  }

  it("resumes from the store of the folder the session started in", async () => {
    const { sdk, resumed } = resumes();
    await sdk.store.save(credentials);
    const { call } = client(sdk);
    await call("session/resume", {
      sessionId: "agent-1",
      cwd: "/work/.worktrees/fix",
      _meta: { sessionCwd: "/work" },
    });
    expect(resumed).toEqual([
      { agentId: "agent-1", cwd: "/work/.worktrees/fix", storeCwd: "/work" },
    ]);
  });

  it("resumes from its own folder when the session never moved", async () => {
    const { sdk, resumed } = resumes();
    await sdk.store.save(credentials);
    const { call } = client(sdk);
    await call("session/resume", {
      sessionId: "agent-1",
      cwd: "/work",
      _meta: { sessionCwd: "/work" },
    });
    await call("session/resume", { sessionId: "agent-1", cwd: "/work" });
    expect(resumed.map((r) => r.storeCwd)).toEqual([undefined, undefined]);
  });
});

describe("a Cursor run's token usage", () => {
  const turn = (input: number, output: number, reasoningTokens?: number) =>
    ({
      type: "turn-ended",
      usage: {
        inputTokens: input,
        outputTokens: output,
        cacheReadTokens: 100,
        cacheWriteTokens: 10,
        ...(reasoningTokens === undefined ? {} : { reasoningTokens }),
      },
    }) as InteractionUpdate;

  function usage(fill: { usedTokens: number; maxTokens: number } | undefined) {
    const { sdk } = fakeSdk([turn(1_000, 200, 50), turn(2_000, 300)]);
    const withFill = async (options: AgentOptions) => ({
      ...(await sdk.createAgent(options)),
      contextUsage: async () => fill,
    });
    return { ...sdk, createAgent: withFill };
  }

  const prompt = { sessionId: "agent-1", prompt: [{ type: "text", text: "hello" }] };

  it("adds up every turn of the run and reports the context fill before answering", async () => {
    const sdk = usage({ usedTokens: 8_304, maxTokens: 200_000 });
    await sdk.store.save(credentials);
    const { call, out } = client(sdk);
    await call("session/new", { cwd: "/work" });
    const answer = await call("session/prompt", prompt);
    expect(answer.result).toEqual({
      stopReason: "end_turn",
      usage: {
        totalTokens: 3_500,
        inputTokens: 3_000,
        outputTokens: 500,
        cachedReadTokens: 200,
        cachedWriteTokens: 20,
        thoughtTokens: 50,
      },
    });
    const meter = out.findIndex((m: any) => m.params?.update?.sessionUpdate === "usage_update");
    expect((out[meter] as any).params.update).toEqual({
      sessionUpdate: "usage_update",
      used: 8_304,
      size: 200_000,
    });
    expect(meter).toBeLessThan(out.indexOf(answer as never));
  });

  it("reports no fill when Cursor saved none", async () => {
    const sdk = usage(undefined);
    await sdk.store.save(credentials);
    const { call, out } = client(sdk);
    await call("session/new", { cwd: "/work" });
    expect((await call("session/prompt", prompt)).result.usage.totalTokens).toBe(3_500);
    expect(out.some((m: any) => m.params?.update?.sessionUpdate === "usage_update")).toBe(false);
  });
});

describe("a Cursor shell's exit", () => {
  const shell = { type: "shell", args: { command: "npm test" } };
  const exited = (exitCode: number) =>
    [
      { type: "tool-call-started", callId: "c1", toolCall: shell },
      {
        type: "tool-call-completed",
        callId: "c1",
        toolCall: {
          ...shell,
          result: { status: "success", value: { stdout: "out", stderr: "", exitCode } },
        },
      },
    ] as unknown as ReadonlyArray<InteractionUpdate>;
  const lastOf = (updates: ReadonlyArray<InteractionUpdate>, stopped: boolean) => {
    const seen: object[] = [];
    const translate = makeUpdateTranslator(
      (update) => seen.push(update),
      (_child, update) => seen.push(update),
      { stopped: () => stopped },
    );
    for (const update of updates) translate(update);
    return seen.at(-1);
  };

  it("is failed when it is not zero, and keeps the code and output", () => {
    expect(lastOf(exited(0), false)).toMatchObject({ status: "completed" });
    expect(lastOf(exited(2), false)).toMatchObject({
      status: "failed",
      rawOutput: { exitCode: 2 },
      content: [{ content: { text: "out" } }],
    });
    expect(lastOf(exited(2), false)).not.toHaveProperty("_meta");
  });

  it("is interrupted, not failed, when the user stopped the run, a subagent's too", () => {
    const interrupted = { status: "failed", _meta: { interrupted: true } };
    expect(lastOf(exited(143), true)).toMatchObject(interrupted);
    const inSubagent = exited(143).map((taskUpdate) => ({
      type: "tool-call-delta",
      callId: "task-1",
      taskUpdate,
    })) as unknown as ReadonlyArray<InteractionUpdate>;
    expect(lastOf(inSubagent, true)).toMatchObject(interrupted);
    // One that had already ended well stays completed.
    expect(lastOf(exited(0), true)).toMatchObject({ status: "completed" });
  });
});

describe("the model a Cursor run is sent", () => {
  const variant = (effort: string, fast: string, more: object = {}) => ({
    displayName: `${effort} ${fast}`,
    params: [
      { id: "effort", value: effort },
      { id: "fast", value: fast },
    ],
    ...more,
  });
  const parameters = [
    { id: "effort", values: [{ value: "low" }, { value: "high" }, { value: "max" }] },
    { id: "fast", values: [{ value: "false" }, { value: "true" }] },
  ];
  const variants = [
    variant("low", "false"),
    variant("high", "false", { isDefault: true }),
    variant("high", "true"),
    variant("max", "true", { isMaxMode: true }),
  ];
  const selected = async (value: string, params?: ReadonlyArray<object>) => {
    const { sdk, sent } = fakeSdk([]);
    await sdk.store.save(credentials);
    const { call } = client({
      ...sdk,
      listModels: async () => [
        { id: "composer-3", displayName: "Composer 3", aliases: ["composer", "default"] },
        { id: "gpt-9", displayName: "GPT 9", aliases: ["composer-3", "gpt"], parameters, variants },
      ],
    });
    const { result } = await call("session/new", { cwd: "/work" });
    await call("session/set_config_option", {
      sessionId: "agent-1",
      configId: "model",
      value,
      ...(params === undefined ? {} : { _meta: { params } }),
    });
    await call("session/prompt", {
      sessionId: "agent-1",
      prompt: [{ type: "text", text: "hi" }],
    });
    return { model: sent[0]?.options.model, options: result.configOptions[0].options };
  };

  it("has the catalog's default for each parameter the user left unset", async () => {
    const defaults = [
      { id: "effort", value: "high" },
      { id: "fast", value: "false" },
    ];
    expect((await selected("gpt-9")).model).toEqual({ id: "gpt-9", params: defaults });
    expect((await selected("gpt-9", [])).model).toEqual({ id: "gpt-9", params: defaults });
  });

  it("keeps every parameter the user picked", async () => {
    expect((await selected("gpt-9", [{ id: "fast", value: "true" }])).model).toEqual({
      id: "gpt-9",
      params: [
        { id: "fast", value: "true" },
        { id: "effort", value: "high" },
      ],
    });
    // No variant is both max and not fast, so the default is not forced beside the pick.
    expect((await selected("gpt-9", [{ id: "effort", value: "max" }])).model).toEqual({
      id: "gpt-9",
      params: [{ id: "effort", value: "max" }],
      maxMode: true,
    });
  });

  it("is only its id when the catalog lists no parameters for it", async () => {
    expect((await selected("composer-3")).model).toEqual({ id: "composer-3" });
    expect((await selected("unlisted")).model).toEqual({ id: "unlisted" });
  });

  it("is the model an alias names, which the catalog reports", async () => {
    const { model, options } = await selected("gpt");
    expect(model).toMatchObject({ id: "gpt-9" });
    expect(options[2]._meta.aliases).toEqual(["composer-3", "gpt"]);
    // A model's own id, and Auto, are never another model's alias.
    expect((await selected("composer-3")).model).toEqual({ id: "composer-3" });
    expect((await selected("default")).model).toEqual({ id: "default" });
  });

  it("is the model the newest catalog gives an alias to", async () => {
    const { sdk, sent } = fakeSdk([]);
    await sdk.store.save(credentials);
    const catalogs = [
      [{ id: "gpt-9", displayName: "GPT 9", aliases: ["gpt"] }],
      [
        { id: "gpt-9", displayName: "GPT 9" },
        { id: "gpt-10", displayName: "GPT 10", aliases: ["gpt"] },
      ],
    ];
    const { call } = client({
      ...sdk,
      listModels: async () => {
        const next = catalogs.shift();
        if (next === undefined) throw new Error("no answer");
        return next;
      },
    });
    const run = async () => {
      const { result } = await call("session/new", { cwd: "/work" });
      const { sessionId } = result;
      await call("session/set_config_option", { sessionId, configId: "model", value: "gpt" });
      await call("session/prompt", { sessionId, prompt: [{ type: "text", text: "hi" }] });
      return sent.at(-1)?.options.model;
    };
    expect(await run()).toEqual({ id: "gpt-9" });
    expect(await run()).toEqual({ id: "gpt-10" });
    // A list that could not be read leaves the last one standing.
    expect(await run()).toEqual({ id: "gpt-10" });
  });
});
