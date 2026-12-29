// features/timeline/tool-calls.feature on the terminal client: the thread is
// the MC's projection (turnWorld.ts), read through the client's adapter.
import { expect } from "bun:test";

import { TextAttributes, type CapturedSpan, type RGBA } from "@opentui/core";

import { hasControls } from "../../../src/controlCharacters.ts";
import { threadKey } from "../../../src/host/sidebarState.ts";
import { TOOL_ICONS } from "../../../src/icons.ts";
import { setColourTheme, THEME } from "../../../src/theme.ts";
import { step } from "../../steps.ts";
import { findObject, pressKey, snapshot } from "../world.ts";
import { project, shell } from "../fakeClient.ts";
import {
  clickText,
  hostState,
  openThread,
  plain,
  recorded,
  settle,
  shownText,
  timelineText,
} from "../threadWorld.ts";
import { readsDuration } from "./timeline-streaming.steps.ts";
import {
  addCommand,
  addFileChange,
  addItem,
  currentRun,
  itemsOf,
  lastOf,
  linesOf,
  messageItem,
  setItem,
  setThread,
  settleRun,
  startRun,
  turns,
  type ShownItem,
  type TurnWorld,
  time,
} from "../turnWorld.ts";

interface ToolWorld extends TurnWorld {
  changedFiles?: string[];
}

/** The newest tool call's row: the last line of the last work group that is not its toggle. */
function lastCall(ctx: TurnWorld) {
  const row = lastOf(ctx, "work").lines.findLast(isCallRow);
  if (!row) throw new Error("the work group shows no tool call");
  return row;
}

// A command's row opens its output; its output lines below it are not calls.
const isCallRow = (line: ShownItem["lines"][number]) =>
  line.action === null ||
  line.action === "command.toggle" ||
  line.action === "thread.open" ||
  line.action === "diff.item";
const callRows = (group: ShownItem) => group.lines.filter(isCallRow);

// --- groups of calls -------------------------------------------------------------------

step("the agent has run five tool calls in a row in the running turn", async (ctx: TurnWorld) => {
  await startRun(ctx);
  for (let n = 1; n <= 5; n += 1) await addCommand(ctx, n);
});

step("the latest tool call is shown", async (ctx: TurnWorld) => {
  expect(plain(lastCall(ctx).text)).toContain("bun test cart-5");
  expect(await snapshot(ctx)).toContain("bun test cart-5");
});

step("the other four are behind {string}", async (ctx: TurnWorld, label: string) => {
  const group = lastOf(ctx, "work");
  expect(callRows(group)).toHaveLength(1);
  expect(plain(group.lines.at(-1)!.right!.text)).toBe(label);
  const screen = await snapshot(ctx);
  expect(screen).toContain(label);
  for (const hidden of [1, 2, 3, 4]) expect(screen).not.toContain(`bun test cart-${hidden}`);
});

step("the user shows the previous tool calls", async (ctx: TurnWorld) => {
  await clickText(ctx, "previous tool calls");
});

step("all five tool calls are shown", async (ctx: TurnWorld) => {
  const group = lastOf(ctx, "work");
  expect(callRows(group)).toHaveLength(5);
  const screen = await snapshot(ctx);
  for (const shown of [1, 2, 3, 4, 5]) expect(screen).toContain(`bun test cart-${shown}`);
});

step("the user hides them again", async (ctx: TurnWorld) => {
  await clickText(ctx, "Show fewer tool calls");
});

// The running group is one row: the latest call, the count of the ones before it beside it.
async function oneLiveRow(ctx: TurnWorld, call: string, label: string) {
  const group = lastOf(ctx, "work");
  expect(group.lines).toHaveLength(1);
  const [row] = group.lines;
  expect(plain(row!.text)).toContain(call);
  expect(plain(row!.right!.text)).toBe(label);
  const screen = (await snapshot(ctx)).split("\n").find((shown) => shown.includes(call));
  expect(screen).toContain(label);
}

step(
  "one row shows the latest tool call with {string} beside it",
  async (ctx: TurnWorld, label: string) => oneLiveRow(ctx, "bun test cart-5", label),
);

step("the agent starts a sixth tool call", async (ctx: TurnWorld) => {
  await addCommand(ctx, 6);
});

step(
  "the row shows the sixth tool call with {string} beside it",
  async (ctx: TurnWorld, label: string) => oneLiveRow(ctx, "bun test cart-6", label),
);

step("the user opens the row", async (ctx: TurnWorld) => {
  await clickText(ctx, "previous tool calls");
});

step(
  "the latest tool call of a running turn failed and the live row reads {string}",
  async (ctx: TurnWorld, label: string) => {
    await startRun(ctx);
    await addCommand(ctx, 1);
    await addCommand(ctx, 2, "failed");
    await addItem(ctx, "reasoning", { text: "", streaming: true, status: "running" });
    const { lines } = lastOf(ctx, "work");
    expect(lines).toHaveLength(1);
    expect(plain(lines[0]!.text)).toContain(label);
    expect(await snapshot(ctx)).not.toContain("bun test cart-");
  },
);

// On the row's own words, not on the count beside them.
step("the user opens that row", async (ctx: TurnWorld) => {
  await clickText(ctx, "Thinking");
});

step(
  "the run's tool calls show below it and close again when it is closed",
  async (ctx: TurnWorld) => {
    const rowOf = (screen: string, text: string) =>
      screen.split("\n").findIndex((row) => row.includes(text));
    const open = await snapshot(ctx);
    const rows = ["Thinking", "bun test cart-1", "bun test cart-2"].map((text) =>
      rowOf(open, text),
    );
    expect(rows[0]).toBeGreaterThanOrEqual(0);
    expect(rows).toEqual([rows[0]!, rows[0]! + 1, rows[0]! + 2]);
    await clickText(ctx, "Thinking");
    const closed = await snapshot(ctx);
    expect(closed).toContain("Thinking");
    expect(closed).not.toContain("bun test cart-");
  },
);

step("all six tool calls are shown", async (ctx: TurnWorld) => {
  expect(callRows(lastOf(ctx, "work"))).toHaveLength(6);
  const screen = await snapshot(ctx);
  for (const shown of [1, 2, 3, 4, 5, 6]) expect(screen).toContain(`bun test cart-${shown}`);
});

// --- how a call ended ------------------------------------------------------------------

step("the agent's tool call is still running", async (ctx: TurnWorld) => {
  await startRun(ctx);
  await addCommand(ctx, 1, "running");
});

step("the agent's tool call failed", async (ctx: TurnWorld) => {
  await startRun(ctx);
  await addCommand(ctx, 1, "failed");
});

step("the agent's tool call was interrupted", async (ctx: TurnWorld) => {
  await startRun(ctx);
  await addCommand(ctx, 1, "interrupted");
});

step("the agent's tool call was declined by the user", async (ctx: TurnWorld) => {
  await startRun(ctx);
  (await turns(ctx)).requests.push({
    id: "request-1",
    kind: "command",
    status: "resolved",
    decision: "decline",
    responseCapability: { type: "live", providerSessionId: "session-1" },
  });
  await addItem(ctx, "approval_request", {
    requestId: "request-1",
    requestKind: "command",
    prompt: "Run rm -rf dist?",
  });
});

step("the call is marked {string}", async (ctx: TurnWorld, status: string) => {
  // icon, label, then the status glyph and word.
  const [, , mark] = lastCall(ctx).text.chunks;
  expect(mark?.text.trim().split(" ").slice(1).join(" ")).toBe(status);
  expect(await snapshot(ctx)).toContain(mark!.text.trim());
});

// --- what kind of work a call was ------------------------------------------------------

const CALLS: Record<string, [type: string, fields: Record<string, unknown>]> = {
  "ran a command": ["command_execution", { input: "bun test", output: "ok" }],
  "changed a file": ["file_change", { fileName: "src/cart.ts" }],
  "searched the files": ["file_search", { pattern: "TODO" }],
  "searched the web": ["web_search", { patterns: ["tax rates"] }],
  "called an MCP tool": ["dynamic_tool", { toolName: "linear.search", input: {} }],
  "asked for approval": [
    "approval_request",
    { requestId: "request-1", requestKind: "command", prompt: "Run rm -rf dist?" },
  ],
};

step(/^the agent's most recent tool call (.+)$/, async (ctx: TurnWorld, call: string) => {
  const fixture = CALLS[call];
  if (!fixture) throw new Error(`unknown tool call: ${call}`);
  await startRun(ctx);
  await addItem(ctx, ...fixture);
});

step("the call is shown with the {string} icon", async (ctx: TurnWorld, icon: string) => {
  const glyphs = Object.values(TOOL_ICONS).filter((entry) => entry.webIcon === icon);
  expect(glyphs.map((entry): string => entry.webIcon)).toEqual([icon]);
  // A request with no call to be answered on is shown under the timeline, not as a row of it.
  if (hostState(ctx, "approvals").panel) {
    expect(await snapshot(ctx)).toContain(`${glyphs[0]!.glyph} Approval required`);
    return;
  }
  const row = lastCall(ctx);
  expect(row.text.chunks[0]!.text).toBe(`${glyphs[0]!.glyph} `);
  expect(await snapshot(ctx)).toContain(plain(row.text).slice(0, 12));
});

// --- what a finished turn's group of calls did ----------------------------------------

export type Call = [type: string, fields: Record<string, unknown>];

const halC2 = (tool: string, input: Record<string, unknown>, output: unknown = {}): Call => [
  "dynamic_tool",
  { toolName: `mcp__hal-c2__${tool}`, input, output: { structuredContent: output } },
];

/** A message HAL-C2's tool sent to `thread`, or the error it answered with. */
const sendMessage = (thread: string, n: number, failed = false): Call =>
  failed
    ? [
        "dynamic_tool",
        {
          toolName: "mcp__hal-c2__hal_c2_thread_send",
          input: { threadId: thread, message: "Check the cart" },
          output: { isError: true, content: [{ type: "text", text: "thread not found" }] },
        },
      ]
    : halC2(
        "hal_c2_thread_send",
        { threadId: thread, message: "Check the cart" },
        {
          threadId: thread,
          messageId: `message-${n}`,
        },
      );

const command = (n: number, fields: Record<string, unknown> = {}): Call => [
  "command_execution",
  { input: `bun test cart-${n}`, output: "ok", exitCode: 0, ...fields },
];
const edit = (fileName: string): Call => ["file_change", { fileName }];
const webSearch: Call = ["web_search", { patterns: ["tax rates"] }];
const fileRead: Call = [
  "file_search",
  { pattern: "src/cart.ts", results: [{ fileName: "src/cart.ts" }] },
];
// A thought with no words, which a lone row labels "Thought" (streaming.feature reads one with words).
const thought: Call = ["reasoning", { text: "" }];
const through = (name: string, kind: string, key = name.toLowerCase()): Call => [
  "dynamic_tool",
  { toolName: "navigate", input: {}, toolSource: { key, name, kind } },
];
const times = <T>(count: number, make: (n: number) => T) =>
  Array.from({ length: count }, (_, index) => make(index + 1));

