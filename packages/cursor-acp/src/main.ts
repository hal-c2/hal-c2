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
  CursorSdkError,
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

// An SDK agent, with its run list read from the store of its working directory.
const local = (agent: SDKAgent, options: AgentOptions): CursorAgent => {
  const cwd = options.local?.cwd;
  const where = { runtime: "local" as const, ...(cwd === undefined ? {} : { cwd }) };
  return {
    agentId: agent.agentId,
    send: (message, sendOptions) => agent.send(message, sendOptions),
    close: () => agent.close(),
    listRuns: (cursor) =>
      Agent.listRuns(agent.agentId, { ...where, ...(cursor === undefined ? {} : { cursor }) }),
    cancelRun: (runId) => Agent.cancelRun(runId, where),
  };
};

const acp = makeCursorAcp({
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
    resumeAgent: async (agentId, options) => local(await Agent.resume(agentId, options), options),
    listModels: (apiKey) => Cursor.models.list({ apiKey }),
    me: (apiKey) => Cursor.me({ apiKey }),
    login: (options) => Cursor.auth.login({ ...options, openBrowser: false, apiKeyName: "HAL-C2" }),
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
