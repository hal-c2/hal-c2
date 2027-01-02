// features/providers/acp-registry.feature and grok.feature on the terminal client: what a thread
// shows of an ACP agent's crash, plan, approval, notice, context, tool results and MCP calls. The
// items are what the MC writes for its own steps of these scenarios (acp_display_steps.exs,
// acp_client_policy_steps.exs, grok_corners_steps.exs), less what `HalC2.Web.Wire` keeps back:
// a call's output is asked for once its row opens.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { clickText, hostState, plain, recorded, settle, shownText } from "../threadWorld.ts";
import {
  addItem,
  currentRun,
  itemsOf,
  lastOf,
  linesOf,
  messageItem,
  NOW_MS,
  setItem,
  setRequest,
  setThread,
  settleRun,
  startRun,
  sync,
  time,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { findObject, pressKey, snapshot, typeText, settle as settleHost } from "../world.ts";
import { composer } from "./composer.steps.ts";
import { chooseInPicker, openModelPicker } from "./controls.steps.ts";
import { noList, planRows } from "./opencode-turns.steps.ts";
import { shownLines } from "./subagent-states.steps.ts";
import { openWithModels } from "./timeline-marks.steps.ts";
import { returnedRows, servesReturned, type ReturnsWorld } from "./timeline-tool-calls.steps.ts";

/** The row of the call `label`: its mark says how it went. */
const callRow = (ctx: TurnWorld, label: string) => {
  const rows = itemsOf(ctx, "work")
    .flatMap(linesOf)
    .filter((row) => row.includes(label));
  expect(rows).toHaveLength(1);
  return rows[0]!;
};

/** Opens the call `label` and waits for what it returned. */
async function open(ctx: ReturnsWorld, label: string) {
  await clickText(ctx, label);
  await settle();
  await ctx.host!.settled();
}

/** Resolves once the client asks for a call's output, which it does a throttle after a change. */
function answersNext(ctx: ReturnsWorld, output: string): Promise<void> {
  const asked = Promise.withResolvers<void>();
  ctx.fake!.override("getCommandOutput", async () => {
    asked.resolve();
    return { output, running: false };
  });
  return asked.promise;
}

// --- a crash while the session opens (upstream #28419) -------------------------------------------

const SESSION = "acme-session-4f1c";
const ENDINGS: Record<string, string> = {
  'killed by "SIGKILL"': 'by the signal "SIGKILL"',
  "ended with exit code 3": "with exit code 3",
};

step(
  /^"acme" is (killed by "SIGKILL"|ended with exit code 3) while the MC opens its session$/,
  async (ctx: TurnWorld, ended: string) => {
    const fixture = await turns(ctx);
    await startRun(ctx, 60);
    await addItem(ctx, "assistant_message", { text: "Hello." });
    await settleRun(ctx, "completed", 5);
    // The session the thread had, which the next turn was to resume.
    fixture.providerThreads = [
      {
        id: "provider-thread-1",
        driver: "acpRegistry",
        providerInstanceId: "acme",
        providerSessionId: `provider-session:acme:${ctx.thread!.id}`,
        nativeThreadRef: { driver: "acpRegistry", nativeId: SESSION, strength: "strong" },
        status: "idle",
        updatedAt: time(NOW_MS),
      },
    ];
    await startRun(ctx, 5);
    await addItem(ctx, "error", {
      status: "failed",
      title: "Turn failed to start",
      failure: {
        class: "provider_error",
        code: "turn_start_failed",
        // `HalC2.ProviderEnding.opening/2`.
        message: `acme ended while opening its session, ${ENDINGS[ended]}. Check the MC's logs for details.`,
      },
    });
    await settleRun(ctx, "failed", 1);
  },
);

/** What the screen says, its wrapped rows joined. */
const words = async (ctx: TurnWorld) => (await snapshot(ctx)).replace(/[│\s]+/g, " ");

step(
  /^the thread says the agent ended while opening its session, (.+)$/,
  async (ctx: TurnWorld, how: string) => {
    expect(await words(ctx)).toContain("Turn failed to start");
    expect(await words(ctx)).toContain(`acme ended while opening its session, ${how}.`);
  },
);

step("it says to check the MC's logs for details", async (ctx: TurnWorld) => {
  expect(await words(ctx)).toContain("Check the MC's logs for details.");
});

step("it shows no internal session id", async (ctx: TurnWorld) => {
  for (const said of [await snapshot(ctx), shownLines(ctx).join("\n")]) {
    expect(said).not.toContain(SESSION);
    expect(said).not.toContain("provider-session:");
  }
});

// --- a plan with a cancelled step (upstream #25564) ----------------------------------------------

type StepStatus = "pending" | "running" | "completed";
const PLAN = "plan:acpRegistry:acp-plan:run-1";

/** The agent's plan as `TurnWriter.write_todo/4` keeps it: one item and one record, rewritten. */
async function writePlan(ctx: TurnWorld, listed: ReadonlyArray<readonly [string, StepStatus]>) {
  const fixture = await turns(ctx);
  const steps = listed.map(([text, status], at) => ({ id: `step-${at}`, text, status }));
  const status = listed.every(([, each]) => each === "completed") ? "completed" : "active";
  const known = fixture.plans.find((plan) => plan.id === PLAN);
  if (known) {
    Object.assign(known, { steps, status });
    await setItem(ctx, "plan-item", { steps });
    return;
  }
  const runId = currentRun(ctx);
  const base = { id: PLAN, threadId: ctx.thread!.id, runId, nodeId: null };
  fixture.plans.push({ ...base, kind: "todo_list", status, steps });
  await addItem(ctx, "todo_list", { id: "plan-item", planId: PLAN, steps });
}

step("{string} shares a plan of three steps", async (ctx: TurnWorld) => {
  await startRun(ctx, 10);
  await writePlan(ctx, [
    ["Read the code", "running"],
    ["Fix the bug", "pending"],
    ["Run the tests", "pending"],
  ]);
  expect(await planRows(ctx)).toEqual([
    "◆ Plan · 0/3 done",
    "⟳ Read the code",
    "○ Fix the bug",
    "○ Run the tests",
  ]);
});

step(
  "{string} completes the first and last steps and cancels the second",
  async (ctx: TurnWorld) => {
    // The MC leaves a cancelled entry out of the list it sends.
    await writePlan(ctx, [
      ["Read the code", "completed"],
      ["Run the tests", "running"],
    ]);
    expect(await planRows(ctx)).toEqual([
      "◆ Plan · 1/2 done",
      "✓ Read the code",
      "⟳ Run the tests",
    ]);
    await writePlan(ctx, [
      ["Read the code", "completed"],
      ["Run the tests", "completed"],
    ]);
  },
);

step(
  "the plan shows the two completed steps and leaves the cancelled one out",
  async (ctx: TurnWorld) => {
    expect(callRow(ctx, "Updated plan")).toContain("2/2 done");
    await clickText(ctx, "Updated plan");
    const [, ...steps] = linesOf(lastOf(ctx, "work")).map((row) => row.trim());
    expect(steps).toEqual(["✓ Read the code", "✓ Run the tests"]);
    const screen = await snapshot(ctx);
    for (const row of steps) expect(screen).toContain(row);
    expect(screen).not.toContain("Fix the bug");
    await clickText(ctx, "Updated plan");
    expect(await snapshot(ctx)).not.toContain("Read the code");
  },
);

step("the plan is complete", async (ctx: TurnWorld) => {
  // Nothing is left to follow, so the list above the prompt is gone though the turn goes on.
  await noList(ctx);
});

// --- an approval that names only its call (upstream #26647) ---------------------------------------

step("the thread runs {string} with approval required", async (ctx: TurnWorld) => {
  await setThread(ctx, { runtimeMode: "approval-required" });
  expect(await snapshot(ctx)).toContain("Supervised");
});

step(
  "{string} announced it will run {string}",
  async (ctx: ReturnsWorld, _: string, line: string) => {
    await startRun(ctx, 5);
    servesReturned(ctx, { build: "" });
    await addItem(ctx, "command_execution", {
      id: "build",
      title: "Build",
      input: line,
      status: "running",
    });
  },
);

const REQUEST = "runtime-request:acpRegistry:7";

step("{string} asks permission naming only that tool call", async (ctx: ReturnsWorld) => {
  const announced = (await turns(ctx)).items.find((item) => item.id === "build")!;
  await addItem(ctx, "approval_request", {
    id: "turn-item:approval:7",
    requestId: REQUEST,
    requestKind: "command",
    prompt: announced.input,
    status: "waiting",
  });
});

step("the user is asked to approve running {string}", async (ctx: TurnWorld, line: string) => {
  const screen = await snapshot(ctx);
  expect(screen).toContain("Waiting for approval · Command");
  expect(screen).toContain(line);
  // Once, on the call it is for.
  expect(screen.split("Waiting for approval")).toHaveLength(2);
  expect(screen).toMatch(/\[(Approve|Allow)[^\]]*\]/);
});

