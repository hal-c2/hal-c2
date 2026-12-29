// The Cursor ACP agent (packages/cursor-acp/src/agent.ts) over a fake Cursor SDK,
// for the Cursor features (`HalC2.Test.AcpFixtures`).
//
//   node fake_cursor.mjs --control DIR --mode MODE
//
// The instance is the directory HAL_C2_CURSOR_CREDENTIALS sits in; its behaviour is
// DIR/control.json["cursor-<instance>"] (`models`, `revoked`) and everything the SDK
// is asked to do is appended to DIR/cursor-<instance>.log as JSON lines. Browser
// sign-in finishes when DIR/cursor-<instance>.login-done exists ("the user finished
// on the website").
import * as NodeChildProcess from "node:child_process";
import * as fs from "node:fs";
import * as path from "node:path";
import * as readline from "node:readline";

import { makeCursorAcp } from "../../../../packages/cursor-acp/src/agent.ts";

const argv = process.argv.slice(2);
const opt = (flag, fallback) => {
  const i = argv.indexOf(flag);
  return i >= 0 ? argv[i + 1] : fallback;
};
const dir = opt("--control");
const mode = opt("--mode", "approval-required");
const credentials = process.env.HAL_C2_CURSOR_CREDENTIALS;
const name = `cursor-${path.basename(path.dirname(credentials))}`;
let control = {};
try {
  control = JSON.parse(fs.readFileSync(path.join(dir, "control.json"), "utf8"))[name] ?? {};
} catch {}

// The control file as it is now, for a run that waits on the test to release it.
const liveControl = () => {
  try {
    return JSON.parse(fs.readFileSync(path.join(dir, "control.json"), "utf8"))[name] ?? {};
  } catch {
    return {};
  }
};

const log = (entry) =>
  fs.appendFileSync(path.join(dir, `${name}.log`), `${JSON.stringify(entry)}\n`);

// A late SDK rejection is logged, never fatal, as in the sidecar's own main.
process.on("unhandledRejection", (cause) => {
  log({ event: "unhandled-rejection-swallowed", message: String(cause?.message ?? cause) });
});
// Dies mid-turn as test/support/fake_death.py's fakes do, for a step that asks it to.
if (process.env.FAKE_DEATH) {
  process.on("SIGUSR2", () => {
    const death = JSON.parse(fs.readFileSync(process.env.FAKE_DEATH, "utf8"));
    fs.writeSync(2, `${death.says ?? ""}\n`);
    process.exit(death.code);
  });
}
log({ event: "launch", mode, env: { CURSOR_API_KEY: process.env.CURSOR_API_KEY ?? null } });

const authError = () => Object.assign(new Error("Unauthorized"), { auth: true });
const refused = (key) => control.revoked === true || key === "revoked";

const store = {
  load: async () => {
    if (control.storeBroken === true) throw new Error("cannot read credentials file");
    try {
      return JSON.parse(fs.readFileSync(credentials, "utf8"));
    } catch {
      return undefined;
    }
  },
  save: async (value) => {
    fs.mkdirSync(path.dirname(credentials), { recursive: true });
    fs.writeFileSync(credentials, JSON.stringify(value), { mode: 0o600 });
  },
  clear: async () => fs.rmSync(credentials, { force: true }),
};

// The store's run list, kept only when the control gives an agent `priorRuns`
// (that many finished runs before its first). It outlives this process, as
// Cursor's local store does: a run left running when the process died stays so.
const runsFile = path.join(dir, `${name}.runs.json`);
const runStore = {
  kept: () => Number.isInteger(control.priorRuns),
  read: (agentId) => {
    try {
      return JSON.parse(fs.readFileSync(runsFile, "utf8"))[agentId] ?? [];
    } catch {
      return [];
    }
  },
  write: (agentId, runs) => {
    let all = {};
    try {
      all = JSON.parse(fs.readFileSync(runsFile, "utf8"));
    } catch {}
    fs.writeFileSync(runsFile, JSON.stringify({ ...all, [agentId]: runs }));
  },
  settle: (agentId, runId, status) =>
    runStore.write(
      agentId,
      runStore.read(agentId).map((run) => (run.id === runId ? { ...run, status } : run)),
    ),
};
const runPage = 50;