const GROUPS: Record<string, Call[]> = {
  "one file read": [fileRead],
  "edits to three different files": [edit("src/a.ts"), edit("src/b.ts"), edit("src/c.ts")],
  "two edits to the same file": [edit("src/cart.ts"), edit("src/cart.ts")],
  "one command": [command(1)],
  "two web searches": [webSearch, webSearch],
  "one search of the project's code": [["file_search", { pattern: "TODO" }]],
  "three browser calls": times(3, () => halC2("preview_click", { selector: "#buy" })),
  "two device controls": times(2, () => halC2("device_screenshot", {})),
  "one tool with no more specific kind": [
    ["dynamic_tool", { toolName: "linear.search", input: {} }],
  ],
  "two progress updates": times(2, (n): Call => ["system_notice", { message: `Step ${n}` }]),
  "one thread the agent created": [["thread_created", { threadId: "thread-2" }]],
  "two links of a pull request and one check": [
    ...times(2, (n) => halC2("link_pull_request", { url: `https://github.com/o/r/pull/${n}` })),
    halC2("list_thread_pull_requests", {}),
  ],
  "one pull request unlinked": [
    halC2("unlink_pull_request", { url: "https://github.com/o/r/pull/1" }),
  ],
  "two checks of the linked pull requests": times(2, () => halC2("list_thread_pull_requests", {})),
  "two thoughts and one command": [thought, thought, command(1)],
  "one thought": [thought],
  "three thoughts": [thought, thought, thought],
  'two calls through the "Chrome" integration and one command': [
    through("Chrome", "integration"),
    through("Chrome", "integration"),
    command(1),
  ],
  'calls through the "Chrome" and "Slack" integrations': [
    through("Chrome", "integration"),
    through("Slack", "integration"),
  ],
  'calls through the "Chrome", "Slack" and "Linear" integrations': [
    through("Chrome", "integration"),
    through("Slack", "integration"),
    through("Linear", "integration"),
  ],
  "calls through the built-in browser and computer controls": [
    through("Browser", "browser"),
    through("Computer Use", "computer"),
  ],
  "commands, file changes and four web searches": [
    command(1),
    command(2),
    edit("src/cart.ts"),
    ...times(4, () => webSearch),
  ],
  "two tasks delegated to subagents": times(2, (n) =>
    halC2("delegate_task", { prompt: "Survey the cart" }, { taskId: `task-${n}` }),
  ),
  "the same task cancelled twice": times(2, () => halC2("task_cancel", { taskId: "task-1" })),
  "one thread read and the same thread read again": times(2, () =>
    halC2("hal_c2_thread_read", { threadId: "thread-2" }),
  ),
  "one wait on a thread": [halC2("hal_c2_thread_wait", { threadId: "thread-2" })],
  "one scheduled task created": [
    halC2("schedule_task", { prompt: "Check CI" }, { scheduledTaskId: "schedule-1" }),
  ],
  "one scheduled task run on request": [
    halC2("run_scheduled_task_now", { scheduledTaskId: "schedule-1" }),
  ],
  "a queued message edited and another reordered": [
    halC2("hal_c2_queue_edit", { queuedRunId: "queued-1", message: "Add tax" }),
    halC2("hal_c2_queue_reorder", { queuedRunId: "queued-2", position: 0 }),
  ],
  "a pending question answered": [
    halC2("hal_c2_pending_request_respond", { requestId: "request-1", answer: "yes" }),
  ],
  "one handoff to a worktree": [
    halC2("hal_c2_worktree_handoff", { worktreePath: "/workspace/project-one-tax" }),
  ],
  "one project registered and one cloned": [
    halC2("hal_c2_project_create", { workspaceRoot: "/workspace/shop" }, { projectId: "p2" }),
    halC2("hal_c2_project_clone", { url: "https://github.com/o/r", cwd: "/workspace/r" }),
  ],
  "two attachments sent to one thread": [
    halC2(
      "hal_c2_thread_send_attachments",
      { threadId: "thread-2", attachments: ["a.png", "b.png"] },
      { threadId: "thread-2", messageId: "message-1" },
    ),
  ],
  // Sends that named no thread, refused before they reached one.
  "two attempts to send a message that both failed": times(2, (): Call => [
    "dynamic_tool",
    {
      toolName: "mcp__hal-c2__hal_c2_thread_send",
      input: { message: "Check the cart" },
      output: { isError: true, content: [{ type: "text", text: "threadId is required" }] },
    },
  ]),
  "a command that exited with a failure": [command(1, { status: "failed", exitCode: 1 })],
};

/** A finished turn whose work is `calls`, ending with the agent's reply. */
export async function finishTurn(ctx: TurnWorld, calls: ReadonlyArray<Call>): Promise<void> {
  await startRun(ctx);
  for (const call of calls) await addItem(ctx, ...call);
  await addItem(ctx, "assistant_message", { text: "Done." });
  await settleRun(ctx, "completed", 30);
}

/** The finished turn's group of calls, its summary first. */
const group = (ctx: TurnWorld) => linesOf(lastOf(ctx, "work"));
const summary = (ctx: TurnWorld) => group(ctx)[0]!.slice(2).replace(/ ✗$/, "");
/** Whether the group is one call, which reads as itself instead of a summary. */
const lone = (ctx: TurnWorld) => !/^[▸▾] /.test(group(ctx)[0]!);
/** What the group reads as: its summary, or a lone call's label. */
const groupLine = (ctx: TurnWorld) =>
  lone(ctx) ? lastOf(ctx, "work").lines[0]!.text.chunks[1]!.text : summary(ctx);

step("the agent ran two commands and sent messages to three threads", (ctx: TurnWorld) =>
  finishTurn(ctx, [command(1), command(2), ...times(3, (n) => sendMessage(`thread-${n}`, n))]),
);

step("the agent ran commands, changed files, searched the web and read files", (ctx: TurnWorld) =>
  finishTurn(ctx, [
    ["dynamic_tool", { toolName: "Read", input: { path: "src/cart.ts" } }],
    webSearch,
    command(1),
    command(2),
    edit("src/cart.ts"),
  ]),
);

step("the agent sent three messages and one of them failed", (ctx: TurnWorld) =>
  finishTurn(ctx, [
    sendMessage("thread-2", 1),
    sendMessage("thread-2", 2),
    sendMessage("thread-3", 3, true),
  ]),
);

// A thought, which a summary does not count, keeps a lone call from reading as itself.
step(
  /^the activity group holds (a thought and )?(.+)$/,
  (ctx: TurnWorld, withThought: string | undefined, calls: string) => {
    const fixture = GROUPS[calls];
    if (!fixture) throw new Error(`unknown activity group: ${calls}`);
    return finishTurn(ctx, withThought ? [thought, ...fixture] : fixture);
  },
);

step("the agent's reasoning says {string}", (ctx: TurnWorld, text: string) =>
  finishTurn(ctx, [["reasoning", { text }], command(1), command(2)]),
);

export async function openFold(ctx: TurnWorld) {
  const fold = linesOf(lastOf(ctx, "fold"))[0]!;
  if (fold.startsWith("▸ ")) await clickText(ctx, fold.slice(2));
}

step("the user reads the activity group", async (ctx: TurnWorld) => {
  await openFold(ctx);
  // The group stays closed: one line saying what its calls did, or a lone call's own.
  expect(group(ctx)).toHaveLength(1);
  if (!lone(ctx)) expect(group(ctx)[0]!.startsWith("▸ ")).toBe(true);
});

async function toggleGroup(ctx: TurnWorld) {
  await clickText(ctx, summary(ctx));
}

step("the user opens the activity group", async (ctx: TurnWorld) => {
  await openFold(ctx);
  await toggleGroup(ctx);
});

step(
  "it reads {string}",
  async (
    ctx: TurnWorld & { durationShown?: boolean; readsOnRow?: (text: string) => void },
    text: string,
  ) => {
    // A scenario about one call's row (codex-turns.steps.ts) reads that row, not the group.
    if (ctx.readsOnRow) return ctx.readsOnRow(text);
    if (ctx.durationShown) return readsDuration(ctx, text);
    expect(groupLine(ctx)).toBe(text);
    expect(await snapshot(ctx)).toContain(text);
  },
);

step("it ends with {string}", (ctx: TurnWorld, text: string) => {
  // Mid-sentence the summary lower-cases what it adds.
  expect(summary(ctx).toLowerCase().endsWith(text.toLowerCase())).toBe(true);
});

step("the summary names commands and file changes", (ctx: TurnWorld) => {
  expect(summary(ctx)).toStartWith("Ran 2 commands, changed 1 file, and ");
});

step("it counts the rest instead of naming them", (ctx: TurnWorld) => {
  expect(summary(ctx)).toBe("Ran 2 commands, changed 1 file, and performed 2 other actions");
});

step("the summary counts two messages sent", async (ctx: TurnWorld) => {
  expect(summary(ctx)).toBe("Sent 2 messages to 1 thread");
  expect(group(ctx)[0]!.endsWith(" ✗")).toBe(true);
});

step("the group is marked as having a failure", async (ctx: TurnWorld) => {
  // A lone call is marked on its own row.
  if (lone(ctx)) {
    expect(plain(lastCall(ctx).text)).toContain("✗ Failed");
    return;
  }
  const head = lastOf(ctx, "work").lines[0]!.text.chunks;
  expect(head.at(-1)!.text).toBe(" ✗");
  expect(await snapshot(ctx)).toContain(`${summary(ctx)} ✗`);
});

step("the reasoning is not marked as failed", async (ctx: TurnWorld) => {
  await toggleGroup(ctx);
  const text = "the last command exited with exit code 1";
  const drawn = (await snapshot(ctx)).split("\n").filter((line) => line.includes(text));
  expect(drawn).toHaveLength(1);
  expect(callRow(ctx, text)).not.toMatch(/✗|Failed/);
  expect(drawn[0]).not.toMatch(/✗|Failed/);
  await toggleGroup(ctx);
});

step("the group is not marked as having a failure", async (ctx: TurnWorld) => {
  expect(group(ctx)).toEqual(["▸ Ran 2 commands"]);
  expect(await snapshot(ctx)).not.toMatch(/✗|Failed/);
});

/** The opened group's row for the call labelled `label`. */
function callRow(ctx: TurnWorld, label: string): string {
  const row = group(ctx).find((line) => line.includes(label));
  if (!row) throw new Error(`the group shows no call "${label}": ${group(ctx).join(" | ")}`);
  return row;
}

step("the provider reported a HAL-C2 tool call as completed", async (ctx: TurnWorld) => {
  await startRun(ctx);
  await addItem(ctx, ...halC2("hal_c2_thread_read", { threadId: "thread-2" }));
});

step("the tool's answer says it is an error", async (ctx: TurnWorld) => {
  const { items } = await turns(ctx);
  const call = items.at(-1)!;
  call.output = { isError: true, content: [{ type: "text", text: "thread not found" }] };
  await addItem(ctx, "assistant_message", { text: "Done." });
  await settleRun(ctx, "completed", 30);
});

step("the call is shown as failed", (ctx: TurnWorld) => {
  // The call is alone in its group, which reads as the call.
  expect(callRow(ctx, "Read a HAL-C2 thread")).toContain("✗ Failed");
});

step("the provider reported a command as completed", async (ctx: TurnWorld) => {
  await startRun(ctx);
  await addItem(ctx, "command_execution", { input: "cat src/x.ts", status: "completed" });
});

step("the provider reported a command as completed with exit code 0", async (ctx: TurnWorld) => {
  await startRun(ctx);
  await addItem(ctx, "command_execution", {
    input: "cat src/x.ts",
    status: "completed",
    exitCode: 0,
  });
});

step("the command's output says {string}", async (ctx: TurnWorld, output: string) => {
  const { items } = await turns(ctx);
  const call = items.at(-1)!;
  call.output = output;
  // The MC reads the output when the command finishes (turn_writer.ex), as legacy
  // toolOutputIndicatesFailure did: an exit code of 0 is not a failure, reported
  // (upstream #23351) or merely mentioned in the output.
  if (call.exitCode !== 0 && !/exit code 0\b/.test(output)) call.outputIndicatesFailure = true;
  await addItem(ctx, "assistant_message", { text: "Done." });
  await settleRun(ctx, "completed", 30);
});

// A regex, not {string}: a command can itself hold quoted text (`rg "ENOENT"`).
step(/^the command's command says "(.*)"$/, async (ctx: TurnWorld, raw: string) => {
  const command = raw.replaceAll('\\"', '"');
  const { items } = await turns(ctx);
  const call = items.at(-1)!;
  // The MC scans the output for failure text, never the command itself, so a
  // command that merely mentions a failure keeps its reported exit code.
  call.input = command;
  await addItem(ctx, "assistant_message", { text: "Done." });
  await settleRun(ctx, "completed", 30);
});