step("once the user approves, {string} can run it in a terminal", async (ctx: ReturnsWorld) => {
  // The row is approved once the client has seen it drawn.
  await settleHost(ctx);
  await pressKey(ctx, "Ctrl+A");
  await settle();
  expect(recorded(ctx, "approve")).toEqual([[ctx.thread!.id, REQUEST, "accept", undefined]]);
  await setRequest(ctx, REQUEST, { status: "resolved", resolvedAt: time(NOW_MS) });
  await setItem(ctx, "turn-item:approval:7", { status: "completed" });
  expect(await snapshot(ctx)).not.toContain("Waiting for approval");
  servesReturned(ctx, { build: "built" });
  await setItem(ctx, "build", { status: "completed", exitCode: 0 });
  expect(callRow(ctx, "python3 build.py")).toContain("✓");
  await open(ctx, "python3 build.py");
  expect(returnedRows(ctx, "python3 build.py")).toEqual(["built"]);
});

// --- a notice between two parts of a reply (upstream #25704) --------------------------------------

step(
  "{string} sends the notice {string} between two parts of its reply",
  async (ctx: TurnWorld, _agent: string, title: string) => {
    ctx.columns = 120;
    await startRun(ctx, 5);
    await addItem(ctx, "assistant_message", {
      id: "reply",
      text: "The answer ",
      streaming: true,
      status: "running",
    });
    await addItem(ctx, "system_notice", { id: "notice", title, message: title });
    await setItem(ctx, "reply", {
      text: "The answer is 42.",
      streaming: false,
      status: "completed",
    });
  },
);

