import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { createHash, randomUUID } from "node:crypto";
import { existsSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { Type } from "typebox";

const URL_ENV = "HAL_C2_MCP_URL";
const TOKEN_ENV = "HAL_C2_MCP_BEARER_TOKEN";
const RUNTIME_MODE_ENV = "HAL_C2_PI_RUNTIME_MODE";
const ORCHESTRATION_INSTRUCTIONS = "__HAL_C2_INSTRUCTIONS__";
const PROTOCOL = "2025-06-18";
const READ_ONLY_TOOLS = new Set(["read", "grep", "find", "ls"]);
const FILE_CHANGE_TOOLS = new Set(["edit", "write"]);
// The tools for handing work out are always in front of the model; it searches for the rest.
const DELEGATION_TOOLS = new Set([
  "orchestrator_capabilities",
  "delegate_task",
  "task_status",
  "task_cancel",
]);
// Where the built-in `tool_search` says it is from: Pi's, and OmO's.
const BUILTIN_SEARCH = new Set(["builtin:tool-search", "<builtin:tool-search>"]);

type RuntimeMode = "approval-required" | "auto-accept-edits" | "auto" | "full-access";

type JsonRpcResponse = {
  readonly id?: number | string;
  readonly result?: unknown;
  readonly error?: { readonly message?: string };
};

// What Pi skips in a folder it does not trust (docs/security.md, "Resources
// protected by project trust"), under Pi's default project config directory.
const PROTECTED: ReadonlyArray<readonly [string, ReadonlyArray<string>]> = [
  ["settings", [".pi/settings.json"]],
  ["MCP servers", [".pi/mcp.json"]],
  ["extensions", [".pi/extensions"]],
  ["skills", [".pi/skills"]],
  ["prompt templates", [".pi/prompts"]],
  ["themes", [".pi/themes"]],
  ["system prompt files", [".pi/SYSTEM.md", ".pi/APPEND_SYSTEM.md"]],
];

/** What Pi skipped in `cwd`, an untrusted folder: the kinds of its protected resources there. */
function skippedResources(cwd: string): string[] {
  const skipped = PROTECTED.filter(([, paths]) =>
    paths.some((path) => existsSync(join(cwd, path))),
  ).map(([kind]) => kind);
  // Project skills in `.agents/skills` count from the folder or any folder above it,
  // except the home directory, whose are the user's own.
  let dir = cwd;
  while (!skipped.includes("skills") && dir !== homedir()) {
    if (existsSync(join(dir, ".agents/skills"))) skipped.push("skills");
    if (dirname(dir) === dir) break;
    dir = dirname(dir);
  }
  return skipped;
}

function listed(items: readonly string[]): string {
  return items.length < 2 ? items.join("") : `${items.slice(0, -1).join(", ")} and ${items.at(-1)}`;
}

type McpTool = {
  readonly name: string;
  readonly description?: string;
  readonly inputSchema?: Record<string, unknown>;
  readonly annotations?: { readonly readOnlyHint?: boolean };
};

function env(name: string): string | undefined {
  const value = process.env[name];
  return value && value.length > 0 ? value : undefined;
}

/**
 * What the user's `--tools` and `-t` list. Pi keeps an MCP tool from the model only when
 * an entry starts with `mcp__`, and `-tool_search` is the user's no to searching.
 */
function toolsFlag(): string[] {
  return process.argv
    .filter((_arg, at, args) => ["--tools", "-t"].includes(args[at - 1] ?? ""))
    .flatMap((value) => value.split(",").map((entry) => entry.trim()));
}

function runtimeMode(): RuntimeMode {
  const value = env(RUNTIME_MODE_ENV);
  return value === "approval-required" ||
    value === "auto-accept-edits" ||
    value === "auto" ||
    value === "full-access"
    ? value
    : "full-access";
}

/**
 * What the user reads before a tool runs, under 4,000 characters. HAL-C2 remembers an
 * "always allow" by this text, so it names one call: a long one is cut with a digest
 * of the whole, and one that has no JSON never reads the same twice.
 */
function toolInputSummary(input: unknown): string {
  let text: string;
  try {
    text = JSON.stringify(input, null, 2) ?? String(input);
  } catch {
    return `This call's input cannot be shown (${randomUUID()}).`;
  }
  if (text.length < 4_000) return text;
  // Never half of a surrogate pair at the cut.
  const shown = text.slice(0, 3_800).replace(/[\uD800-\uDBFF]$/, "");
  const digest = createHash("sha256").update(text).digest("hex");
  return `${shown}\n\n${text.length - shown.length} more characters are not shown. SHA-256 of the whole input: ${digest}`;
}

function parseSseOrJson(body: string, contentType: string): JsonRpcResponse {
  if (contentType.includes("text/event-stream")) {
    for (const line of body.split("\n")) {
      const trimmed = line.startsWith("data:") ? line.slice(5).trim() : "";
      if (trimmed.length === 0) continue;
      const parsed = JSON.parse(trimmed) as JsonRpcResponse;
      if (parsed.id !== undefined || parsed.result !== undefined || parsed.error !== undefined) {
        return parsed;
      }
    }
    throw new Error("MCP SSE response had no JSON-RPC payload.");
  }
  return JSON.parse(body) as JsonRpcResponse;
}

function jsonSchemaToTypebox(schema: Record<string, unknown> | undefined) {
  const unsafe = (Type as { Unsafe?: (value: unknown) => unknown }).Unsafe;
  if (typeof unsafe === "function") {
    // Some models refuse a tool whose schema lists no properties at all.
    return unsafe({ type: "object", ...schema, properties: schema?.properties ?? {} });
  }
  return Type.Object({}, { additionalProperties: true });
}

function compactJson(text: string): string | undefined {
  try {
    return JSON.stringify(JSON.parse(text));
  } catch {
    return undefined;
  }
}

function formatMcpContent(result: unknown): string {
  if (result === null || result === undefined) return "";
  if (typeof result !== "object") return String(result);
  const record = result as {
    readonly content?: ReadonlyArray<{ readonly type?: string; readonly text?: string }>;
    readonly structuredContent?: unknown;
    readonly isError?: boolean;
  };
  const texts: string[] = [];
  if (Array.isArray(record.content)) {
    for (const part of record.content) {
      if (part?.type === "text" && typeof part.text === "string") texts.push(part.text);
    }
  }
  // HAL-C2's tools give the same answer as text and structured: the model reads it once.
  if (record.structuredContent !== undefined) {
    const structured = JSON.stringify(record.structuredContent);
    if (!texts.some((text) => compactJson(text) === structured)) texts.push(structured);
  }
  if (texts.length > 0) return texts.join("\n");
  return JSON.stringify(result);
}

function isMcpToolError(result: unknown): boolean {
  return (
    typeof result === "object" && result !== null && "isError" in result && result.isError === true
  );
}

function createMcpClient(endpoint: string, token: string) {
  let nextId = 1;
  let sessionId: string | undefined;

  const headers = (): Record<string, string> => {
    const next: Record<string, string> = {
      accept: "application/json, text/event-stream",
      authorization: token.startsWith("Bearer ") ? token : `Bearer ${token}`,
      "content-type": "application/json",
      // Effect's HTTP MCP rejects post-initialize requests without this
      // (400). The worktree client in McpHttpServer tests sends the same
      // header; initialize itself does not require it.
      "mcp-protocol-version": PROTOCOL,
    };
    if (sessionId !== undefined) next["mcp-session-id"] = sessionId;
    return next;
  };

  const request = async (method: string, params?: unknown, signal?: AbortSignal) => {
    const id = nextId++;
    const response = await fetch(endpoint, {
      method: "POST",
      headers: headers(),
      body: JSON.stringify({ jsonrpc: "2.0", id, method, params }),
      signal,
    });
    const nextSession = response.headers.get("mcp-session-id");
    if (nextSession) sessionId = nextSession;
    const body = await response.text();
    if (!response.ok) {
      throw new Error(`MCP ${method} failed (${response.status}): ${body.slice(0, 400)}`);
    }
    if (body.length === 0) return undefined;
    const parsed = parseSseOrJson(body, response.headers.get("content-type") ?? "");
    if (parsed.error) {
      throw new Error(parsed.error.message ?? `MCP ${method} returned an error`);
    }
    return parsed.result;
  };

  const notify = async (method: string, params?: unknown, signal?: AbortSignal) => {
    await fetch(endpoint, {
      method: "POST",
      headers: headers(),
      body: JSON.stringify({ jsonrpc: "2.0", method, params }),
      signal,
    });
  };

  return {
    async connect(signal?: AbortSignal) {
      await request(
        "initialize",
        {
          protocolVersion: PROTOCOL,
          capabilities: {},
          clientInfo: { name: "hal-c2-pi-mcp", version: "1.0.0" },
        },
        signal,
      );
      await notify("notifications/initialized", {}, signal).catch(() => undefined);
    },
    async listTools(signal?: AbortSignal) {
      const tools: McpTool[] = [];
      let cursor: string | undefined;
      do {
        const result = (await request(
          "tools/list",
          cursor === undefined ? {} : { cursor },
          signal,
        )) as { tools?: McpTool[]; nextCursor?: string } | undefined;
        tools.push(...(result?.tools ?? []));
        cursor = result?.nextCursor;
      } while (cursor);
      return tools;
    },
    async callTool(name: string, args: Record<string, unknown>, signal?: AbortSignal) {
      return request("tools/call", { name, arguments: args }, signal);
    },
  };
}

export default async function halC2McpExtension(pi: ExtensionAPI) {
  // Workaround for an upstream Pi context-budgeting bug: pi-ai reuses the
  // previous response's usage even when a fork's instructions/tools differ,
  // then reserves almost all remaining context for output. OpenRouter can
  // reject even a short conversation. Remove this cap when Pi accounts for
  // the current request prefix reliably (api/simple-options + utils/estimate).
  // Pi quietly skips a folder's own settings, extensions and skills until the folder
  // is trusted. A Pi process says so once, as it starts; HAL-C2 shows the notice in
  // the thread's next turn.
  pi.on("session_start", (event, ctx) => {
    if (event.reason !== "startup" || ctx.isProjectTrusted()) return;
    const skipped = skippedResources(ctx.cwd);
    if (skipped.length === 0) return;
    ctx.ui.notify(
      `Pi does not trust ${ctx.cwd}, so it skipped the folder's ${listed(skipped)}. ` +
        `To trust the folder, run "/trust" in Pi's terminal app there.`,
      "warning",
    );
  });

  pi.on("before_provider_request", (event, ctx) => {
    if (ctx.model?.provider !== "openrouter") return;
    const payload = event.payload;
    if (typeof payload !== "object" || payload === null || Array.isArray(payload)) return;
    const replacement = { ...payload } as Record<string, unknown>;
    let changed = false;
    for (const key of ["max_tokens", "max_completion_tokens"]) {
      const limit = replacement[key];
      if (typeof limit === "number" && Number.isFinite(limit) && limit > 32_768) {
        replacement[key] = 32_768;
        changed = true;
      }
    }
    if (changed) return replacement;
  });

  // HAL-C2's own tools its server marks read-only, by the name registered below. Another
  // server's word for its tools is not taken.
  const readOnlyTools = new Set<string>();

  // Pi deliberately leaves permission policy to extensions. HAL-C2's injected
  // bridge uses Pi's public blocking tool hook so the shared runtime modes
  // keep their normal meaning without replacing or shadowing Pi's runtime.
  pi.on("tool_call", async (event, ctx) => {
    const mode = runtimeMode();
    if (mode === "full-access" || READ_ONLY_TOOLS.has(event.toolName)) return;
    if (readOnlyTools.has(event.toolName)) return;
    if (mode === "auto-accept-edits" && FILE_CHANGE_TOOLS.has(event.toolName)) {
      return;
    }
    const approved = await ctx.ui.confirm(
      `Allow ${event.toolName}?`,
      toolInputSummary(event.input),
    );
    if (!approved) {
      return { block: true, reason: `${event.toolName} was declined in HAL-C2.` };
    }
  });

  const endpoint = env(URL_ENV);
  const token = env(TOKEN_ENV);
  if (endpoint === undefined || token === undefined) {
    pi.on("session_start", async (_event, ctx) => {
      ctx.ui.notify(
        "hal-c2 MCP unavailable: HAL_C2_MCP_URL or HAL_C2_MCP_BEARER_TOKEN is missing.",
        "warning",
      );
    });
    return;
  }

  const client = createMcpClient(endpoint, token);
  let started: Promise<void> | undefined;

  // HAL-C2's optional tools, registered for `tool_search` to find (Pi before 0.99 knows
  // no exposure and offers every tool directly). A thread kept to its plugin's tools
  // needs them all, and a tool the user names in `--tools` is one they want offered.
  const flag = toolsFlag();
  const searchable =
    process.env.HAL_C2_MCP_PLUGIN_TOOLS !== "1" &&
    !flag.some((entry) => entry.startsWith("mcp__") || entry === "-tool_search");
  const optional: Array<Parameters<typeof pi.registerTool>[0]> = [];
  let searching = false;

  // Which tools Pi has is known once a session starts. Without a built-in search, as when
  // the user's flags leave it out, the optional tools are offered directly after all.
  const offerOptional = () => {
    if (optional.length === 0) return;
    const search = pi.getAllTools().find((tool) => tool.name === "tool_search");
    searching = search !== undefined && BUILTIN_SEARCH.has(search.sourceInfo.path);
    if (searching) {
      readOnlyTools.add("tool_search");
      pi.setActiveTools([...new Set([...pi.getActiveTools(), "tool_search"])]);
    } else {
      for (const tool of optional.splice(0)) pi.registerTool({ ...tool, exposure: "direct" });
    }
  };

  const ensureStarted = () => {
    if (started !== undefined) return started;
    const attempt = (async () => {
      const signal = AbortSignal.timeout(10_000);
      await client.connect(signal);
      const tools = await client.listTools(signal);
      for (const tool of tools) {
        const name = tool.name;
        const registeredName = `mcp__hal-c2__${name}`;
        const description = tool.description ?? name;
        if (tool.annotations?.readOnlyHint === true) readOnlyTools.add(registeredName);
        const definition: Parameters<typeof pi.registerTool>[0] = {
          name: registeredName,
          label: name,
          description,
          promptSnippet: description.split("\n")[0] ?? name,
          promptGuidelines: [
            `Use ${registeredName} from the hal-c2 MCP server when the user asks for HAL-C2 orchestration that this tool covers.`,
          ],
          parameters: jsonSchemaToTypebox(tool.inputSchema),
          async execute(_toolCallId, params, signal) {
            const result = await client.callTool(
              name,
              (params ?? {}) as Record<string, unknown>,
              signal,
            );
            const text = formatMcpContent(result);
            // Pi marks a call failed only when its tool throws, never by what it returns.
            if (isMcpToolError(result)) throw new Error(text);
            return {
              content: [{ type: "text", text }],
              details: { server: "hal-c2", tool: name },
            };
          },
        };
        if (searchable && !DELEGATION_TOOLS.has(name)) {
          definition.exposure = "deferred";
          optional.push(definition);
        }
        pi.registerTool(definition);
      }
    })();
    started = attempt;
    void attempt.catch(() => {
      if (started === attempt) started = undefined;
    });
    return attempt;
  };

  // Await here so tools exist before session_start and the first prompt.
  // session_start is a retry if the process later reloads the extension.
  // Best effort during extension load. A failed first connection is retried
  // below on session_start instead of pinning this process to the failure.
  await ensureStarted().catch(() => undefined);

  pi.on("session_start", async (_event, ctx) => {
    try {
      await ensureStarted();
      offerOptional();
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      ctx.ui.notify(`hal-c2 MCP unavailable: ${message}`, "warning");
    }
  });

  // Deliver orchestration guidance through pi's real system-prompt channel.
  // Wrapping the first user message instead would stop it from starting
  // with "/" and silently break slash-command expansion.
  // A thread kept to its plugin's tools (a code review) has no orchestration tools.
  if (process.env.HAL_C2_MCP_PLUGIN_TOOLS === "1") return;
  pi.on("before_agent_start", (event) => ({
    systemPrompt:
      event.systemPrompt +
      "\n\n" +
      ORCHESTRATION_INSTRUCTIONS +
      (searching ? "\n\nFind HAL-C2 tools that are not listed with `tool_search`." : ""),
  }));
}