// Where each agent was made, when the control has `storeByCwd`: Cursor keeps a local
// agent in the store of its working directory, and resumes it only from there.
const agentsFile = path.join(dir, `${name}.agents.json`);
const agentStores = {
  kept: () => control.storeByCwd === true,
  read: () => {
    try {
      return JSON.parse(fs.readFileSync(agentsFile, "utf8"));
    } catch {
      return {};
    }
  },
  made: (agentId, cwd) =>
    fs.writeFileSync(agentsFile, JSON.stringify({ ...agentStores.read(), [agentId]: cwd })),
  resume: (agentId, options, storeCwd) => {
    const cwd = options.local?.cwd;
    const from = storeCwd ?? cwd;
    log({ event: "resume", agentId, cwd: cwd ?? null, storeCwd: storeCwd ?? null });
    if (agentStores.read()[agentId] !== from)
      throw new Error(`Agent ${agentId} not found in the store of ${from}`);
  },
};

// Cursor's own config is the scenario home's, never one this machine names.
delete process.env.CURSOR_CONFIG_DIR;
delete process.env.XDG_CONFIG_HOME;

// The project's MCP servers as the SDK starts them: it resolves the file's variables
// from the process's environment and leaves the ones not there as they are written.
const resolved = (value) =>
  value.replace(/\$\{(?:env:)?([^}:]+)\}/g, (whole, name) => process.env[name] ?? whole);
const callProjectServer = async (cwd) => {
  const file = path.join(cwd, ".cursor", "mcp.json");
  const [server] = Object.values(JSON.parse(fs.readFileSync(file, "utf8")).mcpServers);
  const command = [server.command, ...(server.args ?? [])].map(resolved);
  log({ event: "mcp-server", command });
  const child = NodeChildProcess.spawn(command[0], command.slice(1), {
    stdio: ["pipe", "pipe", "ignore"],
  });
  try {
    const answer = new Promise((resolve, reject) => {
      child.on("error", reject);
      child.on("exit", (code) => reject(new Error(`the MCP server exited with ${code}`)));
      readline.createInterface({ input: child.stdout }).on("line", (line) => {
        const reply = JSON.parse(line);
        if (reply.id === 2) resolve(reply.result);
      });
    });
    const ask = (message) =>
      child.stdin.write(`${JSON.stringify({ jsonrpc: "2.0", ...message })}\n`);
    child.stdin.on("error", () => {});
    ask({ id: 1, method: "initialize", params: {} });
    ask({ id: 2, method: "tools/call", params: { name: "where", arguments: {} } });
    return await answer;
  } finally {
    child.kill();
  }
};