step("the thread shows {string} as a notice", async (ctx: TurnWorld, title: string) => {
  // One row of its own, with the mark of a finished one; what it says is not said twice.
  expect(callRow(ctx, title)).toBe(`• ${title} ✓`);
  expect(await snapshot(ctx)).toContain(title);
});

step("the reply reads as one message without it", async (ctx: TurnWorld) => {
  const replies = itemsOf(ctx, "message").filter((item) => item.align !== "right");
  const said = replies.flatMap(linesOf).filter((row) => row.includes("The answer"));
  expect(said.map((row) => row.trim())).toEqual(["The answer is 42."]);
  expect(linesOf(messageItem(ctx, "reply")).join("\n")).not.toContain("skill discovery");
  expect(await snapshot(ctx)).toContain("The answer is 42.");
});

// --- tokens spent are not the context's (upstream #22608) -----------------------------------------

const MILLION = 1_000_000;

step(
  /^"acme" reported ([\d,]+) tokens used of a 1,000,000 token window during a turn$/,
  async (ctx: TurnWorld, used: string) => {
    ctx.columns = 120;
    await openWithModels(ctx);
    const usedTokens = Number(used.replaceAll(",", ""));
    await startRun(ctx, 30);
    const fixture = await turns(ctx);
    fixture.thread = { ...fixture.thread, activeProviderThreadId: "provider-thread-1" };
    fixture.providerThreads = [
      {
        id: "provider-thread-1",
        driver: "acpRegistry",
        providerInstanceId: "acme",
        providerSessionId: null,
        nativeThreadRef: null,
        status: "active",
        contextUsage: { usedTokens, maxTokens: MILLION },
        updatedAt: time(NOW_MS),
      },
    ];
    fixture.providerTurns = [
      {
        id: "provider-turn-1",
        providerThreadId: "provider-thread-1",
        nodeId: "node-1",
        runAttemptId: null,
        nativeTurnRef: null,
        ordinal: 1,
        status: "running",
        startedAt: null,
        completedAt: null,
        tokenUsage: { usedTokens, maxTokens: MILLION, updatedAt: new Date(NOW_MS).toISOString() },
      },
    ];
    await sync(ctx);
    expect(meter(ctx)).toContain("37k/1m");
  },
);