step(/^the command is shown as (failed|succeeded)$/, async (ctx: TurnWorld, how: string) => {
  // The command is alone in its group, which reads as the command.
  const row = plain(lastCall(ctx).text);
  expect(row).toContain(how === "failed" ? "✗ Failed" : "✓");
  expect(row.includes("✗")).toBe(how === "failed");
});

// --- a call to one of HAL-C2's own tools ------------------------------------------------

step("the agent called HAL-C2's {string} tool", async (ctx: TurnWorld, tool: string) => {
  await startRun(ctx);
  await addItem(ctx, "dynamic_tool", { toolName: `mcp__hal-c2__${tool}`, input: {} });
});

step(
  "the agent called HAL-C2's thread-reading tool and the provider named it {string}",
  async (ctx: TurnWorld, name: string) => {
    await startRun(ctx);
    await addItem(ctx, "dynamic_tool", { toolName: name, input: { threadId: "thread-2" } });
  },
);

step("the agent called a tool named {string}", async (ctx: TurnWorld, name: string) => {
  await startRun(ctx);
  await addItem(ctx, "dynamic_tool", { toolName: name, input: {} });
});

step("the call reads {string}", async (ctx: TurnWorld, label: string) => {
  // icon, then the label.
  expect(lastCall(ctx).text.chunks[1]!.text).toBe(label);
  expect(await snapshot(ctx)).toContain(label);
});

step("the call is shown as an ordinary tool call", (ctx: TurnWorld) => {
  const [icon, label] = lastCall(ctx).text.chunks;
  expect(icon!.text).toBe(`${TOOL_ICONS.mcp.glyph} `);
  expect(label!.text).toBe("mcp__other-server__hal_c2_thread_read");
});

step("it does not carry HAL-C2's name for the tool", async (ctx: TurnWorld) => {
  expect(plain(lastCall(ctx).text)).not.toContain("Read a HAL-C2 thread");
  expect(await snapshot(ctx)).not.toContain("Read a HAL-C2 thread");
});

// --- opening a group --------------------------------------------------------------------

step("a collapsed group of tool calls", async (ctx: TurnWorld) => {
  await finishTurn(ctx, [
    command(1, { input: "bun test cart", exitCode: 0 }),
    command(2, { input: "bun lint", status: "failed", exitCode: 2 }),
    sendMessage("thread-2", 1),
  ]);
  await openFold(ctx);
  expect(group(ctx)).toEqual(["▸ Ran 2 commands and sent 1 message to 1 thread ✗"]);
});

step("the user opens the group", toggleGroup);
step("the user closes the group", toggleGroup);

step(
  "each call shows its command or input, its status and its exit code",
  async (ctx: TurnWorld) => {
    expect(group(ctx)[0]!.startsWith("▾ ")).toBe(true);
    expect(callRow(ctx, "bun test cart")).toContain("✓");
    expect(callRow(ctx, "bun test cart")).toContain("exit 0");
    expect(callRow(ctx, "bun lint")).toContain("✗ Failed");
    expect(callRow(ctx, "bun lint")).toContain("exit 2");
    expect(callRow(ctx, "Send to a HAL-C2 thread")).toContain('"threadId":"thread-2"');
    const screen = await snapshot(ctx);
    for (const shown of ["bun test cart", "bun lint", "exit 2"]) expect(screen).toContain(shown);
  },
);

step("the calls collapse back into the summary", async (ctx: TurnWorld) => {
  expect(group(ctx)).toEqual(["▸ Ran 2 commands and sent 1 message to 1 thread ✗"]);
  expect(await snapshot(ctx)).not.toContain("bun lint");
});

step(
  "the agent ran {string} through a shell and changed a file in the workspace",
  (ctx: TurnWorld, script: string) =>
    finishTurn(ctx, [
      command(1, { input: `bash -lc '${script}'` }),
      edit(`${project.workspaceRoot}/src/cart.ts`),
    ]),
);

step(
  "the command is labelled {string} and the file change {string}",
  async (ctx: TurnWorld, script: string, file: string) => {
    // The summary, then each call: icon, label, status.
    const [command, change] = lastOf(ctx, "work")
      .lines.slice(1)
      .map((line) => line.text.chunks[1]!.text);
    expect([command, change]).toEqual([script, file]);
    const screen = await snapshot(ctx);
    expect(screen).toContain(script);
    expect(screen).not.toContain("bash -lc");
    expect(screen).not.toContain(project.workspaceRoot);
  },
);

// --- a command's progress inside a message ----------------------------------------------

step("the agent is writing a message", async (ctx: TurnWorld) => {
  await startRun(ctx);
  await addItem(ctx, "assistant_message", {
    id: "answer",
    status: "running",
    streaming: true,
    text: "| Item | Price |\n| --- | --- |\n",
  });
});

step(
  "a command it started in the background reports progress in the middle of the message",
  async (ctx: TurnWorld) => {
    await addItem(ctx, "command_execution", {
      status: "running",
      input: "bun run watch",
      output: "[watch] rebuilt in 40ms\n",
    });
    // The provider keeps writing the same message after the progress (the MC keys
    // it by the provider's message, not by what came last).
    await setItem(ctx, "answer", {
      text: "| Item | Price |\n| --- | --- |\n| Apple | 1.20 |\n",
    });
  },
);

const assistantMessages = (ctx: TurnWorld) =>
  itemsOf(ctx, "message").filter((item) => item.key !== `message:${currentRun(ctx)}`);

step("the message stays one message", async (ctx: TurnWorld) => {
  expect(assistantMessages(ctx).map((item) => item.key)).toEqual(["answer"]);
});

step("the text the agent writes after the progress is part of it", async (ctx: TurnWorld) => {
  const shown = linesOf(messageItem(ctx, "answer")).join("\n");
  expect(shown).toContain("Item");
  expect(shown).toContain("Apple");
  expect(await snapshot(ctx)).toContain("Apple");
});

// --- an ACP agent's read, search and fetch ----------------------------------------------

// What the MC projects for each ACP tool kind (acp/thread_runtime.ex tool_kind,
// asserted by apps/server-ex/test/steps/timeline/tool_calls_steps.exs).
const ACP_PROJECTED: Record<string, [type: string, fields: Record<string, unknown>]> = {
  read: ["file_search", { pattern: "src/app.ts", results: [{ fileName: "src/app.ts" }] }],
  search: ["file_search", { pattern: "TODO" }],
  fetch: ["web_search", { patterns: ["https://example.com/docs"] }],
};

step("an ACP agent's tool call is of kind {string}", async (ctx: TurnWorld, kind: string) => {
  const projected = ACP_PROJECTED[kind];
  if (!projected) throw new Error(`unknown ACP tool kind: ${kind}`);
  await startRun(ctx);
  await addItem(ctx, ...projected);
});

// The fixture above is the projected call; the client has it once it is streamed.
step("the MC projects the call", async (ctx: TurnWorld) => {
  expect(itemsOf(ctx, "work")).toHaveLength(1);
});

const ACP_SHOWN: Record<string, { icon: string; label: string; what: string }> = {
  "a file read": { icon: TOOL_ICONS.fileRead.glyph, label: "Read file", what: "src/app.ts" },
  "a file search": { icon: TOOL_ICONS.fileSearch.glyph, label: "Searched files", what: "TODO" },
  "a web search": {
    icon: TOOL_ICONS.webSearch.glyph,
    label: "Searched the web",
    what: "https://example.com/docs",
  },
};

step(
  /^the timeline shows it as (a file read|a file search|a web search)$/,
  async (ctx: TurnWorld, kind: string) => {
    const { icon, label, what } = ACP_SHOWN[kind]!;
    const row = `${icon} ${label} ✓  ${what}`;
    expect(plain(lastCall(ctx).text)).toBe(row);
    expect(await snapshot(ctx)).toContain(row);
  },
);

// --- files a turn changed ----------------------------------------------------------------

/** A unified diff touching each path. */
const unifiedDiff = (paths: ReadonlyArray<string>): string =>
  paths
    .map((path) =>
      [
        `diff --git a/${path} b/${path}`,
        "index 1111111..2222222 100644",
        `--- a/${path}`,
        `+++ b/${path}`,
        "@@ -1,2 +1,2 @@",
        " keep",
        "-old line",
        "+new line",
      ].join("\n"),
    )
    .join("\n");

async function changeFiles(ctx: ToolWorld, paths: string[]) {
  await startRun(ctx);
  for (const path of paths) await addItem(ctx, "file_change", { fileName: path });
  await addItem(ctx, "assistant_message", { text: "Both files are updated." });
  ctx.changedFiles = paths;
}

async function completeWithCheckpoint(ctx: ToolWorld) {
  const files = ctx.changedFiles!.map((path, index) => ({
    path,
    kind: "modified",
    additions: 10 * (index + 1),
    deletions: index + 1,
  }));
  await addItem(ctx, "checkpoint", { checkpointId: "checkpoint", scopeId: "scope-1", files });
  await settleRun(ctx, "completed", 60);
}

step(
  "the agent changed {string} and {string} in one turn",
  async (ctx: ToolWorld, first: string, second: string) => {
    await changeFiles(ctx, [first, second]);
  },
);

step(
  "the turn completes",
  (ctx: ToolWorld & { endsOpenCalls?: (ends: string) => Promise<void> }) =>
    // A scenario that left a call open (codex-turns.steps.ts) settles it with the turn.
    ctx.endsOpenCalls ? ctx.endsOpenCalls("completes") : completeWithCheckpoint(ctx),
);

step("the reply lists both files with their added and removed lines", async (ctx: ToolWorld) => {
  const shown = itemsOf(ctx, "message").at(-1)!;
  const files = lastOf(ctx, "files");
  // The list belongs to the reply: it is the row right under it.
  const all = hostState(ctx, "timeline").items as ShownItem[];
  expect(all.indexOf(files)).toBe(all.indexOf(shown) + 1);
  expect(files.key).toBe(`files:${shown.key}`);
  const lines = linesOf(files);
  expect(lines[0]).toContain("changed files (2)  +30 -3");
  const screen = await snapshot(ctx);
  ctx.changedFiles!.forEach((path, index) => {
    const name = path.split("/").pop()!;
    const row = lines.find((line) => line.includes(`◦ ${name}`));
    expect(row).toBe(`    ◦ ${name}  +${10 * (index + 1)} -${index + 1}`);
    expect(screen).toContain(row!.trim());
  });
});

// An earlier turn changed another file, so "only that turn" can be told apart.
async function twoTurns(ctx: ToolWorld, paths: string[]) {
  ctx.respond ??= {};
  await changeFiles(ctx, ["src/tax.ts"]);
  await completeWithCheckpoint(ctx);
  await changeFiles(ctx, paths);
  await completeWithCheckpoint(ctx);
  ctx.respond.getTurnDiff = async (_thread, turnCount) =>
    unifiedDiff(turnCount === 2 ? paths : ["src/tax.ts"]);
  ctx.respond.getFullThreadDiff = async () => unifiedDiff(["src/tax.ts", ...paths]);
}

step("a turn changed two files", (ctx: ToolWorld) =>
  twoTurns(ctx, ["src/cart.ts", "src/checkout.ts"]),
);

step("a turn changed {string} and {string}", (ctx: ToolWorld, first: string, second: string) =>
  twoTurns(ctx, [first, second]),
);

step("the user opens that turn's changes", async (ctx: ToolWorld) => {
  await clickText(ctx, "changed files (2)");
  await settle();
});