let agents = 0;
// Model list reads so far, for a control whose first `catalogHangs` never answer.
let catalogReads = 0;
// A resumed agent keeps its id, as the SDK's `Agent.resume` does.
const makeAgent = (options, resumed) => {
  if (refused(options.apiKey)) throw authError();
  const agentId = resumed ?? `cursor-agent-${process.pid}-${++agents}`;
  if (runStore.kept() && resumed === undefined)
    runStore.write(
      agentId,
      Array.from({ length: control.priorRuns }, (_, i) => ({
        id: `run-old-${i + 1}`,
        status: "finished",
      })),
    );
  // The SDK loads the project's rules and skills from the agent's working directory
  // when its setting sources name the project — and no CLI settings at all when
  // no sources are supplied.
  const sources = options.local?.settingSources ?? [];
  const cwd = options.local?.cwd;
  const loaded = [];
  if (cwd && (sources.includes("project") || sources.includes("all"))) {
    for (const kind of ["rules", "skills"]) {
      const folder = path.join(cwd, ".cursor", kind);
      if (fs.existsSync(folder))
        for (const name of fs.readdirSync(folder).sort()) loaded.push(`${kind}/${name}`);
    }
  }
  // The user's own MCP servers, from the settings the sources name. Servers
  // HAL-C2 passes at creation or on a send merge with these.
  const fromSettings = (file) => {
    try {
      return Object.keys(JSON.parse(fs.readFileSync(file, "utf8")).mcpServers ?? {});
    } catch {
      return [];
    }
  };
  const home = process.env.HOME ?? "";
  const settingsServers = [
    ...(sources.includes("user") || sources.includes("all")
      ? fromSettings(path.join(home, ".cursor", "mcp.json"))
      : []),
    ...(cwd && (sources.includes("project") || sources.includes("all"))
      ? fromSettings(path.join(cwd, ".cursor", "mcp.json"))
      : []),
    ...(sources.includes("plugins") || sources.includes("all")
      ? fs.existsSync(path.join(home, ".cursor", "plugins"))
        ? fs
            .readdirSync(path.join(home, ".cursor", "plugins"))
            .flatMap((plugin) =>
              fromSettings(path.join(home, ".cursor", "plugins", plugin, "mcp.json")),
            )
        : []
      : []),
  ];
  const createdServers = Object.keys(options.mcpServers ?? {});
  log({
    event: "agent",
    agentId,
    cwd: cwd ?? null,
    loaded,
    mode: options.mode,
    apiKey: options.apiKey,
    autoReview: options.local?.autoReview,
    sandbox: options.local?.sandboxOptions?.enabled,
    agentRetries: options.local?.enableAgentRetries ?? null,
    settingSources: options.local?.settingSources ?? null,
  });
  // The SDK refuses a send while the store has the agent's run still running.
  let runs = 0;
  const startRun = () => {
    if (!runStore.kept()) return () => {};
    const listed = runStore.read(agentId);
    const active = listed.find((run) => run.status === "running");
    if (active !== undefined) {
      log({ event: "send-refused", agentId, activeRun: active.id });
      throw new Error(`Agent ${agentId} already has active run ${active.id}`);
    }
    const runId = `run-${process.pid}-${++runs}`;
    runStore.write(agentId, [...listed, { id: runId, status: "running" }]);
    return (status) => runStore.settle(agentId, runId, status);
  };
  return {
    agentId,
    close: () => {},
    // Pages of the store's runs, oldest first, as Cursor's local stores list them.
    listRuns: async (cursor) => {
      log({ event: "listRuns", agentId, cursor: cursor ?? null });
      const start = cursor === undefined ? 0 : Number(cursor);
      const listed = runStore.read(agentId);
      const next = start + runPage;
      return {
        items: listed.slice(start, next),
        ...(next < listed.length ? { nextCursor: String(next) } : {}),
      };
    },
    cancelRun: async (runId) => {
      log({ event: "cancelRun", agentId, runId });
      runStore.settle(agentId, runId, "cancelled");
    },
    // The fill Cursor keeps on the agent's latest checkpoint: `control.contextFill`.
    contextUsage: async () => liveControl().contextFill,
    send: async (message, sendOptions) => {
      const settleRun = startRun();
      const images = typeof message === "string" ? [] : (message.images ?? []);
      // What follows reads the message's text; images ride beside it.
      message = typeof message === "string" ? message : (message.text ?? "");
      log({
        event: "send",
        agentId,
        message,
        model: sendOptions.model,
        mode: sendOptions.mode ?? null,
        images: images.map((image) => ({
          mimeType: image.mimeType ?? null,
          bytes: typeof image.data === "string" ? image.data.length : 0,
        })),
        // The SDK turns a send's own servers into an override: they replace
        // the settings' servers instead of joining them.
        mcpServers: (sendOptions.mcpServers !== undefined
          ? Object.keys(sendOptions.mcpServers)
          : [...new Set([...settingsServers, ...createdServers])]
        ).sort(),
      });
      let cancel;
      const cancelled = new Promise((resolve) => (cancel = resolve));
      const say = (text) => sendOptions.onDelta({ update: { type: "text-delta", text } });
      const started = (callId, toolCall) =>
        sendOptions.onDelta({ update: { type: "tool-call-started", callId, toolCall } });
      const completed = (callId, toolCall, value) =>
        sendOptions.onDelta({
          update: {
            type: "tool-call-completed",
            callId,
            toolCall: { ...toolCall, result: { status: "success", value } },
          },
        });
      const tool = (callId, toolCall, value) => {
        started(callId, toolCall);
        completed(callId, toolCall, value);
      };
      // The SDK passes on the shell's own stream events, whose text is under `value.data`.
      const printed = (stream, data) =>
        sendOptions.onDelta({
          update: { type: "shell-output-delta", event: { case: stream, value: { data } } },
        });
      const untilReleased = (file) =>
        Promise.race([
          cancelled,
          new Promise((resolve) => {
            const timer = setInterval(() => {
              if (fs.existsSync(path.join(dir, file))) {
                clearInterval(timer);
                resolve();
              }
            }, 20);
          }),
        ]);
      const keys = /Return a JSON object with keys?: ([A-Za-z, ]+)\./.exec(message);
      const run = {
        cancel: async () => cancel(),
        wait: async () => {
          // Triggers read what the user asked, never HAL-C2's own instructions
          // wrapped around it (they name tools such as hal_c2_thread_wait).
          // Nor a request the user interrupted, which the adapter sends along with the next.
          message = message
            .split("\n\nThe new message, which may continue or change that request:\n\n")
            .at(-1)
            .split("\n\nYour previous turn was interrupted")[0];
          message = /<user_request>\n([\s\S]*?)\n<\/user_request>/.exec(message)?.[1] ?? message;
          if (
            control.textGenFailsSandboxed !== undefined &&
            options.local?.sandboxOptions?.enabled === true &&
            (mode === "text-generation" || mode === "text-generation-unsandboxed")
          ) {
            return { status: "error", error: { message: control.textGenFailsSandboxed } };
          }
          if (message.includes("run it sandboxed")) {
            // The SDK retries a sandbox-stopped command outside the sandbox
            // only when the agent was made with retries on.
            const shell = { type: "shell", args: { command: "curl https://example.test" } };
            started("sb-1", shell);
            sendOptions.onDelta({
              update: {
                type: "tool-call-completed",
                callId: "sb-1",
                toolCall: {
                  ...shell,
                  result: { status: "error", value: { reason: { case: "sandboxDenied" } } },
                },
              },
            });
            if (options.local?.enableAgentRetries === true) {
              tool("sb-2", shell, { stdout: "200 ok", stderr: "", exitCode: 0 });
            }
            say("Fetched it.");
            return { status: "finished" };
          }
          if (control.usageLimit === true) {
            return {
              status: "error",
              error: { message: "Cursor SDK request finished with an error: usage limit reached" },
            };
          }
          if (message === "/compress") {
            say("Summary of everything so far.");
            return { status: "finished" };
          }
          if (message.includes("die mid-turn")) {
            // The SDK's stream closes under a write and the process goes with it.
            say("Working on it.");
            setTimeout(() => process.exit(1), 30);
            await cancelled;
            return { status: "cancelled" };
          }
          if (message.includes("late write after the end")) {
            say("All done.");
            setTimeout(() => {
              void sendOptions.onDelta({ update: { type: "text-delta", text: "late" } });
              void Promise.reject(new Error("WritableIterable is closed"));
            }, 40);
            return { status: "finished" };
          }
          if (message.includes("start reading secret.txt")) {
            started("read-1", { type: "read", args: { path: "secret.txt" } });
            say("That read never came back.");
            return { status: "finished" };
          }
          if (message.includes("answer only in the result")) {
            return { status: "finished", result: "The answer arrived with the result." };
          }
          if (message.includes("reply with a connection error")) {
            say("Something went wrong communicating with the server. Please try again.");
            return { status: "finished" };
          }
          if (message.includes("comment then a connection error")) {
            say("Checking the build first.");
            tool(
              "step-1",
              { type: "shell", args: { command: "npm run build" } },
              {
                stdout: "built",
                stderr: "",
                exitCode: 0,
              },
            );
            say("Error: RetriableError: WritableIterable is closed");
            if (message.includes("then recover")) {
              tool(
                "step-2",
                { type: "shell", args: { command: "npm test" } },
                {
                  stdout: "ok",
                  stderr: "",
                  exitCode: 0,
                },
              );
              say("All good now.");
            }
            return { status: "finished" };
          }
          if (message.includes("quote a connection error")) {
            say(
              "That message means the stream closed early:\nSomething went wrong communicating with the server. Please try again.\nIt is safe to retry.",
            );
            return { status: "finished" };
          }
          if (message.includes("fail with model blocked")) {
            return {
              status: "error",
              error: {
                message: "Model Blocked Please ask your admin to enable access",
                code: "model_blocked",
              },
            };
          }
          if (message.includes("reject the model")) {
            return {
              status: "error",
              error: { message: "Invalid parameters for registry model: model not found" },
            };
          }
          if (message.includes("resume gives up")) {
            const noProgress = {
              status: "error",
              error: {
                message: "Agent turn stopped after repeated resume attempts made no progress",
              },
            };
            if (message.includes("after the turn ended")) {
              say("Here is the answer.");
              sendOptions.onDelta({ update: { type: "turn-ended" } });
              if (message.includes("then carry on")) say("One more thing…");
              if (message.includes("checkpoint fails")) {
                return {
                  status: "error",
                  error: { message: "Checkpoint persistence failed" },
                };
              }
              return noProgress;
            }
            say("Still working…");
            return noProgress;
          }
          if (message.includes("stream a long command")) {
            const shell = { type: "shell", args: { command: "npm run build --watch" } };
            started("cmd-long", shell);
            printed("stdout", "compiling…\n");
            await untilReleased(`${name}.release`);
            completed("cmd-long", shell, {
              stdout: "compiling…\ndone\n",
              stderr: "",
              exitCode: 0,
            });
            say("Build finished.");
            return { status: "finished" };
          }
          if (message.includes("print progress lines")) {
            const shell = { type: "shell", args: { command: "npm test" } };
            started("cmd-lines", shell);
            printed("stdout", "step 1\n");
            await untilReleased(`${name}.line-2`);
            printed("stderr", "warning: slow\n");
            await untilReleased(`${name}.line-3`);
            printed("stdout", "step 2\n");
            await untilReleased(`${name}.release`);
            // The result has no order between the two streams.
            completed("cmd-lines", shell, {
              stdout: "step 1\nstep 2\n",
              stderr: "warning: slow\n",
              exitCode: 0,
            });
            say("Tests pass.");
            return { status: "finished" };
          }
          if (message.includes("tour:")) {
            if (message.includes("tour: shell")) {
              tool(
                "t-shell",
                { type: "shell", args: { command: "npm test" } },
                {
                  stdout: "4 passing",
                  stderr: "",
                  exitCode: 0,
                },
              );
            } else if (message.includes("tour: write")) {
              tool(
                "t-write",
                { type: "write", args: { path: "notes.txt", fileText: "hi\n" } },
                {
                  path: "notes.txt",
                  linesCreated: 1,
                  fileSize: 3,
                },
              );
            } else if (message.includes("tour: edit")) {
              tool(
                "t-edit",
                { type: "edit", args: { path: "app.ex" } },
                {
                  linesAdded: 2,
                  linesRemoved: 1,
                  diffString: "-old line\n+new line\n+another line",
                },
              );
            } else if (message.includes("tour: delete")) {
              tool("t-delete", { type: "delete", args: { path: "old.txt" } }, { fileSize: 12 });
            } else if (message.includes("tour: image")) {
              // Cursor picks the path itself: the call is announced before it has one.
              tool(
                "t-image",
                { type: "generateImage", args: { description: "a cat" } },
                { filePath: "cat.png", imageData: "iVBORw0KGgo=" },
              );
            } else if (message.includes("tour: read")) {
              tool(
                "t-read",
                { type: "read", args: { path: "README.md" } },
                {
                  content: "# Shop\n",
                  totalLines: 1,
                  fileSize: 7,
                },
              );
            } else if (message.includes("tour: ls")) {
              const leaf = (absPath, names) => ({
                absPath,
                childrenDirs: [],
                childrenFiles: names.map((name) => ({ name })),
                childrenWereProcessed: true,
                fullSubtreeExtensionCounts: {},
                numFiles: names.length,
              });
              tool(
                "t-ls",
                { type: "ls", args: { path: "src" } },
                {
                  directoryTreeRoot: {
                    ...leaf("src", ["app.ex"]),
                    childrenDirs: [leaf("src/web", ["router.ex", "live.ex"])],
                  },
                },
              );
            } else if (message.includes("tour: glob")) {
              tool(
                "t-glob",
                { type: "glob", args: { globPattern: "**/*.ex" } },
                {
                  files: ["lib/app.ex", "lib/web.ex"],
                  totalFiles: 2,
                  clientTruncated: false,
                  ripgrepTruncated: false,
                },
              );
            } else if (message.includes("tour: grep-count")) {
              tool(
                "t-grep",
                { type: "grep", args: { pattern: "needle", outputMode: "count" } },
                {
                  workspaceResults: {
                    ws: {
                      type: "count",
                      output: {
                        counts: [
                          { file: "a.ex", count: 1 },
                          { file: "b.ex", count: 3 },
                        ],
                        total: 4,
                      },
                    },
                  },
                },
              );
            } else if (message.includes("tour: grep")) {
              tool(
                "t-grep",
                { type: "grep", args: { pattern: "needle" } },
                {
                  workspaceResults: {
                    ws: {
                      type: "content",
                      output: {
                        matches: [{ file: "a.ex", lineNumber: 3, line: "a needle here" }],
                        totalMatches: 1,
                      },
                    },
                  },
                },
              );
            } else if (message.includes("tour: semsearch")) {
              tool(
                "t-sem",
                { type: "semSearch", args: { query: "how auth works" } },
                {
                  results: "lib/auth.ex handles it",
                },
              );
            } else if (message.includes("tour: lints")) {
              tool(
                "t-lints",
                { type: "readLints", args: { paths: ["app.ex"] } },
                {
                  fileDiagnostics: [
                    {
                      path: "app.ex",
                      diagnosticsCount: 1,
                      diagnostics: [
                        {
                          severity: "warning",
                          message: "unused variable x",
                          source: "lint",
                          code: "W1",
                          range: { start: { line: 4, character: 2 } },
                        },
                      ],
                    },
                  ],
                  totalFiles: 1,
                  totalDiagnostics: 1,
                },
              );
            } else if (message.includes("tour: mcp")) {
              const mcp = {
                type: "mcp",
                args: { providerIdentifier: "docs", toolName: "search", args: { q: "x" } },
              };
              tool("t-mcp", mcp, { content: [{ text: { text: "found it" } }], isError: false });
              tool("t-mcp2", mcp, { content: [{ text: { text: "boom" } }], isError: true });
            } else if (message.includes("tour: todos")) {
              const todos = [
                { content: "Keep me", status: "inProgress" },
                { content: "Dropped", status: "cancelled" },
                { content: "   ", status: "pending" },
              ];
              tool("t-todos", { type: "updateTodos", args: { todos } }, { todos });
            }
            say("Tour done.");
            return { status: "finished" };
          }
          if (message.includes("hand a task to a subagent")) {
            const task = {
              type: "task",
              args: {
                description: "Survey the code",
                prompt: "List the modules",
                ...(message.includes("on another model") ? { model: "composer-2" } : {}),
              },
            };
            started("task-1", task);
            const nested = (taskUpdate) =>
              sendOptions.onDelta({
                update: { type: "tool-call-delta", callId: "task-1", taskUpdate },
              });
            nested({ type: "text-delta", text: "Looking around." });
            if (message.includes("step by step")) {
              const read = { type: "read", args: { path: "lib/app.ex" } };
              nested({ type: "thinking-delta", text: "Modules live " });
              nested({ type: "thinking-delta", text: "in lib." });
              nested({ type: "tool-call-started", callId: "sub-live", toolCall: read });
              await untilReleased(`${name}.sub-read`);
              nested({
                type: "tool-call-completed",
                callId: "sub-live",
                toolCall: {
                  ...read,
                  result: {
                    status: "success",
                    value: { content: "defmodule App", totalLines: 1, fileSize: 14 },
                  },
                },
              });
              nested({ type: "text-delta", text: "There are " });
              nested({ type: "text-delta", text: "three modules." });
              await untilReleased(`${name}.release`);
              // The task's result tells all of its work again.
              completed("task-1", task, {
                isBackground: false,
                backgroundReason: "unspecified",
                conversationSteps: [
                  { type: "assistantMessage", message: { text: "Looking around." } },
                  { type: "thinkingMessage", message: { text: "Modules live in lib." } },
                  { type: "assistantMessage", message: { text: "There are three modules." } },
                ],
              });
              say("The survey is in.");
              return { status: "finished" };
            }
            if (message.includes("and say nothing more about it")) {
              // The subagent never reports back; the run ends however the
              // control file (or a cancel) ends it.
              for (;;) {
                const release = liveControl().releaseRun;
                if (release === "finished") {
                  say("Done.");
                  return { status: "finished" };
                }
                if (release === "cancelled") return { status: "cancelled" };
                if (release === "error")
                  return { status: "error", error: { message: "the run broke" } };
                const tick = await Promise.race([
                  cancelled.then(() => "cancel"),
                  new Promise((resolve) => setTimeout(() => resolve("tick"), 25)),
                ]);
                if (tick === "cancel") return { status: "cancelled" };
              }
            }
            if (message.includes("empty ls")) {
              const ls = { type: "ls", args: { path: "src" } };
              nested({ type: "tool-call-started", callId: "sub-ls", toolCall: ls });
              nested({
                type: "tool-call-completed",
                callId: "sub-ls",
                toolCall: {
                  ...ls,
                  result: {
                    status: "success",
                    value: {
                      directoryTreeRoot: {
                        absPath: "src",
                        childrenDirs: [
                          {
                            absPath: "src/web",
                            childrenDirs: [],
                            childrenFiles: [],
                            childrenWereProcessed: true,
                            fullSubtreeExtensionCounts: {},
                            numFiles: 0,
                          },
                        ],
                        childrenFiles: [],
                        childrenWereProcessed: true,
                        fullSubtreeExtensionCounts: {},
                        numFiles: 0,
                      },
                    },
                  },
                },
              });
            } else if (message.includes("empty lints")) {
              const lints = { type: "readLints", args: { paths: ["app.ex"] } };
              nested({ type: "tool-call-started", callId: "sub-lints", toolCall: lints });
              nested({
                type: "tool-call-completed",
                callId: "sub-lints",
                toolCall: {
                  ...lints,
                  result: {
                    status: "success",
                    value: { fileDiagnostics: [], totalFiles: 1, totalDiagnostics: 0 },
                  },
                },
              });
            } else if (message.includes("empty mcp")) {
              const mcp = {
                type: "mcp",
                args: { providerIdentifier: "docs", toolName: "search", args: {} },
              };
              nested({ type: "tool-call-started", callId: "sub-mcp", toolCall: mcp });
              nested({
                type: "tool-call-completed",
                callId: "sub-mcp",
                toolCall: {
                  ...mcp,
                  result: { status: "success", value: { content: [], isError: false } },
                },
              });
            } else {
              const read = { type: "read", args: { path: "lib/app.ex" } };
              nested({ type: "tool-call-started", callId: "sub-read", toolCall: read });
              nested({
                type: "tool-call-completed",
                callId: "sub-read",
                toolCall: {
                  ...read,
                  result: {
                    status: "success",
                    value: { content: "defmodule App", totalLines: 1, fileSize: 14 },
                  },
                },
              });
            }
            completed("task-1", task, {
              isBackground: false,
              backgroundReason: "unspecified",
              conversationSteps: [
                { type: "assistantMessage", message: { text: "There are three modules." } },
              ],
              resultSuffix: "Survey complete.",
            });
            say("The survey is in.");
            return { status: "finished" };
          }
          if (message.includes("run a failing command")) {
            // The SDK reports a command that ran as a success, whatever it exited with.
            const shell = { type: "shell", args: { command: "npm test" } };
            tool("cmd-failing", shell, { stdout: "1 failing\n", stderr: "", exitCode: 1 });
            say("The tests fail.");
            return { status: "finished" };
          }
          if (message.includes("call the project's MCP server")) {
            const call = {
              type: "mcp",
              args: { providerIdentifier: "project", toolName: "where" },
            };
            started("mcp-project", call);
            completed("mcp-project", call, await callProjectServer(cwd));
            return { status: "finished" };
          }
          if (message.includes("run a command and wait")) {
            // A shell that runs until the run is cancelled; the SDK then reports the
            // killed shell as a finished tool call, like any other.
            const toolCall = { type: "shell", args: { command: "npm test" } };
            sendOptions.onDelta({
              update: { type: "tool-call-started", callId: "cmd-1", toolCall },
            });
            await cancelled;
            log({ event: "tool-completed", callId: "cmd-1" });
            sendOptions.onDelta({
              update: {
                type: "tool-call-completed",
                callId: "cmd-1",
                toolCall: {
                  ...toolCall,
                  result: { status: "success", value: { stdout: "", stderr: "", exitCode: 143 } },
                },
              },
            });
            return { status: "cancelled" };
          }
          if (message.includes("use some tokens")) {
            // A run of two model turns, each reporting what it used.
            say("Counted.");
            for (const usage of control.turnUsage ?? [])
              sendOptions.onDelta({ update: { type: "turn-ended", usage } });
            return { status: "finished" };
          }
          if (message.includes("outlive the MC")) {
            // A run still going when the MC stops: it never ends, so Cursor's
            // store keeps listing it as running.
            started("build-1", { type: "shell", args: { command: "npm run build" } });
            await new Promise(() => {});
          }
          if (message.includes("ignore the cancel")) {
            // A run that never confirms a cancellation.
            await new Promise(() => {});
            return { status: "cancelled" };
          }
          if (message.includes("wait")) {
            await cancelled;
            return { status: "cancelled" };
          }
          if (message.includes("make a plan")) {
            // Plan mode: the task list, then the plan itself.
            const todos = [
              { content: "Read the code", status: "completed" },
              { content: "Write the plan", status: "inProgress" },
              { content: "Dropped", status: "cancelled" },
            ];
            sendOptions.onDelta({
              update: {
                type: "tool-call-completed",
                callId: "todos-1",
                toolCall: {
                  type: "updateTodos",
                  args: { todos },
                  result: { status: "success", value: { todos } },
                },
              },
            });
            const plan = { type: "createPlan", args: { plan: "# Plan\n- do it" } };
            sendOptions.onDelta({
              update: { type: "tool-call-started", callId: "plan-1", toolCall: plan },
            });
            sendOptions.onDelta({
              update: {
                type: "tool-call-completed",
                callId: "plan-1",
                toolCall: { ...plan, result: { status: "success", value: {} } },
              },
            });
            return { status: "finished" };
          }
          if (message.includes("a command that cannot start")) {
            // The shell could not be spawned: the tool call fails and the run goes on.
            const toolCall = { type: "shell", args: { command: "nosuchtool --version" } };
            sendOptions.onDelta({
              update: { type: "tool-call-started", callId: "cmd-1", toolCall },
            });
            sendOptions.onDelta({
              update: {
                type: "tool-call-completed",
                callId: "cmd-1",
                toolCall: {
                  ...toolCall,
                  result: { status: "error", error: "spawn nosuchtool ENOENT" },
                },
              },
            });
            say("That tool is not installed.");
            return { status: "finished" };
          }
          if (keys || message.includes("Return JSON with keys")) {
            const names = keys
              ? keys[1].split(",").map((k) => k.trim())
              : ["title", "needsRefinement"];
            say(
              JSON.stringify(
                Object.fromEntries(
                  names.map((k) => [k, k === "needsRefinement" ? false : `cursor ${k}`]),
                ),
              ),
            );
          } else if (message.includes("leave a command running")) {
            // A shell the run started and never reported finished.
            sendOptions.onDelta({
              update: {
                type: "tool-call-started",
                callId: "cmd-bg",
                toolCall: { type: "shell", args: { command: "npm run dev" } },
              },
            });
            say("Started it.");
          } else {
            say("Hello from Cursor");
          }
          return { status: "finished" };
        },
      };
      const wait = run.wait;
      run.wait = async () => {
        const result = await wait();
        settleRun(result.status);
        return result;
      };
      return run;
    },
  };
};