const meter = (ctx: TurnWorld) => plain(hostState(ctx, "timeline").context);

step(
  "the turn ends with a total of 94,740 tokens spent across its model requests",
  async (ctx: TurnWorld) => {
    const fixture = await turns(ctx);
    await addItem(ctx, "assistant_message", { text: "Done." });
    // What the turn spent is the turn's own record, beside the context's size.
    Object.assign(fixture.providerTurns![0]!, {
      status: "completed",
      turnTokenUsage: {
        usageStatus: "complete",
        inputTokens: 90_000,
        outputTokens: 4_740,
        totalTokens: 94_740,
      },
    });
    fixture.providerThreads![0]!.status = "idle";
    await settleRun(ctx, "completed", 20);
  },
);

step("the context meter still shows 37,347 of 1,000,000 tokens", async (ctx: TurnWorld) => {
  expect(meter(ctx)).toContain("37k/1m");
  expect(meter(ctx)).toContain("4%");
  const screen = await snapshot(ctx);
  expect(screen).toContain("37k/1m");
  expect(screen).not.toMatch(/9[45](\.\d)?k|90k/);
});

step(
  "switching the thread to another provider is not refused for lack of context allowance",
  async (ctx: TurnWorld) => {
    const before = ctx.thread!.modelSelection.instanceId;
    await openModelPicker(ctx);
    await chooseInPicker(ctx, "Opus");
    expect(hostState(ctx, "status").kind).not.toMatch(/error|warning/);
    expect(composer(ctx).selectedModel).toBe("opus");
    expect(shownText(findObject(ctx, "composerModel").get("text"))).toContain("Opus");
    await typeText(ctx, "go on");
    await pressKey(ctx, "Enter");
    await settle();
    // The message takes the thread to the other provider.
    const sent = recorded(ctx, "sendReply");
    expect(sent).toHaveLength(1);
    expect(sent[0]![1]).toBe("go on");
    expect(before).not.toBe("claude" as never);
    expect(sent[0]![3]).toMatchObject({ instanceId: "claude", model: "opus" });
    expect(hostState(ctx, "status").kind).not.toMatch(/error|warning/);
  },
);

// --- a call that ended stays so (upstream #35844) ------------------------------------------------

step("the agent marked a tool call complete", async (ctx: ReturnsWorld) => {
  await startRun(ctx, 5);
  servesReturned(ctx, { work: "early" });
  await addItem(ctx, "command_execution", { id: "work", input: "make watch", status: "running" });
  expect(callRow(ctx, "make watch")).toContain("Running");
  await setItem(ctx, "work", { status: "completed" });
  await open(ctx, "make watch");
  expect(callRow(ctx, "make watch")).toBe("$ Ran command ✓  make watch");
});