step("the diff shows only what that turn changed, split per file", async (ctx: ToolWorld) => {
  expect(recorded(ctx, "getTurnDiff")).toEqual([["t1", 2]]);
  expect(recorded(ctx, "getFullThreadDiff")).toEqual([]);
  const diff = hostState(ctx, "diff");
  expect(diff).toMatchObject({ open: true, scopeLabel: "turn 2", focusPath: null });
  expect(diff.files.map((file: { path: string }) => file.path)).toEqual(ctx.changedFiles);
  const screen = await snapshot(ctx);
  expect(screen).toContain("diff · turn 2");
  for (const path of ctx.changedFiles!) {
    expect(findObject(ctx, `diffBody-${path}`).get("visible")).toBe(true);
    expect(screen).toContain(path);
  }
  expect(screen).not.toContain("src/tax.ts");
});

step(
  "the user opens {string} from the list of changed files",
  async (ctx: ToolWorld, path: string) => {
    await clickText(ctx, `◦ ${path.split("/").pop()}`);
    await settle();
  },
);

step("the diff shows only {string}", async (ctx: ToolWorld, path: string) => {
  expect(recorded(ctx, "getTurnDiff")).toEqual([["t1", 2]]);
  const diff = hostState(ctx, "diff");
  expect(diff).toMatchObject({ open: true, scopeLabel: "turn 2", focusPath: path });
  expect(diff.files.map((file: { path: string }) => file.path)).toEqual([path]);
  const screen = await snapshot(ctx);
  expect(screen).toContain(path);
  for (const other of ctx.changedFiles!.filter((entry) => entry !== path)) {
    expect(screen).not.toContain(other);
  }
});

// The MC lists only the first files of a turn that changed very many, with the totals of all.
step(
  "a turn changed {int} files and the client was sent {int} of them",
  async (ctx: ToolWorld, changed: number, sent: number) => {
    await startRun(ctx);
    await addItem(ctx, "assistant_message", { text: "Vendored." });
    const files = Array.from({ length: sent }, (_, n) => ({
      path: `${n % 2 === 0 ? "lib" : "src"}/f${n}.ts`,
      kind: "modified",
      additions: 2,
      deletions: 1,
    }));
    await addItem(ctx, "checkpoint", {
      checkpointId: "checkpoint",
      scopeId: "scope-1",
      files,
      filesTotal: { count: changed, additions: 2 * changed, deletions: changed },
    });
    await settleRun(ctx, "completed", 60);
  },
);

step(
  "the changed files' heading counts all {int} files and their lines",
  (ctx: ToolWorld, count: number) => {
    expect(linesOf(lastOf(ctx, "files"))[0]).toContain(
      `changed files (${count})  +${2 * count} -${count}`,
    );
  },
);

step("the list ends with {string}", async (ctx: ToolWorld, last: string) => {
  expect(linesOf(lastOf(ctx, "files")).at(-1)!.trim()).toBe(last);
  expect(await snapshot(ctx)).toContain(last);
});

// --- a command's output --------------------------------------------------------------------

export interface CommandWorld extends TurnWorld {
  /** What the MC would answer `orchestration.getCommandOutput` with. */
  printed?: string;
  /** The coloured text the scenario last looked at. */
  after?: CapturedSpan;
}

/** The MC's answer to a command's output is whatever the scenario says it has printed. */
function servesOutput(ctx: CommandWorld, running: boolean) {
  ctx.fake!.override("getCommandOutput", async () => ({ output: ctx.printed ?? "", running }));
}

step("the agent's command is still running and printing", async (ctx: CommandWorld) => {
  await startRun(ctx);
  ctx.printed = "compiling\nlinking\n";
  servesOutput(ctx, true);
  await addCommand(ctx, 1, "running");
  await setItem(ctx, "call-1", { outputSize: ctx.printed.length });
});

step("the agent ran a command that finished", async (ctx: CommandWorld) => {
  await startRun(ctx);
  ctx.printed = "3 passed\n";
  servesOutput(ctx, false);
  await addCommand(ctx, 1);
});

step("the user opens the command's details", async (ctx: CommandWorld) => {
  await clickText(ctx, "bun test cart-1");
});

step("the MC cannot supply its output", async (ctx: CommandWorld) => {
  ctx.fake!.override("getCommandOutput", async () => {
    throw new Error("the MC is unreachable");
  });
});

step("the details read {string} rather than loading", async (ctx: CommandWorld, text: string) => {
  await settle();
  const screen = await snapshot(ctx);
  expect(screen).toContain(text);
  expect(screen).not.toContain("Loading output");
});

step("the user has opened the command's details", async (ctx: CommandWorld) => {
  await clickText(ctx, "bun test cart-1");
});

step(
  "the output is fetched again and the second reply arrives before the first",
  async (ctx: CommandWorld) => {
    let answerFirst!: (reply: { output: string; running: boolean }) => void;
    let calls = 0;
    ctx.fake!.override("getCommandOutput", () => {
      calls += 1;
      if (calls > 1) return Promise.resolve({ output: "newer\n", running: true });
      return new Promise((resolve) => {
        answerFirst = resolve;
      });
    });
    // Two fetches, a throttle window apart: the first is held back, the second answers at once.
    await Bun.sleep(150);
    await setItem(ctx, "call-1", { outputSize: 100 });
    await Bun.sleep(150);
    await setItem(ctx, "call-1", { outputSize: 200 });
    await settle();
    answerFirst({ output: "stale\n", running: true });
    await settle();
  },
);

step("the details show the second reply's output", async (ctx: CommandWorld) => {
  const screen = await snapshot(ctx);
  expect(screen).toContain("newer");
  expect(screen).not.toContain("stale");
});

step("the output printed so far is shown", async (ctx: CommandWorld) => {
  const screen = await snapshot(ctx);
  expect(screen).toContain("compiling");
  expect(screen).toContain("linking");
});

step("new output is added as it is printed, at most every 100 ms", async (ctx: CommandWorld) => {
  const before = recorded(ctx, "getCommandOutput").length;
  // Five bursts of output inside one window are one fetch, not five.
  for (const word of ["a", "b", "c", "d", "e"]) {
    ctx.printed = `${ctx.printed ?? ""}${word}\n`;
    await setItem(ctx, "call-1", { outputSize: ctx.printed.length });
  }
  expect(recorded(ctx, "getCommandOutput").length - before).toBeLessThanOrEqual(2);
  // The window is the one thing here that is time itself.
  await Bun.sleep(150);
  await settle();
  const screen = await snapshot(ctx);
  for (const word of ["a", "b", "c", "d", "e"]) expect(screen).toContain(`    ${word}`);
});

step(
  "once the command ends the output is replaced by the output the thread kept",
  async (ctx: CommandWorld) => {
    ctx.printed = "the kept output\n";
    servesOutput(ctx, false);
    await setItem(ctx, "call-1", { status: "completed", output: "", exitCode: 0 });
    await Bun.sleep(150);
    await settle();
    const screen = await snapshot(ctx);
    expect(screen).toContain("the kept output");
    expect(screen).not.toContain("compiling");
  },
);

step("the command's final output is shown", async (ctx: CommandWorld) => {
  expect(recorded(ctx, "getCommandOutput").map(([, item]) => item)).toEqual(["call-1"]);
  expect(await snapshot(ctx)).toContain("3 passed");
});

step("the user expands a tool call", async (ctx: CommandWorld) => {
  await startRun(ctx);
  ctx.printed = "3 passed\n";
  servesOutput(ctx, false);
  await addCommand(ctx, 1);
  await clickText(ctx, "bun test cart-1");
  await settle();
});

step(
  "the full call shows first and its result below it, muted, without cards or labels",
  async (ctx: CommandWorld) => {
    const [call, result, ...rest] = lastOf(ctx, "work").lines;
    expect(plain(call!.text)).toContain("bun test cart-1");
    // The result is its text alone: no label, no box, set apart by being dim.
    expect(plain(result!.text).trim()).toBe("3 passed");
    expect(rest).toHaveLength(0);
    const colour = (text: NonNullable<typeof call>["text"], at: number) => text.chunks[at]!.fg;
    expect(colour(result!.text, 0)).not.toEqual(colour(call!.text, 1));
  },
);

// --- what a call returned, asked for once it opens ------------------------------------------

/** The most of one output the MC answers with (`HalC2.Orchestration.CommandTail`, `ToolResult`). */
const OUTPUT_LIMIT = 256 * 1024;

export interface ReturnsWorld extends CommandWorld {
  /** What the MC keeps for each call, by its item. */
  returned?: Record<string, string>;
}

export function servesReturned(ctx: ReturnsWorld, returned: Record<string, string>) {
  ctx.returned = { ...ctx.returned, ...returned };
  ctx.fake!.override("getCommandOutput", async (_thread, item) => ({
    output: ctx.returned![item]!.slice(-OUTPUT_LIMIT),
    running: false,
  }));
}

/** The rows under the newest call's own, `label`, without their indent; none while it is closed. */
export function returnedRows(ctx: TurnWorld, label: string): string[] {
  const rows = linesOf(lastOf(ctx, "work"));
  const call = rows.findLastIndex((row) => row.includes(label));
  expect(call).toBeGreaterThanOrEqual(0);
  return rows.slice(call + 1).map((row) => row.replace(/^ {4}/, ""));
}

/** What a click on the newest call's row does. */
export const callAction = (ctx: TurnWorld, label: string) =>
  lastOf(ctx, "work").lines.findLast((row) => plain(row.text).includes(label))!.action;

step("a finished command whose output was not sent with the thread", async (ctx: ReturnsWorld) => {
  await startRun(ctx);
  // More than the MC answers with: what is left of it is its end.
  const lines = Array.from({ length: 30_000 }, (_, n) => `test ${n + 1} passed`);
  servesReturned(ctx, { "call-1": `${lines.join("\n")}\n` });
  expect(ctx.returned!["call-1"]!.length).toBeGreaterThan(OUTPUT_LIMIT);
  await addCommand(ctx, 1);
});

step("the user expands the call", async (ctx: ReturnsWorld) => {
  expect(recorded(ctx, "getCommandOutput")).toHaveLength(0);
  await clickText(ctx, "bun test cart-1");
  await settle();
});

step(
  "the MC supplies its stored output, limited to {int} KiB per value",
  async (ctx: ReturnsWorld, limit: number) => {
    expect(limit * 1024).toBe(OUTPUT_LIMIT);
    expect(recorded(ctx, "getCommandOutput")).toEqual([[ctx.thread!.id, "call-1"]]);
    const [earlier, ...rows] = returnedRows(ctx, "bun test cart-1");
    expect(earlier).toMatch(/^… \d+ earlier lines$/);
    expect(rows.at(-1)).toBe("test 30000 passed");
    expect(await snapshot(ctx)).toContain("test 30000 passed");
    // A tool's result, here one JSON value, is asked for the same way.
    servesReturned(ctx, { search: '{"issues":["cart tax"]}' });
    await addItem(ctx, "dynamic_tool", { id: "search", toolName: "tracker.search", input: {} });
    expect(returnedRows(ctx, "tracker.search")).toEqual([]);
    await clickText(ctx, "tracker.search");
    await settle();
    expect(recorded(ctx, "getCommandOutput").at(-1)).toEqual([ctx.thread!.id, "search"]);
    expect(returnedRows(ctx, "tracker.search")).toEqual(['{"issues":["cart tax"]}']);
    expect(await snapshot(ctx)).toContain('{"issues":["cart tax"]}');
  },
);

step("a call with nothing more to show does not expand", async (ctx: ReturnsWorld) => {
  // One the MC keeps nothing for, which only its answer can say.
  servesReturned(ctx, { ping: "" });
  await addItem(ctx, "dynamic_tool", { id: "ping", toolName: "tracker.ping", input: {} });
  // The first click asks the MC, and the second finds a row there is nothing to open.
  for (const _ of [1, 2]) {
    await clickText(ctx, "tracker.ping");
    await settle();
    expect(returnedRows(ctx, "tracker.ping")).toEqual([]);
  }
  expect(callAction(ctx, "tracker.ping")).toBeNull();
  // One whose kind returns nothing beyond its row.
  await addItem(ctx, "web_search", { patterns: ["tax rates"] });
  const asked = recorded(ctx, "getCommandOutput").length;
  await clickText(ctx, "tax rates");
  await settle();
  expect(callAction(ctx, "tax rates")).toBeNull();
  expect(returnedRows(ctx, "tax rates")).toEqual([]);
  expect(recorded(ctx, "getCommandOutput")).toHaveLength(asked);
});

