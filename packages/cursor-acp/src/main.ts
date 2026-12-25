#!/usr/bin/env node
// @effect-diagnostics globalConsole:off - a plain stdio process; stderr is its log.
// Cursor over ACP on stdio, for HAL-C2 MCs (`HalC2.Acp`). Usage:
// main.ts [--mode <runtime mode>] [--workspace-untrusted]
//
// HAL_C2_CURSOR_CREDENTIALS is where the Cursor sign-in is kept; CURSOR_API_KEY replaces it.
import * as NodeReadline from "node:readline";

import {
  Agent,
  type AgentOptions,
  AuthenticationError,
  Cursor,
  type CursorAgentPlatform,
  CursorSdkError,
  createAgentPlatform,
  FileCredentialStore,
  type SDKAgent,
} from "@cursor/sdk";

import { HostProcessPlatform } from "@hal-c2/shared/hostProcess";

import { type CursorAgent, makeCursorAcp, type RuntimeMode } from "./agent.ts";

// Stdout carries protocol frames only; anything the SDK logs goes to stderr.
console.log = console.error;
console.info = console.error;

const modeIndex = process.argv.indexOf("--mode");
const mode = (modeIndex >= 0 ? process.argv[modeIndex + 1] : "approval-required") as RuntimeMode;

// A write the SDK rejects after its stream closed (a run that ended with a
// write in flight, as when an account runs out of usage) must not take this
// process — or, through it, anything else — down with it.
process.on("unhandledRejection", (cause) => {
  console.error("cursor-acp: unhandled rejection", cause);
});
process.stdout.on("error", (cause) => {
  console.error("cursor-acp: stdout closed", cause);
});

// An SDK agent, with its run list read from the store it was opened from: its working
// directory's, or `store`, the platform of the directory it was started in.
const local = (
  agent: SDKAgent,
  options: AgentOptions,
  store?: CursorAgentPlatform,
): CursorAgent => {
  const cwd = options.local?.cwd;
  const where = { runtime: "local" as const, ...(cwd === undefined ? {} : { cwd }) };
  let platform: Promise<CursorAgentPlatform> | undefined;
  const checkpoints = () =>
    store !== undefined
      ? Promise.resolve(store)
      : (platform ??= createAgentPlatform(cwd === undefined ? {} : { workspaceRef: cwd }));
  return {
    agentId: agent.agentId,
    send: (message, sendOptions) => agent.send(message, sendOptions),
    close: () => agent.close(),
    listRuns: (cursor) => {
      const page = cursor === undefined ? {} : { cursor };
      return store === undefined
        ? Agent.listRuns(agent.agentId, { ...where, ...page })
        : store.listRuns(agent.agentId, page);
    },
    cancelRun: (runId) =>
      store === undefined ? Agent.cancelRun(runId, where) : store.cancelRun(runId),
    contextUsage: async () =>
      contextFill(await (await checkpoints()).checkpointStore.loadLatest(agent.agentId)),
  };
};

// The SDK types a checkpoint loosely; Cursor keeps the context fill on its
// `tokenDetails`, which reads as zeros when it was never set.
const contextFill = (checkpoint: unknown) => {
  const details = (checkpoint as { tokenDetails?: { usedTokens?: unknown; maxTokens?: unknown } })
    ?.tokenDetails;
  const usedTokens = Number(details?.usedTokens);
  const maxTokens = Number(details?.maxTokens);
  return Number.isSafeInteger(usedTokens) &&
    usedTokens >= 0 &&
    Number.isSafeInteger(maxTokens) &&
    maxTokens > 0
    ? { usedTokens, maxTokens }
    : undefined;
};

const resume = async (agentId: string, options: AgentOptions, storeCwd?: string) => {
  if (storeCwd === undefined) return local(await Agent.resume(agentId, options), options);
  const store = await createAgentPlatform({ workspaceRef: storeCwd });
  return local(await store.resumeAgent(agentId, options), options, store);
};

const acp = makeCursorAcp({
  host: process,
  mode,
  trusted: !process.argv.includes("--workspace-untrusted"),
  platform: process.env.HAL_C2_CURSOR_PLATFORM || HostProcessPlatform.defaultValue(),
  ...(Number(process.env.HAL_C2_CURSOR_CATALOG_TIMEOUT_MS) > 0
    ? { catalogTimeoutMs: Number(process.env.HAL_C2_CURSOR_CATALOG_TIMEOUT_MS) }
    : {}),
  write: (message) => {
    try {
      process.stdout.write(`${JSON.stringify(message)}\n`);
    } catch (cause) {
      console.error("cursor-acp: write failed", cause);
    }
  },
  sdk: {
    version: "1.0.31",
    store: new FileCredentialStore(process.env.HAL_C2_CURSOR_CREDENTIALS || undefined),
    envApiKey: process.env.CURSOR_API_KEY?.trim() || undefined,
    createAgent: async (options) => local(await Agent.create(options), options),
    resumeAgent: resume,
    listModels: (apiKey) => Cursor.models.list({ apiKey }),
    me: (apiKey) => Cursor.me({ apiKey }),
    login: (options) => Cursor.auth.login({ ...options, openBrowser: false, apiKeyName: "HAL-C2" }),
    useHttp1: () => Cursor.configure({ local: { useHttp1ForAgent: true } }),
    isAuthError: (cause) =>
      cause instanceof AuthenticationError ||
      (cause instanceof CursorSdkError && cause.status === 401),
  },
});

const lines = NodeReadline.createInterface({ input: process.stdin });
lines.on("line", (line) => {
  if (line.trim() === "") return;
  try {
    void acp.receive(JSON.parse(line));
  } catch (cause) {
    console.error("cursor-acp: unreadable frame", cause);
  }
});
lines.on("close", () => process.exit(0));
