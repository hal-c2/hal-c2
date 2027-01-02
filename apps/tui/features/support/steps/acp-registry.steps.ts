// providers/acp-registry.feature on the terminal client: what the TUI shows and sends for
// an ACP registry agent's thread. The fake MC answers as the MC's ACP runtime does
// (apps/server-ex/lib/hal_c2/acp/thread_runtime.ex); the steps check what the TUI sent and
// what that answer gave the agent.
import { expect } from "bun:test";

import type { ModelSelection, ServerProvider } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import { PROVIDERS, thread } from "../fakeClient.ts";
import { hostState, openThread, recorded, timelineText } from "../threadWorld.ts";
import {
  addItem,
  NOW_MS,
  setItem,
  setRequest,
  settleRun,
  startRun,
  sync,
  time,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { pressKey, settle, typeText } from "../world.ts";
import { callsTo, composer, prepareHost } from "./composer.steps.ts";
import { chooseInPicker, openModelPicker } from "./controls.steps.ts";

/** One agent process the fake MC started: the native session it resumed, and its model. */
interface AgentSession {
  readonly resumed: string | null;
  readonly model: string;
}

interface AcpWorld extends TurnWorld {
  /** The agent's processes, in the order the fake MC started them. */
  agentSessions?: AgentSession[];
  /** What the agent was answered to its permission request. */
  agentAnswer?: unknown;
  /** The fake MC's handling of the user's answer, once the TUI sent one. */
  answered?: Promise<void>;
}

// An ACP registry instance as the MC lists it (plugins/acp-registry declares model_switching,
// so a started conversation can change models).
const ACME = "acme";
const FAST: ModelSelection = { instanceId: ACME, model: "acme/fast" } as ModelSelection;
const SMART: ModelSelection = { instanceId: ACME, model: "acme/smart" } as ModelSelection;
const NATIVE_SESSION = "acme-session-1";

const providers = (): ReadonlyArray<ServerProvider> =>
  [
    ...PROVIDERS,
    {
      instanceId: ACME,
      driver: "acpRegistry",
      displayName: "Acme",
      enabled: true,
      requiresNewThreadForModelChange: false,
      models: [
        { slug: "acme/fast", name: "Acme Fast", isCustom: false, capabilities: null },
        { slug: "acme/smart", name: "Acme Smart", isCustom: false, capabilities: null },
      ],
    },
  ] as unknown as ReadonlyArray<ServerProvider>;

const at = (offsetMs: number) => time(NOW_MS + offsetMs);

const providerSession = (id: string, model: string, status: string) => ({
  id,
  driver: "acpRegistry",
  providerInstanceId: ACME,
  status,
  cwd: "/workspace/project-one",
  model,
  capabilities: {},
  createdAt: at(0),
  updatedAt: at(0),
  lastError: null,
});

// --- A detached thread takes another model ----------------------------------------------

// Settling stops the thread's agent (its provider session is stopped) and keeps the provider
// thread with the agent's native session id, which the next turn resumes.
step("settling detached the session but kept the native conversation", async (ctx: AcpWorld) => {
  prepareHost(ctx);
  await openThread(ctx, { ...thread(), modelSelection: FAST } as never, {
    providers: providers(),
  });
  const fixture = await turns(ctx);
  fixture.thread = { modelSelection: FAST, selectionRevision: 0, settledAt: at(0) };
  ctx.agentSessions = [{ resumed: null, model: FAST.model }];
  await startRun(ctx, 30);
  await addItem(ctx, "assistant_message", { text: "model: acme/fast" });
  await settleRun(ctx, "completed", 5);
  fixture.providerSessions = [providerSession("session-1", FAST.model, "stopped")];
  fixture.providerThreads = [
    {
      id: "provider-thread-1",
      driver: "acpRegistry",
      providerInstanceId: ACME,
      providerSessionId: "session-1",
      appThreadId: ctx.thread!.id,
      ownerNodeId: null,
      nativeThreadRef: { driver: "acpRegistry", nativeId: NATIVE_SESSION, strength: "strong" },
      nativeConversationHeadRef: null,
      status: "idle",
      firstRunOrdinal: 1,
      lastRunOrdinal: 1,
      handoffIds: [],
      forkedFrom: null,
    },
  ];
  await sync(ctx);
  expect(composer(ctx).selectedModel).toBe(FAST.model);

  // A pick is saved on the thread when made, against its revision (`thread.model-selection.set`).
  ctx.fake!.override("setThreadModel", async (_threadId, selection, base) => {
    expect(base).toBe(fixture.thread.selectionRevision as number);
    const revision = Number(fixture.thread.selectionRevision) + 1;
    fixture.thread = { ...fixture.thread, modelSelection: selection, selectionRevision: revision };
    await sync(ctx);
    return revision;
  });
  // The message's run starts the agent again: the MC resumes the provider thread's native
  // session (`session/resume`) and sets the run's model on it (`session/set_config_option`),
  // a new conversation only when the instance kept none.
  ctx.fake!.override("sendReply", (_thread, text, _images, pick) => {
    const turn = startTurn(text, pick);
    ctx.answered = turn.then(() => {});
    return turn;
  });
  const startTurn = async (text: string, pick: ModelSelection | undefined) => {
    const current = fixture.thread.modelSelection as ModelSelection;
    const selection = pick ?? current;
    const kept = fixture.providerThreads!.find(
      (entry) => entry.providerInstanceId === selection.instanceId,
    );
    const native = (kept?.nativeThreadRef as { nativeId: string } | undefined)?.nativeId ?? null;
    ctx.agentSessions!.push({ resumed: native, model: selection.model });
    // A pick the thread already has (saved when made) leaves its revision where it is.
    const moves = selection.instanceId !== current.instanceId || selection.model !== current.model;
    const revision = Number(fixture.thread.selectionRevision) + (moves ? 1 : 0);
    fixture.thread = { ...fixture.thread, modelSelection: selection, selectionRevision: revision };
    fixture.thread.settledAt = null;
    fixture.providerSessions = [
      ...fixture.providerSessions!,
      providerSession("session-2", selection.model, "ready"),
    ];
    await startRun(ctx);
    fixture.messages.at(-1)!.text = text;
    await addItem(ctx, "assistant_message", { text: `model: ${selection.model}` });
    await settleRun(ctx, "completed", 2);
    return revision;
  };
});

step("the user chooses another model and sends a message", async (ctx: AcpWorld) => {
  await openModelPicker(ctx);
  await chooseInPicker(ctx, "Acme Smart");
  // The picker took it: no "start a new thread" refusal.
  expect(hostState(ctx, "status")).toMatchObject({ kind: "success" });
  expect(composer(ctx).selectedModel).toBe(SMART.model);
  await typeText(ctx, "which model");
  await settle(ctx);
  await pressKey(ctx, "Enter");
  await settle(ctx);
  await ctx.answered;
  await settle(ctx);
});

step("the next session uses that model for the same conversation", async (ctx: AcpWorld) => {
  await settle(ctx);
  // What the TUI sent: the message to this thread, carrying the chosen model.
  const sent = callsTo(ctx, "sendReply");
  expect(sent).toHaveLength(1);
  expect(sent[0]!.args[0]).toMatchObject({ id: "t1" });
  expect(sent[0]!.args[1]).toBe("which model");
  expect(sent[0]!.args[3]).toMatchObject(SMART);
  // The MC's answer: a second agent process resumed the same native session on that model.
  expect(ctx.agentSessions).toEqual([
    { resumed: null, model: FAST.model },
    { resumed: NATIVE_SESSION, model: SMART.model },
  ]);
  // And the TUI shows the turn on it.
  expect(composer(ctx).selectedModel).toBe(SMART.model);
  expect(timelineText(ctx).some((line) => line.includes("model: acme/smart"))).toBe(true);
});

// --- Devin's plan approval ---------------------------------------------------------------

// Devin's plan exit, as the MC's steps fake it: bypass before accept-edits, both allow_once.
const DEVIN_PLAN_OPTIONS = [
  {
    optionId: "plan_bypass",
    name: "Yes, implement plan and bypass permissions",
    kind: "allow_once",
  },
  {
    optionId: "plan_accept_edits",
    name: "Yes, implement plan and accept edits",
    kind: "allow_once",
  },
  { optionId: "reject_once", name: "No, plan needs changes", kind: "reject_once" },
];
type AgentOption = (typeof DEVIN_PLAN_OPTIONS)[number];

/**
 * The MC's answer to an ACP permission for a decision (`outcome/2` in the ACP runtime): never
 * an option that bypasses the agent's permission checks, then the first of the decision's kinds.
 */
function agentOutcome(options: ReadonlyArray<AgentOption>, decision: string) {
  const allowed = options.filter((option) => !option.optionId.toLowerCase().includes("bypass"));
  const kinds =
    decision === "accept"
      ? ["allow_once", "allow_always"]
      : decision === "acceptForSession" || decision === "acceptAlways"
        ? ["allow_always", "allow_once"]
        : decision === "decline"
          ? ["reject_once", "reject_always"]
          : [];
  for (const kind of kinds) {
    const option = allowed.find((entry) => entry.kind === kind);
    if (option) return { outcome: "selected", optionId: option.optionId };
  }
  return { outcome: "cancelled" };
}

const PLAN_REQUEST = "runtime-request:acpRegistry:7";
const PLAN_ITEM = "turn-item:approval:7";

// The MC raises Devin's plan exit (a `switch_mode` tool call) as a permission approval named
// by its title, without the agent's options: the clients answer with a decision only.
step("Devin offers bypass before its accept-edits option", async (ctx: AcpWorld) => {
  await openThread(ctx, { ...thread(), runtimeMode: "approval-required" } as never);
  const fixture = await turns(ctx);
  fixture.thread = { runtimeMode: "approval-required", interactionMode: "plan" };
  await startRun(ctx);
  await addItem(ctx, "approval_request", {
    id: PLAN_ITEM,
    requestId: PLAN_REQUEST,
    requestKind: "permission",
    prompt: "Exit plan mode",
    status: "waiting",
  });
  expect(hostState(ctx, "approvals").count).toBe(1);
  ctx.respond!.approve = (_thread, requestId, decision) =>
    (ctx.answered = (async () => {
      ctx.agentAnswer = { outcome: agentOutcome(DEVIN_PLAN_OPTIONS, decision) };
      await setRequest(ctx, requestId, { status: "resolved", resolvedAt: at(1000) });
      await setItem(ctx, PLAN_ITEM, { status: "completed" });
    })());
});

step("the user approves the plan", async (ctx: AcpWorld) => {
  // What is on the screen.
  await settle(ctx);
  await pressKey(ctx, "Ctrl+A");
  await settle(ctx);
  await ctx.answered;
  await settle(ctx);
});

step("Devin receives accept-edits and permission checks remain in force", async (ctx: AcpWorld) => {
  await settle(ctx);
  // Exactly what the TUI sent: the plain decision, no option of the agent's.
  expect(recorded(ctx, "approve")).toStrictEqual([["t1", PLAN_REQUEST, "accept", undefined]]);
  expect(hostState(ctx, "status")).toEqual({ kind: "success", text: "Approved." });
  expect(hostState(ctx, "approvals").count).toBe(0);
  // The MC picked accept-edits for it, and the thread's access was left as it was.
  expect(ctx.agentAnswer).toEqual({
    outcome: { outcome: "selected", optionId: "plan_accept_edits" },
  });
  expect(callsTo(ctx, "setRuntimeMode")).toHaveLength(0);
  expect(ctx.thread!.runtimeMode).toBe("approval-required");
});