// --- images a tool returned -----------------------------------------------------------------

export const imageLink = (id: string) => `https://mc.example/attachments/${id}`;

/**
 * A call as the MC sends one that returned an image: the image is an attachment of the thread,
 * the text is kept behind, and no image data is on the item (test/steps/timeline/tool_calls_steps.exs).
 */
async function addImageCall(
  ctx: ReturnsWorld,
  id: string,
  toolName: string,
  text: string,
  fields: Record<string, unknown> = {},
) {
  servesReturned(ctx, { [id]: text });
  await addItem(ctx, "dynamic_tool", {
    id,
    toolName,
    input: {},
    ...fields,
    attachments: [
      {
        type: "image",
        id: "att-tool-image",
        name: "tool-image-1",
        mimeType: "image/png",
        sizeBytes: 70,
      },
    ],
  });
}

export async function openImageThread(ctx: ReturnsWorld, fields: Record<string, unknown> = {}) {
  await openThread(ctx, undefined, {
    getAttachmentUrl: async (id) => imageLink(id),
  });
  await turns(ctx);
  await setThread(ctx, fields);
  await startRun(ctx);
}

const RETURNED_TEXT = "The page.";

step(
  /^(?:an agent, over MCP|OpenCode) called a tool that returned text and an image$/,
  async (ctx: ReturnsWorld) => {
    await openImageThread(ctx);
    await addImageCall(ctx, "capture", "browser.capture", RETURNED_TEXT);
  },
);

step(
  /^a subagent of (Codex|Claude) called a tool that returned text and an image$/,
  async (ctx: ReturnsWorld, agent: string) => {
    // The subagent's calls are on its own thread, which its row on the parent opens.
    await openImageThread(ctx, {
      providerInstanceId: agent === "Codex" ? "codex" : "claudeAgent",
      lineage: {
        rootThreadId: "parent",
        parentThreadId: "parent",
        relationshipToParent: "subagent",
      },
    });
    await addImageCall(ctx, "capture", "browser.capture", RETURNED_TEXT);
  },
);

step("a thread whose Codex tool call kept its image in its output", async (ctx: ReturnsWorld) => {
  // The MC lists such an image as an attachment of the call when it sends the thread.
  await openImageThread(ctx);
  await addImageCall(ctx, "capture", "browser.capture", RETURNED_TEXT);
});

step("the user inspects the call", async (ctx: ReturnsWorld) => {
  await clickText(ctx, "browser.capture");
  await settle();
});

step("the image is shown beside the tool's text", async (ctx: ReturnsWorld) => {
  const [text, image, ...rest] = returnedRows(ctx, "browser.capture");
  expect(text).toBe(RETURNED_TEXT);
  expect(image).toStartWith("▣ tool-image-1");
  expect(rest).toHaveLength(0);
  expect(lastOf(ctx, "work").lines.at(-1)).toMatchObject({
    action: "link.open",
    payload: { url: imageLink("att-tool-image") },
  });
  const screen = await snapshot(ctx);
  expect(screen).toContain(RETURNED_TEXT);
  expect(screen).toContain("▣ tool-image-1");
});

step(
  "Claude read {string} in the thread's workspace and got back only the image",
  async (ctx: ReturnsWorld, path: string) => {
    await openImageThread(ctx);
    await addImageCall(ctx, "read", "Read", "", { input: { file_path: path } });
  },
);

step("the user opens the call's details", async (ctx: ReturnsWorld) => {
  await clickText(ctx, "Read");
  await settle();
});

step(
  "the details show neither {string} nor {string}",
  async (ctx: ReturnsWorld, ...placeholders: string[]) => {
    // The image is all that is under what the call was given.
    const [given, image, ...rest] = returnedRows(ctx, "Read");
    expect(given).toBe('{"file_path":"assets/logo.png"}');
    expect(image).toStartWith("▣ ");
    expect(rest).toHaveLength(0);
    const screen = await snapshot(ctx);
    for (const placeholder of placeholders) expect(screen).not.toContain(placeholder);
  },
);

step(
  "an agent took a device screenshot or a preview snapshot with an image",
  async (ctx: ReturnsWorld) => {
    await openImageThread(ctx);
    await addImageCall(ctx, "shot", "mcp__hal-c2__device_screenshot", "Took it.");
  },
);

step("the user expands its tool row", async (ctx: ReturnsWorld) => {
  await clickText(ctx, "Take a screenshot of the device");
  await settle();
});

step(
  "the image is shown, also when the output is larger than the {int} KiB the expanded read allows",
  async (ctx: ReturnsWorld, limit: number) => {
    const isImage = expect.stringMatching(/^▣ tool-image-1/);
    expect(returnedRows(ctx, "Take a screenshot of the device")).toEqual(["Took it.", isImage]);
    // The image is the call's, not part of the text the limit is on.
    const page = "The page's text. ".repeat((limit * 1024) / 16);
    expect(page.length).toBeGreaterThan(OUTPUT_LIMIT);
    await addImageCall(ctx, "page", "mcp__hal-c2__preview_snapshot", page);
    await clickText(ctx, "Snapshot the preview page");
    await settle();
    expect(returnedRows(ctx, "Snapshot the preview page").at(-1)).toEqual(isImage);
    expect(await snapshot(ctx)).toContain("▣ tool-image-1");
  },
);

step("no base64 text is shown", async (ctx: ReturnsWorld) => {
  // Its text is the MC's, which leaves the image's data out: none is asked for or drawn.
  expect(timelineText(ctx).join("\n")).not.toMatch(/base64|iVBOR/);
  expect(await snapshot(ctx)).not.toMatch(/base64|iVBOR/);
});

// --- colours and control codes in a command's output ---------------------------------------
// The MC draws the output's screen and leaves only colours in it. Where a scenario names a raw
// code the answer holds it as it was printed: the client draws none of it either.

/** The agent ran a command that printed `output`, as call `n`. */
export async function ranPrinting(ctx: CommandWorld, output: string, n = 1) {
  if (n === 1) await startRun(ctx);
  ctx.printed = output;
  servesOutput(ctx, false);
  await addCommand(ctx, n);
}

/** The part of the screen drawn as `text`, in one style. */
export async function drawnSpan(ctx: CommandWorld, text: string): Promise<CapturedSpan> {
  const screen = await snapshot(ctx);
  const spans = ctx.app!.setup.captureSpans().lines.flatMap((line) => line.spans);
  const span = spans.find((candidate) => candidate.text.trim() === text);
  if (!span) throw new Error(`no part of the screen is "${text}" alone:\n${screen}`);
  return span;
}

const marksOf = (span: CapturedSpan) => ({
  bold: (span.attributes & TextAttributes.BOLD) !== 0,
  italic: (span.attributes & TextAttributes.ITALIC) !== 0,
  underline: (span.attributes & TextAttributes.UNDERLINE) !== 0,
});

const RED = 1;
const GREEN = 2;
const YELLOW = 3;

step(
  "the agent's command draws a progress bar that redraws its line",
  async (ctx: CommandWorld) => {
    // What the MC answers for a bar that redrew itself twice, then codes it would not send.
    await ranPrinting(
      ctx,
      "\x1b[0;33mlayer a\x1b[0m\n\x1b[0;32m[===>] 3/3\x1b[0m\n\x1b]0;stolen title\x07\x1b]52;c;c3RvbGVu\x07\x1b[2J\x1b[?1049hdone\x07\n",
    );
  },
);

step("the progress bar is shown once, at its latest state", async (ctx: CommandWorld) => {
  expect(outputRows(ctx)).toEqual(["layer a", "[===>] 3/3", "done"]);
  expect((await snapshot(ctx)).split("[===>] 3/3")).toHaveLength(2);
});

step("the output's colours are shown", async (ctx: CommandWorld) => {
  expect((await drawnSpan(ctx, "layer a")).fg.slot).toBe(YELLOW);
  expect((await drawnSpan(ctx, "[===>] 3/3")).fg.slot).toBe(GREEN);
});

step("other terminal control codes are not shown", async (ctx: CommandWorld) => {
  const screen = await snapshot(ctx);
  expect(hasControls(screen)).toBe(false);
  for (const left of ["stolen", "c3RvbGVu", "1049", "[2J", "[0"])
    expect(screen).not.toContain(left);
});

step("the agent's command prints dark text on a dark background", async (ctx: CommandWorld) => {
  await ranPrinting(
    ctx,
    "\x1b[0;38;2;20;20;60;48;2;0;0;0mmidnight\x1b[0m\n\x1b[0;30;44mink\x1b[0m\n",
  );
});

step("that text is drawn in a colour readable on its background", async (ctx: CommandWorld) => {
  const light = (channel: number) =>
    channel <= 0.04045 ? channel / 12.92 : ((channel + 0.055) / 1.055) ** 2.4;
  const luminance = ({ r, g, b }: RGBA) =>
    0.2126 * light(r) + 0.7152 * light(g) + 0.0722 * light(b);
  for (const [text, background] of [
    ["midnight", [0, 0, 0]],
    ["ink", [0, 0, 128]],
  ] as const) {
    const { fg, bg } = await drawnSpan(ctx, text);
    // The background is the one printed; the text moved, to WCAG's ratio for text.
    expect(bg.toInts().slice(0, 3)).toEqual([...background]);
    expect((luminance(fg) + 0.05) / (luminance(bg) + 0.05)).toBeGreaterThanOrEqual(4.4);
  }
});

const UNDERLINES: Record<string, string> = {
  "a curly underline": "\x1b[4:3m",
  "underline off, in its colon form": "\x1b[4m\x1b[4:0m",
  "a 24-bit underline colour": "\x1b[58;2;4;3;9m",
  "a 256-colour underline colour": "\x1b[58;5;3m",
  "a colon-form 24-bit underline colour": "\x1b[58:2::4:3:9m",
};

step(
  /^the agent's command prints bold red text and then (.+)$/,
  async (ctx: CommandWorld, code: string) => {
    expect(UNDERLINES).toHaveProperty([code]);
    await ranPrinting(ctx, `\x1b[1;31mbefore\x1b[1;31m${UNDERLINES[code]}after\x1b[0m\n`);
  },
);

step("the text after it is still bold and red", async (ctx: CommandWorld) => {
  expect(outputRows(ctx)).toEqual(["beforeafter"]);
  const spans = ctx.app!.setup.captureSpans().lines.flatMap((line) => line.spans);
  const after = spans.findLast((span) => /before|after/.test(span.text))!;
  expect(after.text).toContain("after");
  expect(marksOf(after).bold).toBe(true);
  expect(after.fg.slot).toBe(RED);
  ctx.after = after;
});

step("it is underlined, not italic", (ctx: CommandWorld) => {
  expect(marksOf(ctx.after!)).toEqual({ bold: true, italic: false, underline: true });
});

step("it is not underlined", (ctx: CommandWorld) => {
  expect(marksOf(ctx.after!)).toEqual({ bold: true, italic: false, underline: false });
});

step("its underline colour is not drawn", (ctx: CommandWorld) => {
  // Read as codes of their own, the colour's numbers would set italic, underline or strike.
  expect(ctx.after!.attributes).toBe(TextAttributes.BOLD);
  expect(ctx.after!.bg.intent).not.toBe("indexed");
});

const CONTROL_CODES: Record<string, string> = {
  'a cursor move up by "1.5" rows': "\x1b[1.5A",
  "an erase of the display with an intermediate byte": "\x1b[1$J",
  "a cursor move with a colon parameter": "\x1b[1:2A",
  "an erase of the line, mode 3": "\x1b[3K",
  "an erase of the display, mode 4": "\x1b[4J",
  'the screen alignment test "ESC # 8"': "\x1b#8",
  'the UTF-8 selection "ESC % G"': "\x1b%G",
  'the 96-character set "ESC - A"': "\x1b-A",
  'the multi-byte designation "ESC ( % 5"': "\x1b(%5",
};
const controlCode = (name: string) => {
  const code = CONTROL_CODES[name];
  if (!code) throw new Error(`no control code is written down for ${name}`);
  return code;
};