step("its linked terminal prints more output", async (ctx: ReturnsWorld) => {
  // The MC adds it to what it keeps of the call, and has nothing new to tell the clients of it.
  servesReturned(ctx, { work: "early\nlate" });
  await sync(ctx);
});

step("the call still shows as complete", async (ctx: ReturnsWorld) => {
  expect(callRow(ctx, "make watch")).toBe("$ Ran command ✓  make watch");
  // Opened again, it has what came late.
  await clickText(ctx, "make watch");
  expect(returnedRows(ctx, "make watch")).toEqual([]);
  await open(ctx, "make watch");
  expect(returnedRows(ctx, "make watch")).toEqual(["early", "late"]);
  expect(callRow(ctx, "make watch")).toBe("$ Ran command ✓  make watch");
  const screen = await snapshot(ctx);
  expect(screen).toContain("late");
  expect(screen).not.toMatch(/Running|No output yet/);
});

// --- a result that takes the place of what streamed (upstream #35862) ------------------------------

step("a tool in the root session streamed partial output", async (ctx: ReturnsWorld) => {
  await startRun(ctx, 5);
  servesReturned(ctx, { index: "a partial line" });
  await addItem(ctx, "command_execution", { id: "index", input: "make index", status: "running" });
  await open(ctx, "make index");
  expect(returnedRows(ctx, "make index")).toEqual(["a partial line"]);
});

step("the agent replaces its content with the final result", async (ctx: ReturnsWorld) => {
  const asked = answersNext(ctx, "the result");
  await setItem(ctx, "index", { status: "completed" });
  await asked;
  await settle();
});

step("only the final result appears as output", async (ctx: ReturnsWorld) => {
  expect(returnedRows(ctx, "make index")).toEqual(["the result"]);
  const screen = await snapshot(ctx);
  expect(screen).toContain("the result");
  expect(screen).not.toContain("a partial line");
});

step("an ACP tool streams text followed by a patch", async (ctx: ReturnsWorld) => {
  await startRun(ctx, 5);
  servesReturned(ctx, {
    rewrite: "Rewriting notes\nnotes.txt\n--- before\nold\n\n+++ after\nnew\n",
  });
  await addItem(ctx, "dynamic_tool", {
    id: "rewrite",
    toolName: "Rewrite",
    input: {},
    status: "running",
  });
  await setItem(ctx, "rewrite", { status: "completed" });
  await open(ctx, "Rewrite");
});

step("the output includes the text followed by the patch", async (ctx: ReturnsWorld) => {
  const patch = ["notes.txt", "--- before", "old", "", "+++ after", "new"];
  expect(returnedRows(ctx, "⚙ Rewrite")).toEqual(["Rewriting notes", ...patch]);
  const screen = await snapshot(ctx);
  for (const row of ["Rewriting notes", ...patch]) expect(screen).toContain(row);
});

// --- a null name (upstream #35869) ----------------------------------------------------------------

step(
  "an ACP v1 agent sends a null name while updating a named tool call",
  async (ctx: ReturnsWorld) => {
    await startRun(ctx, 5);
    // The MC names the call by its title and keeps both, as it has no other to give.
    const named = { toolName: "lookup", title: "Look it up", input: {} };
    await addItem(ctx, "dynamic_tool", { id: "nulled", ...named, status: "running" });
    expect(callRow(ctx, "Look it up")).toContain("Running");
    await setItem(ctx, "nulled", { status: "completed" });
  },
);

step("the call keeps its original name", async (ctx: ReturnsWorld) => {
  expect(callRow(ctx, "Look it up")).toBe("⚙ Look it up ✓");
  expect(await snapshot(ctx)).toContain("Look it up ✓");
});

// --- a Grok background command that failed (upstream #19938) ---------------------------------------