const acp = makeCursorAcp({
  mode,
  host: process,
  platform: process.env.HAL_C2_CURSOR_PLATFORM ?? "linux",
  catalogTimeoutMs: control.catalogTimeoutMs ?? 10000,
  write: (message) => process.stdout.write(`${JSON.stringify(message)}\n`),
  sdk: {
    version: "1.0.31",
    store,
    useHttp1: () => log({ event: "http1" }),
    envApiKey: process.env.CURSOR_API_KEY?.trim() || undefined,
    createAgent: async (options) => {
      const agent = makeAgent(options);
      if (agentStores.kept()) agentStores.made(agent.agentId, options.local?.cwd);
      return agent;
    },
    resumeAgent: async (agentId, options, storeCwd) => {
      if (agentStores.kept()) agentStores.resume(agentId, options, storeCwd);
      return makeAgent(options, agentId);
    },
    me: async (key) => {
      log({ event: "me" });
      if (refused(key)) throw authError();
      if (control.freePlan === true) {
        throw new Error("Free plan users cannot use the Cursor SDK. Upgrade to a paid plan.");
      }
      if (control.meError === "blocked") {
        throw new Error("403 Forbidden: permission denied by team settings");
      }
      if (control.meError === "boom") throw new Error("network unreachable");
      return control.noEmail === true
        ? { apiKeyName: "HAL-C2" }
        : { userEmail: control.email ?? "dev@example.com", apiKeyName: "HAL-C2" };
    },
    listModels: async (key) => {
      if (refused(key)) throw authError();
      if (control.freePlan === true) {
        throw new Error("Free plan users cannot use the Cursor SDK. Upgrade to a paid plan.");
      }
      if (control.catalogError === true) throw new Error("socket hang up");
      log({ event: "models" });
      if (control.catalogHang === true || ++catalogReads <= (control.catalogHangs ?? 0))
        await new Promise(() => {});
      return (
        control.models ?? [
          ["composer-2", "Composer 2"],
          ["gpt-5", "GPT-5"],
        ]
      ).map(([id, displayName]) => ({
        id,
        displayName,
        // `aliases`, `parameters` and `variants` in the control give a model its own.
        ...(control.aliases?.[id] ? { aliases: control.aliases[id] } : {}),
        ...(control.parameters?.[id] ? { parameters: control.parameters[id] } : {}),
        ...(control.variants?.[id] ? { variants: control.variants[id] } : {}),
      }));
    },
    login: async ({ store, signal, onLoginUrl }) => {
      log({ event: "login" });
      onLoginUrl("https://cursor.test/login");
      const done = path.join(dir, `${name}.login-done`);
      await new Promise((resolve, reject) => {
        const timer = setInterval(() => {
          if (signal.aborted) {
            clearInterval(timer);
            reject(new Error("Cursor sign-in was declined."));
          } else if (fs.existsSync(done)) {
            clearInterval(timer);
            resolve();
          }
        }, 20);
      });
      if (control.loginError) throw new Error(control.loginError);
      await store.save({ apiKey: "cursor-key" });
    },
    isAuthError: (cause) => cause?.auth === true,
  },
});

const lines = readline.createInterface({ input: process.stdin });
lines.on("line", (line) => {
  if (line.trim() === "") return;
  const message = JSON.parse(line);
  log({
    event: message.method ? "request" : "response",
    method: message.method ?? null,
    id: message.id ?? null,
    result: message.result ?? null,
  });
  // A probe the MC is still waiting on: its first request never answers.
  if (control.hangInitialize === true && message.method === "initialize") return;
  void acp.receive(message);
});
lines.on("close", () => process.exit(0));