step(
  /^the agent's command prints "a", "b" and "c" on three lines, then (.+), then "X"$/,
  async (ctx: CommandWorld, code: string) => {
    await ranPrinting(ctx, `a\nb\nc${controlCode(code)}X`);
  },
);

step('the output reads "a", "b" and "cX" on three lines', async (ctx: CommandWorld) => {
  await showsRows(ctx, ["a", "b", "cX"]);
});

step(
  /^the agent's command prints "(\w+)", then (the .+), then "(\w+)"$/,
  async (ctx: CommandWorld, before: string, code: string, after: string) => {
    await ranPrinting(ctx, `${before}${controlCode(code)}${after}`);
  },
);

step(/^the output reads "([^"]+)"$/, async (ctx: CommandWorld, text: string) => {
  await showsRows(ctx, [text]);
});

/** The output's rows are `rows`, on the screen as in the state. */
export async function showsRows(ctx: CommandWorld, rows: ReadonlyArray<string>) {
  expect(outputRows(ctx)).toEqual([...rows]);
  // The main pane's part of each line, past the sidebar.
  const screen = (await snapshot(ctx)).split("\n").map((row) => row.split("││").at(-1)!);
  const call = screen.findIndex((row) => row.includes("bun test cart-1"));
  const shown = screen.slice(call + 1, call + 1 + rows.length);
  expect(shown.map((row) => row.replace(/│$/, "").trim())).toEqual([...rows]);
}

step(
  "the agent's command sets a title without ending it, then prints {string} in red",
  async (ctx: CommandWorld, text: string) => {
    await ranPrinting(ctx, `ok \x1b]0;building\x1b[31m${text}\x1b[0m\n`);
  },
);

step("the output reads {string} in red", async (ctx: CommandWorld, text: string) => {
  await showsRows(ctx, [`ok ${text}`]);
  expect((await drawnSpan(ctx, text)).fg.slot).toBe(RED);
});

step(
  "a title or link sequence ended properly, or split across two writes, is still hidden",
  async (ctx: CommandWorld) => {
    const whole = "one \x1b]0;title\x07two \x1b]8;;https://exam.ple\x1b\\three\x1b]8;;\x1b\\";
    // Asked for while the title, then the link, had arrived only in part, and once whole.
    for (const [index, [printed, shown]] of [
      [whole.slice(0, whole.indexOf("tle")), "one"],
      [whole.slice(0, whole.indexOf(".ple")), "one two"],
      [whole, "one two three"],
    ].entries()) {
      await ranPrinting(ctx, printed!, index + 2);
      await clickText(ctx, `bun test cart-${index + 2}`);
      expect(outputRows(ctx).map((row) => row.trimEnd())).toEqual([shown!]);
      const screen = await snapshot(ctx);
      for (const left of ["title", "building", "exam"]) expect(screen).not.toContain(left);
    }
  },
);

// --- output that is itself a JSON object ---------------------------------------------------

/** What `cat result.json` printed: it reads like the result Claude's Bash tool wraps output in. */
const PRINTED_JSON = `{"stdout":"built\\n","stderr":"","interrupted":false,"requestId":"r-1"}\n`;

/** The rows under the last command's own, without their indent. */
export function outputRows(ctx: CommandWorld): string[] {
  const rows = linesOf(lastOf(ctx, "work"));
  return rows
    .slice(rows.findLastIndex((row) => row.includes("bun test cart-")) + 1)
    .map((row) => row.slice(4));
}

step(
  "a shell command prints a JSON object containing keys like {string} and {string} with a trailing newline",
  async (ctx: CommandWorld, ...keys: string[]) => {
    expect(Object.keys(JSON.parse(PRINTED_JSON))).toEqual(expect.arrayContaining(keys));
    await startRun(ctx);
    ctx.printed = PRINTED_JSON;
    servesOutput(ctx, false);
    await addCommand(ctx, 1);
  },
);

step("the user expands that command's output in the work log", async (ctx: CommandWorld) => {
  await clickText(ctx, "bun test cart-1");
  await settle();
});

step(
  "the literal JSON object including its braces, {string} field and trailing newline is preserved verbatim",
  async (ctx: CommandWorld, field: string) => {
    expect(PRINTED_JSON).toContain(`"${field}":`);
    // A line longer than the timeline goes on in the next row, all of it on screen.
    const rows = outputRows(ctx);
    expect(rows.length).toBeGreaterThan(1);
    expect(`${rows.join("")}\n`).toBe(PRINTED_JSON);
    const screen = await snapshot(ctx);
    for (const row of rows) expect(screen).toContain(row);
    // Its newlines are not trimmed: one more is one more row.
    ctx.printed = `${PRINTED_JSON}\n`;
    await setItem(ctx, "call-1", { outputSize: ctx.printed.length });
    await Bun.sleep(150);
    await settle();
    expect(outputRows(ctx)).toEqual([...rows, ""]);
  },
);

step(
  "legacy Claude envelope unpacking applies only to rows recorded by Claude before October 8, 2026",
  async (ctx: CommandWorld) => {
    // The MC unpacks (`kept_output/1` of orchestration.ex); the client shows what it answers.
    const rows = [
      ["claudeAgent", "2026-10-07T23:59:59.999Z", "built\n"],
      ["codex", "2026-10-07T23:59:59.999Z", PRINTED_JSON],
      ["claudeAgent", "2026-10-08T00:00:00.000Z", PRINTED_JSON],
    ] as const;
    for (const [index, [driver, at, answered]] of rows.entries()) {
      const id = `call-${index + 2}`;
      ctx.printed = answered;
      await addCommand(ctx, index + 2);
      await setItem(ctx, id, {
        nativeItemRef: { driver, nativeId: `native-${index}`, strength: "strong" },
        output: PRINTED_JSON,
        startedAt: time(Date.parse(at)),
        completedAt: time(Date.parse(at)),
      });
      await clickText(ctx, `bun test cart-${index + 2}`);
      await settle();
      expect(`${outputRows(ctx).join("")}\n`).toBe(answered);
    }
  },
);

// --- a plugin's notice offering to stop its turn (plugins/turn-hooks.feature) ------------

step("a plugin's notice in a turn that is working, offering to stop it", async (ctx: TurnWorld) => {
  await startRun(ctx);
  await addItem(ctx, "system_notice", {
    message: "The agent is repeating itself.",
    title: "Loop",
    pluginId: "loop-guard",
    actions: ["interrupt"],
  });
});

step("the notice says which key stops the turn", async (ctx: TurnWorld) => {
  expect(await snapshot(ctx)).toContain("Esc stops this turn");
});

// --- what the running row, a thread read and a background command say ------------------------

/** The rows under the timeline's bar of the main pane, as they are drawn. */
const drawnRows = async (ctx: TurnWorld) =>
  (await snapshot(ctx)).split("\n").map((row) => row.split("││").at(-1)!);

step("the agent is running a tool call in the running turn", async (ctx: TurnWorld) => {
  await startRun(ctx);
  await addCommand(ctx, 1);
  await addCommand(ctx, 2, "running");
});

step("the agent thinks {string}", async (ctx: TurnWorld, text: string) => {
  await addItem(ctx, "reasoning", { text, streaming: true, status: "running" });
});

step(
  "the live row shows {string} above the running tool call",
  async (ctx: TurnWorld, sentence: string) => {
    const [said, call, ...rest] = lastOf(ctx, "work").lines;
    expect(rest).toEqual([]);
    expect(plain(said!.text).slice(2)).toBe(sentence);
    expect(plain(call!.text)).toContain("bun test cart-2");
    // The first call is the one the row leaves out: the thought is in view.
    expect(plain(call!.right!.text)).toBe("+1 previous tool call");
    const rows = await drawnRows(ctx);
    const at = rows.findIndex((row) => row.includes(sentence));
    expect(at).toBeGreaterThan(0);
    expect(rows[at + 1]).toContain("bun test cart-2");
    expect(rows.join("\n")).not.toContain("Then the cart.");
  },
);

step("the thought folds away with the row", async (ctx: TurnWorld) => {
  expect(await snapshot(ctx)).not.toContain("Checking the tax tables");
  expect(timelineText(ctx).join("\n")).not.toContain("Checking the tax tables");
  // It is folded, not lost: the turn's work still opens into it.
  await openFold(ctx);
  await toggleGroup(ctx);
  expect(await snapshot(ctx)).toContain("Checking the tax tables");
});

const THREAD_READS: Record<string, Record<string, unknown>> = {
  "is calling": { status: "running" },
  called: { output: { structuredContent: {} } },
  "failed to call": {
    output: { isError: true, content: [{ type: "text", text: "thread not found" }] },
  },
};

step(
  /^the agent (is calling|called|failed to call) HAL-C2's thread-reading tool on thread "([^"]+)"$/,
  async (
    ctx: ReturnsWorld & { threadBecomes?: (state: string) => Promise<void> },
    state: string,
    threadId: string,
  ) => {
    // "is archived" and "is deleted" are threads.steps.ts's.
    ctx.threadBecomes = (becomes) => threadBecomes(ctx, becomes);
    await startRun(ctx);
    servesReturned(ctx, { read: "The other thread's messages." });
    await addItem(ctx, "dynamic_tool", {
      id: "read",
      toolName: "mcp__hal-c2__hal_c2_thread_read",
      input: { threadId },
      ...THREAD_READS[state],
    });
  },
);

/** The environment's thread list: the open thread, and `other` when there is one. */
async function listsThreads(ctx: TurnWorld, other: Record<string, unknown> | null) {
  const row = (id: string, title: string) => ({
    id,
    projectId: "p1",
    title,
    updatedAt: "2026-07-13T00:00:00.000Z",
    session: null,
    latestTurn: null,
  });
  ctx.fake!.emitShell(
    shell(
      [
        row("t1", ctx.thread!.title),
        ...(other ? [{ ...row("t2", "Fix checkout"), ...other }] : []),
      ] as never,
      [project] as never,
    ),
  );
  await settle();
}

step("{string} is titled {string}", async (ctx: TurnWorld, id: string, title: string) => {
  // The title it has now: it was renamed since.
  await listsThreads(ctx, { id, title: "Checkout" });
  await listsThreads(ctx, { id, title });
});

step("the call links to {string}", async (ctx: ReturnsWorld, threadId: string) => {
  expect(lastCall(ctx)).toMatchObject({
    action: "thread.open",
    payload: { key: threadKey(threadId) },
  });
  // What it returned opens beside the link, not instead of it.
  if (lastCall(ctx).right) {
    await clickText(ctx, "output");
    await settle();
    expect(await snapshot(ctx)).toContain("The other thread's messages.");
  }
  await clickText(ctx, "thread “Fix checkout”");
  await settle();
  expect(hostState(ctx, "page")).toMatchObject({ key: threadKey(threadId) });
});

/** "t2" was in the list, so archiving or deleting it takes the link away. */
async function threadBecomes(ctx: TurnWorld, state: string) {
  await listsThreads(ctx, {});
  expect(plain(lastCall(ctx).text)).toContain("Fix checkout");
  await listsThreads(ctx, state === "archived" ? { archivedAt: "2026-07-13T01:00:00.000Z" } : null);
}

step('"t2" is unknown', (ctx: TurnWorld) => listsThreads(ctx, null));

step("the call links nowhere", async (ctx: ReturnsWorld) => {
  await clickText(ctx, "Read a HAL-C2 thread");
  await settle();
  expect(hostState(ctx, "page")).toMatchObject({ key: threadKey("t1") });
  expect(lastOf(ctx, "work").lines.map((row) => row.action)).not.toContain("thread.open");
});