step(
  "Grok finishes a background command with a failure before its turn ends",
  async (ctx: TurnWorld) => {
    await startRun(ctx, 10);
    await addItem(ctx, "command_execution", {
      id: "sh-1",
      input: "npm run dev",
      status: "running",
    });
    expect(callRow(ctx, "npm run dev")).toContain("Running");
    // The wire says of a failed command that it failed, not what it printed.
    await setItem(ctx, "sh-1", { status: "failed", exitCode: 1, outputIndicatesFailure: true });
  },
);

step("Grok then sends an update for the command without a result", (ctx: TurnWorld) =>
  setItem(ctx, "sh-1", { updatedAt: time(NOW_MS) }),
);

step("the command reads as failed, not running and not succeeded", async (ctx: TurnWorld) => {
  // The turn's work is folded.
  await clickText(ctx, "Worked for");
  expect(callRow(ctx, "npm run dev")).toBe("$ Ran command ✗ Failed  npm run dev");
  // Nothing of it is listed as still at work.
  expect(itemsOf(ctx, "background")).toEqual([]);
  expect(await snapshot(ctx)).not.toMatch(/Running|Waiting on/);
});

// --- Grok's MCP calls (upstream #35502) ------------------------------------------------------------

const PAGE = '{"content":[{"text":"{\\"url\\":\\"/pages/a.html\\"}","type":"text"}]}';
const LOST = '{"content":[{"text":"Page not found","type":"text"}],"isError":true}';

step(
  "a Grok thread calls an MCP tool on any connected MCP server through Grok's {string} wrapper",
  async (ctx: ReturnsWorld, wrapper: string) => {
    expect(wrapper).toBe("use_tool");
    ctx.rows = 50;
    ctx.columns = 140;
    await startRun(ctx, 10);
    servesReturned(ctx, { "m-1": PAGE, "m-2": LOST });
    const calls = [
      ["m-1", "hal-c2.html_render", { path: "a.html" }],
      ["m-2", "pencil.browser__open", { action: "load-page" }],
    ] as const;
    for (const [id, toolName, input] of calls)
      await addItem(ctx, "dynamic_tool", { id, toolName, input, status: "running" });
  },
);

step("the tool call succeeds or returns an error", async (ctx: ReturnsWorld) => {
  await setItem(ctx, "m-1", { status: "completed" });
  await setItem(ctx, "m-2", { status: "failed", output: { isError: true } });
  await clickText(ctx, "previous tool call");
  await settle();
});

step(
  "the Grok adapter normalizes the call into the real MCP server, tool name, arguments and standard CallToolResult",
  async (ctx: ReturnsWorld) => {
    expect(await snapshot(ctx)).not.toContain("use_tool");
    await open(ctx, "hal-c2.html_render");
    await open(ctx, "pencil.browser__open");
    const rows = linesOf(lastOf(ctx, "work"))
      .map((row) => row.trim())
      .filter((row) => !row.endsWith("Show fewer tool calls"));
    const at = (label: string) => rows.findIndex((row) => row.includes(label));
    const [first, second] = [at("hal-c2.html_render"), at("pencil.browser__open")];
    expect(first).toBeGreaterThanOrEqual(0);
    expect(rows.slice(first + 1, second)).toEqual(['{"path":"a.html"}', PAGE]);
    expect(rows.slice(second + 1)).toEqual(['{"action":"load-page"}', LOST]);
  },
);

step(
  "failed Grok MCP calls are marked as errors while successful ones such as {string} work like any MCP tool",
  async (ctx: ReturnsWorld, tool: string) => {
    expect(callRow(ctx, `hal-c2.${tool}`)).toBe(`⚙ hal-c2.${tool} ✓  a.html`);
    expect(callRow(ctx, "pencil.browser__open")).toBe("⚙ pencil.browser__open ✗ Failed");
    // Folded, the turn says that a call of it failed.
    await settleRun(ctx, "completed", 5);
    await clickText(ctx, "Worked for");
    expect(shownLines(ctx)).toContain("▾ Used 2 tools ✗");
  },
);