const LONG_COMMAND = `bun run dev --port 4173 ${Array.from({ length: 30 }, (_, n) => `--only package-${n + 1}`).join(" ")} --last`;

/** A finished turn that left `input` running; the MC names it by the command's first 200 characters. */
async function leavesCommandRunning(ctx: TurnWorld, input: string) {
  await startRun(ctx, 60);
  await addItem(ctx, "command_execution", {
    id: "dev-server",
    nativeItemRef: { driver: "claudeAgent", nativeId: "shell-1", strength: "strong" },
    status: "running",
    input,
  });
  await settleRun(ctx, "completed", 20);
  await setBackground(ctx, input);
}

async function setBackground(ctx: TurnWorld, input: string) {
  const fixture = await turns(ctx);
  fixture.thread = { ...fixture.thread, activeProviderThreadId: "provider-thread-1" };
  fixture.providerThreads = [
    {
      id: "provider-thread-1",
      driver: "claude",
      providerInstanceId: "claude",
      providerSessionId: null,
      nativeThreadRef: null,
      status: "idle",
      pendingBackgroundTasks: [
        { taskId: "shell-1", taskType: "local_bash", description: input.slice(0, 200) },
      ],
      createdAt: time(0),
      updatedAt: time(0),
    },
  ];
  await setThread(ctx, {});
}

step("the agent runs a background command too long for the Running banner", (ctx: TurnWorld) =>
  leavesCommandRunning(ctx, LONG_COMMAND),
);

step("the user asks for the command's details from the banner", async (ctx: TurnWorld) => {
  const [banner, ...rest] = linesOf(lastOf(ctx, "background"));
  expect(banner).toStartWith("● Running: bun run dev");
  expect(rest).toEqual([]);
  await clickText(ctx, "▸ details");
});

step("the whole command is shown", async (ctx: TurnWorld) => {
  const [banner, ...rows] = linesOf(lastOf(ctx, "background"));
  expect(banner).toEndWith("▾ hide details");
  // The command, and under it the way to the call that launched it.
  expect(rows.at(-1)!.trim()).toBe("↑ Go to where it was started");
  expect(
    rows
      .slice(0, -1)
      .map((row) => row.trim())
      .join(" "),
  ).toBe(LONG_COMMAND);
  const drawn = (await drawnRows(ctx)).join("\n");
  for (const row of rows) expect(drawn).toContain(row.trim());
  await clickText(ctx, "▾ hide details");
  expect(linesOf(lastOf(ctx, "background"))).toHaveLength(1);
});

step("no details are offered when the command fits", async (ctx: TurnWorld) => {
  await setItem(ctx, "dev-server", { input: "bun run dev" });
  await setBackground(ctx, "bun run dev");
  const [banner, ...rest] = lastOf(ctx, "background").lines;
  expect(rest).toEqual([]);
  expect(plain(banner!.text)).toBe("● Running: bun run dev · 59s");
  expect(banner!.action).toBeNull();
  expect(await snapshot(ctx)).not.toContain("details");
});

const STOPS: Record<string, { lastError: string; fields: Record<string, unknown> }> = {
  "stopped at its usage limit": {
    lastError: "You've hit your limit",
    fields: { lastErrorClass: "usage_limit", usageLimitResetAt: null },
  },
  "failed with a provider error": { lastError: "The provider went away", fields: {} },
};

step(/^a turn ran 3 commands and then (.+)$/, async (ctx: TurnWorld, ended: string) => {
  const { lastError, fields } = STOPS[ended]!;
  await startRun(ctx);
  for (const n of [1, 2, 3]) await addCommand(ctx, n);
  await settleRun(ctx, "failed", 30);
  await listsThreads(ctx, null);
  ctx.fake!.emitShell(
    shell(
      [
        {
          id: "t1",
          projectId: "p1",
          title: ctx.thread!.title,
          updatedAt: "2026-07-13T00:00:00.000Z",
          session: { status: "error", lastError },
          latestTurn: null,
          ...fields,
        },
      ] as never,
      [project] as never,
    ),
  );
  await settle();
});

step("the user reads the turn", async (ctx: TurnWorld) => {
  expect(await snapshot(ctx)).toContain("✕ dismiss");
});

/** The rows drawn from the first that holds `from`, blank ones left out. */
async function rowsFrom(ctx: TurnWorld, from: string, count: number) {
  const rows = (await drawnRows(ctx)).map((row) => row.replace(/[│▏▎]/g, "").trim());
  const start = rows.findIndex((row) => row.includes(from));
  expect(start).toBeGreaterThanOrEqual(0);
  return rows
    .slice(start)
    .filter((row) => row !== "")
    .slice(0, count);
}

step(
  "they read {string} with the usage limit row under the group",
  async (ctx: TurnWorld, label: string) => {
    expect(group(ctx)).toEqual([`▸ ${label}`]);
    const [calls, limit] = await rowsFrom(ctx, label, 2);
    expect(calls).toBe(`▸ ${label}`);
    expect(limit).toContain("⚠ Usage limit reached");
    expect(await snapshot(ctx)).not.toContain("bun test cart-");
  },
);

step("each command is listed on its own row above the error", async (ctx: TurnWorld) => {
  const rows = await rowsFrom(ctx, "bun test cart-1", 4);
  for (const n of [1, 2, 3]) expect(rows[n - 1]).toContain(`bun test cart-${n}`);
  expect(rows[3]).toContain("✖ The provider went away");
});

step(
  "an agent labels its built-in shell and edit tools like MCP tools",
  async (ctx: ReturnsWorld) => {
    const toolSource = { key: "codex", name: "Codex", kind: "integration" };
    await turns(ctx);
    servesReturned(ctx, { shell: "2 passed" });
    await finishTurn(ctx, [
      ["command_execution", { id: "shell", input: "bun test", output: "ok", toolSource }],
      ["file_change", { id: "edit", fileName: "src/cart.ts", hasDiff: true, toolSource }],
    ]);
    ctx.fake!.override("getFileChangeDiff", async () => unifiedDiff(["src/cart.ts"]));
  },
);

step("they are shown", async (ctx: TurnWorld) => {
  await openFold(ctx);
});

step(
  "they keep their command and diff display and are not grouped as an integration",
  async (ctx: ReturnsWorld) => {
    expect(summary(ctx)).toBe("Ran 1 command and changed 1 file");
    await toggleGroup(ctx);
    await clickText(ctx, "bun test");
    await settle();
    const screen = await snapshot(ctx);
    expect(screen).toContain("2 passed");
    expect(screen).not.toContain("Codex integration");
    await clickText(ctx, "src/cart.ts");
    await settle();
    expect(hostState(ctx, "diff")).toMatchObject({ open: true, status: "ready" });
    expect(await snapshot(ctx)).toContain("new line");
  },
);

step("a tool call returned ten images", async (ctx: ReturnsWorld) => {
  await openImageThread(ctx);
  servesReturned(ctx, { read: "" });
  await addItem(ctx, "dynamic_tool", {
    id: "read",
    toolName: "Read",
    input: { file_path: "shots.pdf" },
    attachments: times(10, (n) => ({
      type: "image",
      id: `att-${n}`,
      name: `page-${n}`,
      mimeType: "image/png",
      sizeBytes: 70,
    })),
  });
});

step("the first eight images are shown", async (ctx: ReturnsWorld) => {
  const [given, ...rows] = returnedRows(ctx, "Read");
  expect(given).toBe('{"file_path":"shots.pdf"}');
  times(8, (n) => expect(rows[n - 1]).toStartWith(`▣ page-${n} `));
  const drawn = (await drawnRows(ctx)).join("\n");
  times(8, (n) => expect(drawn).toContain(`▣ page-${n} `));
});

step("the other two are each marked {string}", async (ctx: ReturnsWorld, mark: string) => {
  // After what the call was given and the eight that are drawn.
  expect(returnedRows(ctx, "Read").slice(1 + 8)).toEqual([mark, mark]);
  const drawn = await snapshot(ctx);
  expect(drawn.split(mark)).toHaveLength(3);
  expect(drawn).not.toMatch(/page-(9|10)/);
});

step("the user looks at the timeline", async (ctx: TurnWorld) => {
  await snapshot(ctx);
});

step(
  "the agent ran a computer-use or JavaScript call titled {string}",
  async (ctx: TurnWorld, title: string) => {
    await startRun(ctx);
    for (const [toolName, input] of [
      ["computer", { action: "left_click", coordinate: [10, 20] }],
      ["node_repl.js", { code: "await page.goto(url)", title }],
    ] as const) {
      await addItem(ctx, "dynamic_tool", { toolName, title, input });
      expect(lastCall(ctx).text.chunks[1]!.text).toBe(title);
    }
  },
);

// --- a file's folds in the diff --------------------------------------------------------------

/** The diff's files as the viewer draws them: each name with its fold mark, and its changes or not. */
async function drawnFolds(ctx: ToolWorld): Promise<Record<string, "folded" | "open">> {
  const screen = await snapshot(ctx);
  const files = hostState(ctx, "diff").files as { path: string; folded: boolean }[];
  return Object.fromEntries(
    files.map(({ path, folded }) => {
      expect(screen).toContain(`${folded ? "▸" : "▾"} ${path}`);
      expect(findObject(ctx, `diffBody-${path}`).get("visible")).toBe(!folded);
      return [path, folded ? "folded" : "open"];
    }),
  );
}

step("the user collapsed {string} in the diff", async (ctx: ToolWorld, path: string) => {
  await twoTurns(ctx, [path, "src/checkout.ts"]);
  await clickText(ctx, "changed files (2)");
  await settle();
  expect(await drawnFolds(ctx)).toEqual({ [path]: "open", "src/checkout.ts": "open" });
  // From the keyboard: Tab goes round the files and Enter folds the one it is on.
  await pressKey(ctx, "tab");
  await pressKey(ctx, "return");
  expect(await drawnFolds(ctx)).toEqual({ [path]: "open", "src/checkout.ts": "folded" });
  await clickText(ctx, "▾ src/cart.ts");
  await clickText(ctx, "▸ src/checkout.ts");
  expect(await drawnFolds(ctx)).toEqual({ [path]: "folded", "src/checkout.ts": "open" });
  // Closed and opened again, the turn's diff is as the user left it.
  ctx.host!.dispatch("diff.close");
  await clickText(ctx, "changed files (2)");
  await settle();
  expect(await drawnFolds(ctx)).toEqual({ [path]: "folded", "src/checkout.ts": "open" });
  ctx.host!.dispatch("diff.close");
  await settle();
});

step(
  "the user opens {string} from a turn's list of changed files",
  async (ctx: ToolWorld, path: string) => {
    const answer = Promise.withResolvers<string>();
    ctx.respond!.getTurnDiff = () => answer.promise;
    await clickText(ctx, `◦ ${path.split("/").pop()}`);
    expect(hostState(ctx, "diff")).toMatchObject({ open: true, status: "loading" });
    answer.resolve(unifiedDiff(ctx.changedFiles!));
    await settle();
  },
);

step(
  "the diff shows {string} expanded, once its changes have loaded",
  async (ctx: ToolWorld, path: string) => {
    expect(await drawnFolds(ctx)).toEqual({ [path]: "open" });
    expect(await snapshot(ctx)).toContain("new line");
  },
);

step(
  "a later refresh of the diff leaves its folds as the user sets them",
  async (ctx: ToolWorld) => {
    const [path] = ctx.changedFiles!;
    const refresh = async () => {
      const before = recorded(ctx, "getTurnDiff").length;
      await pressKey(ctx, "r");
      await settle();
      expect(recorded(ctx, "getTurnDiff").length).toBe(before + 1);
    };
    await refresh();
    expect(await drawnFolds(ctx)).toEqual({ [path!]: "open" });
    await pressKey(ctx, "return");
    await refresh();
    expect(await drawnFolds(ctx)).toEqual({ [path!]: "folded" });
    expect(await snapshot(ctx)).not.toContain("new line");
  },
);

// --- one tool call's own diff -----------------------------------------------------------------

interface CallDiffWorld extends ToolWorld {
  shopRoot?: string;
}

const CART = "src/cart.ts";

/** What the MC keeps of a call: a patch with a side missing for a file it added. */
const callDiff = (path: string, before: ReadonlyArray<string>, after: ReadonlyArray<string>) =>
  [
    `diff --git a/${path} b/${path}`,
    before.length > 0 ? `--- a/${path}` : "--- /dev/null",
    `+++ b/${path}`,
    `@@ -${before.length > 0 ? 1 : 0},${before.length} +1,${after.length} @@`,
    ...before.map((row) => `-${row}`),
    ...after.map((row) => `+${row}`),
  ].join("\n");
const CART_DIFF = callDiff(CART, ["const total = net;"], ["const total = net * 1.25;"]);
const CLAUDE_ERROR = "String to replace not found in file.";

step(/^the project (is|is not) a Git repository$/, async (ctx: CallDiffWorld, is: string) => {
  // Only a repository has checkpoints, whose diff is the whole turn's.
  await (is === "is" ? twoTurns(ctx, [CART, "src/tax.ts"]) : turns(ctx));
});

step("the project {string} is at {string}", async (ctx: CallDiffWorld, title, root: string) => {
  ctx.shopRoot = root;
  await openThread(ctx, undefined, {
    listEntries: async () => [{ path: CART, kind: "file" }] as never,
    readFile: async (_cwd, path) =>
      path === CART ? { contents: "const total = net * 1.25;\n", truncated: false } : null,
  });
  ctx.fake!.emitShell(shell(undefined, [{ ...project, title, workspaceRoot: root }] as never));
});

step("the agent changed {string} in a tool call", async (ctx: CallDiffWorld, path: string) => {
  await startRun(ctx);
  await addFileChange(ctx, path === CART ? CART_DIFF : callDiff(path, ["old"], ["new"]), {
    id: "call",
    fileName: path,
  });
});

step(
  "the agent's edit of {string} failed after it proposed a patch",
  async (ctx: TurnWorld, fileName: string) => {
    await startRun(ctx);
    await addFileChange(ctx, CART_DIFF, { id: "call", fileName, status: "failed" });
  },
);

const CLAUDE_EDITS: Record<string, (ctx: TurnWorld, path: string) => Promise<unknown>> = {
  edited: (ctx, fileName) => addFileChange(ctx, CART_DIFF, { id: "call", fileName }),
  "wrote the new file": (ctx, fileName) =>
    addFileChange(ctx, callDiff(fileName, [], ["export const basket = [];"]), {
      id: "call",
      fileName,
    }),
  // The MC keeps no diff of either, and says why the edit failed.
  "wrote an empty new file": (ctx, fileName) =>
    addItem(ctx, "file_change", { id: "call", fileName }),
  "failed to edit": (ctx, fileName) =>
    addItem(ctx, "file_change", {
      id: "call",
      fileName,
      status: "failed",
      failure: CLAUDE_ERROR,
    }),
};

step(
  /^Claude (edited|wrote the new file|wrote an empty new file|failed to edit) "([^"]+)" in a tool call$/,
  async (ctx: TurnWorld, edit: string, path: string) => {
    await startRun(ctx);
    await CLAUDE_EDITS[edit]!(ctx, path);
  },
);

step(
  "an ACP agent changed {string} and {string} in one tool call",
  async (ctx: TurnWorld, first: string, second: string) => {
    await startRun(ctx);
    const diff = [callDiff(first, ["one"], ["1"]), callDiff(second, ["two"], ["2"])].join("\n");
    await addFileChange(ctx, diff, {
      id: "call",
      fileName: first,
      changes: [first, second].map((path) => ({ operation: "update", path })),
    });
  },
);

const openCallDiff = async (ctx: TurnWorld) => {
  const call = lastOf(ctx, "work").lines.find((row) => row.action === "diff.item");
  // A call with no diff to open has no such row: a click on it does nothing.
  await clickText(
    ctx,
    plain((call ?? lastOf(ctx, "work").lines[0]!).text)
      .trim()
      .slice(2, 30),
  );
  await settle();
};
step("the user chooses {string} on that tool call", (ctx: TurnWorld) => openCallDiff(ctx));

/** The rows the viewer draws for the files it lists. */
async function drawnDiff(ctx: TurnWorld, paths: string[]): Promise<string> {
  const diff = hostState(ctx, "diff");
  expect(diff).toMatchObject({ open: true, status: "ready" });
  expect(diff.files.map((file: { path: string }) => file.path)).toEqual(paths);
  // What that call changed is asked for by name; a turn's checkpoint is not read.
  expect(recorded(ctx, "getFileChangeDiff")).toEqual([[ctx.thread!.id, "call"]]);
  expect(recorded(ctx, "getTurnDiff")).toEqual([]);
  expect(recorded(ctx, "getFullThreadDiff")).toEqual([]);
  return snapshot(ctx);
}

step(
  "the diff view shows the change that tool call made to {string}",
  async (ctx: TurnWorld, path: string) => {
    const screen = await drawnDiff(ctx, [path]);
    expect(screen).toContain("- const total = net;");
    expect(screen).toContain("+ const total = net * 1.25;");
  },
);

step("the diff view says it shows one tool call", async (ctx: TurnWorld) => {
  expect(shownText(findObject(ctx, "diffTitle").get("text"))).toBe(
    `diff · one tool call · ${CART}`,
  );
  expect(await snapshot(ctx)).toContain("one tool call");
});

step("the diff view says the edit failed and was not applied", async (ctx: TurnWorld) => {
  expect(await snapshot(ctx)).toContain("This edit failed and was not applied.");
});

step("the diff view shows the lines Claude changed", async (ctx: TurnWorld) => {
  const screen = await drawnDiff(ctx, [CART]);
  expect(screen).toContain("- const total = net;");
  expect(screen).toContain("+ const total = net * 1.25;");
});

step("the diff view shows {string} as an added file", async (ctx: TurnWorld, path: string) => {
  const screen = await drawnDiff(ctx, [path]);
  expect(screen).toMatch(new RegExp(`▾ ${path}.*added`));
  expect(screen).toContain("+ export const basket = [];");
});

step("the diff view says there is no patch for this selection", async (ctx: TurnWorld) => {
  expect(hostState(ctx, "diff")).toMatchObject({ open: true, status: "empty" });
  expect(await snapshot(ctx)).toContain("no patch available for this selection");
  expect(recorded(ctx, "getFileChangeDiff")).toEqual([]);
});

step("the tool call shows Claude's error", async (ctx: TurnWorld) => {
  // There is no diff to open: the call itself says what went wrong.
  expect(hostState(ctx, "diff").open).toBe(false);
  expect(await snapshot(ctx)).toContain(CLAUDE_ERROR);
});

step(
  "the diff view shows the change to {string} and the change to {string}",
  async (ctx: TurnWorld, first: string, second: string) => {
    const screen = await drawnDiff(ctx, [first, second]);
    for (const row of ["- one", "+ 1", "- two", "+ 2"]) expect(screen).toContain(row);
  },
);

step(
  "the user opens that tool call's diff and chooses the file's name",
  async (ctx: CallDiffWorld) => {
    await openCallDiff(ctx);
    const [file] = hostState(ctx, "diff").files as { path: string }[];
    await clickText(ctx, file!.path);
    await settle();
  },
);

step("{string} opens in a file tab", async (ctx: CallDiffWorld, path: string) => {
  expect(recorded(ctx, "readFile")).toEqual([[ctx.shopRoot!, path]]);
  expect(hostState(ctx, "files")).toMatchObject({ open: true });
  expect(await snapshot(ctx)).toContain("const total = net * 1.25;");
  // Closed, the viewer gives the pane and the keys back to the diff.
  await pressKey(ctx, "escape");
  await settle();
  expect(hostState(ctx, "mode")).toBe("diff");
  expect(hostState(ctx, "files").open).toBe(false);
  // The keyboard's way there.
  await pressKey(ctx, "o");
  await settle();
  expect(recorded(ctx, "readFile")).toHaveLength(2);
});

step(
  "nothing opens, as for a file outside {string}",
  async (ctx: CallDiffWorld, _project: string) => {
    await pressKey(ctx, "o");
    await settle();
    expect(recorded(ctx, "readFile")).toEqual([]);
    expect(hostState(ctx, "files").open).toBe(false);
    expect(hostState(ctx, "diff")).toMatchObject({ open: true, status: "ready" });
  },
);

// --- labels cut at an emoji, and results that are JSON ----------------------------------------

/** One emoji of five code points: a cut through it leaves another emoji, or half a character. */
const FAMILY = "👩‍👩‍👧";

step("a tool call's label is too long and has an emoji where it is cut", async (ctx: TurnWorld) => {
  await startRun(ctx);
  // Emoji all along, from an even and from an odd column, so one is always where it is cut.
  for (const start of ["Say", "Says"]) {
    await addItem(ctx, "dynamic_tool", {
      toolName: "node_repl.js",
      title: `${start} ${FAMILY.repeat(100)}`,
      input: {},
    });
  }
});

step("the user looks at its row in the activity log", async (ctx: TurnWorld) => {
  await clickText(ctx, "+1 previous tool call");
});

step("the label is cut before the emoji or after it, not through it", async (ctx: TurnWorld) => {
  const rows = linesOf(lastOf(ctx, "work")).filter((row) => row.includes("Say"));
  expect(rows).toHaveLength(2);
  for (const row of rows) expect(row).toMatch(new RegExp(`Says? (${FAMILY})+… ✓$`, "u"));
  await snapshot(ctx);
});

step("a tool call whose result is valid JSON", async (ctx: ReturnsWorld) => {
  await startRun(ctx);
  servesReturned(ctx, {
    json: '{"issue": "cart tax",\n "votes": -1.5e3, "open": true}',
    cut: '{"issue": "cart',
  });
  await addItem(ctx, "dynamic_tool", { id: "json", toolName: "browser.capture", input: {} });
});

/** The newest call's opened result: each part drawn in a colour of its own, with that colour. */
export function resultParts(ctx: TurnWorld, label: string): [string, RGBA | undefined][] {
  const { lines } = lastOf(ctx, "work");
  const call = lines.findLastIndex((row) => plain(row.text).includes(label));
  return lines
    .slice(call + 1)
    .flatMap((row) => row.text.chunks)
    .filter((part) => part.text.trim() !== "")
    .map((part) => [part.text.trim(), part.fg as RGBA | undefined]);
}

step("the result is highlighted for the current theme", async (ctx: ReturnsWorld) => {
  ctx.cleanups.push(() => setColourTheme("terminal"));
  for (const theme of ["terminal", "gruvbox"]) {
    ctx.host!.dispatch("theme.set", { id: theme });
    await settle();
    expect(resultParts(ctx, "browser.capture")).toEqual([
      ["{", THEME.text],
      [`"issue"`, THEME.type],
      [":", THEME.text],
      [`"cart tax"`, THEME.string],
      [",", THEME.text],
      [`"votes"`, THEME.type],
      [":", THEME.text],
      ["-1.5e3", THEME.number],
      [",", THEME.text],
      [`"open"`, THEME.type],
      [":", THEME.text],
      ["true", THEME.number],
      ["}", THEME.text],
    ]);
    expect((await drawnSpan(ctx, `"cart tax"`)).fg.equals(THEME.string)).toBe(true);
  }
});

step("a result that is not JSON shows as plain text", async (ctx: ReturnsWorld) => {
  await addItem(ctx, "dynamic_tool", { id: "cut", toolName: "browser.read", input: {} });
  await clickText(ctx, "browser.read");
  await settle();
  expect(resultParts(ctx, "browser.read")).toEqual([[`{"issue": "cart`, THEME.dim]]);
});
