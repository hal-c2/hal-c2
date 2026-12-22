// features/providers/claude.feature on the terminal client: what the TUI shows of a
// Claude thread: its approvals (the command, why Full access still asked, no "always
// allow" when the provider forbids it), a withdrawn request, an MCP tool's question and
// a skill call. The fake MC sends the items the MC's Claude runtime emits
// (apps/server-ex/lib/hal_c2/claude/thread_runtime.ex).
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { PROVIDERS } from "../fakeClient.ts";
import { clickText, hostState, openThread, recorded, settle } from "../threadWorld.ts";
import {
  addItem,
  setRequest,
  setItem,
  setThread,
  turns,
  lastOf,
  linesOf,
  settleRun,
  startRun,
  type TurnWorld,
} from "../turnWorld.ts";
import { findObject, pressKey, snapshot } from "../world.ts";
import { prepareHost, type ComposerWorld } from "./composer.steps.ts";

type ClaudeWorld = TurnWorld & ComposerWorld;

/** A Claude thread in `runtimeMode` with a run at work. */
async function openClaudeThread(ctx: ClaudeWorld, runtimeMode: string) {
  prepareHost(ctx);
  await openThread(ctx, undefined, { providers: PROVIDERS });
  await setThread(ctx, {
    runtimeMode,
    modelSelection: { instanceId: "claudeAgent", model: "claude-opus-5-5" },
  });
  await startRun(ctx);
}

async function ask(ctx: ClaudeWorld, prompt: string, fields: Record<string, unknown> = {}) {
  await addItem(ctx, "approval_request", {
    requestId: "request-1",
    requestKind: "command",
    prompt,
    ...fields,
  });
}

const approvals = (ctx: ClaudeWorld) => hostState(ctx, "approvals");

// --- Backgrounds ------------------------------------------------------------------------

step("a Claude thread in supervised", (ctx: ClaudeWorld) =>
  openClaudeThread(ctx, "approval-required"),
);
step("a Claude thread in Supervised mode", (ctx: ClaudeWorld) =>
  openClaudeThread(ctx, "approval-required"),
);
step("a Claude thread in Full access", (ctx: ClaudeWorld) => openClaudeThread(ctx, "full-access"));
step("a Claude thread is running", (ctx: ClaudeWorld) => openClaudeThread(ctx, "full-access"));
// --- the command, not Claude's description ----------------------------------------------

// The MC puts the command in the request's prompt and keeps Claude's description for a
// request that has none (thread_runtime.ex), so the panel only ever shows the prompt.
step(
  "Claude asks to run {string} and describes it as {string}",
  async (ctx: ClaudeWorld, command: string) => {
    await ask(ctx, command);
  },
);

step(
  "the approval shows the command {string} in full",
  async (ctx: ClaudeWorld, command: string) => {
    expect(approvals(ctx).items[0].label).toBe(`command: ${command}`);
    expect(await snapshot(ctx)).toContain(`▸ command: ${command}`);
  },
);

step(
  "Claude's description is shown only for a request that carries no command",
  async (ctx: ClaudeWorld) => {
    expect(await snapshot(ctx)).not.toContain("Write the triage marker");
    // A request with no command (a file read) has the description as its prompt.
    await addItem(ctx, "approval_request", {
      requestId: "request-2",
      requestKind: "file-read",
      prompt: "Read the triage notes",
    });
    expect(approvals(ctx).items.map((item: { label: string }) => item.label)).toEqual([
      "command: printf done > marker.txt",
      "file-read: Read the triage notes",
    ]);
    expect(await snapshot(ctx)).toContain("file-read: Read the triage notes");
  },
);

// --- a request Claude withdraws -----------------------------------------------------------

step("Claude withdraws the request before the user answers", async (ctx: ClaudeWorld) => {
  await setRequest(ctx, "request-1", { status: "cancelled", resolvedAt: null });
});

step("the approval is closed as cancelled", async (ctx: ClaudeWorld) => {
  expect(approvals(ctx).count).toBe(0);
  const row = lastOf(ctx, "work");
  expect(linesOf(row).join("\n")).toContain("Approval requested");
});

step("the thread no longer says it needs approval", async (ctx: ClaudeWorld) => {
  expect(findObject(ctx, "approvals").get("visible")).toBe(false);
  const screen = await snapshot(ctx);
  expect(screen).not.toContain("Approval required");
  expect(screen).not.toContain("Needs approval");
});

// --- an MCP tool asks the user ---------------------------------------------------------------

step("an MCP tool asks the user to confirm what it is about to do", async (ctx: ClaudeWorld) => {
  await addItem(ctx, "approval_request", {
    requestId: "request-1",
    requestKind: "mcp-elicitation",
    prompt: "Delete the staging database?",
    appName: "ops",
    options: [
      { decision: "accept", label: "Approve" },
      { decision: "decline", label: "Decline" },
      { decision: "cancel", label: "Cancel" },
    ],
  });
});

step("the user is asked to approve, decline or cancel", async (ctx: ClaudeWorld) => {
  expect(approvals(ctx).count).toBe(1);
  expect(approvals(ctx).title).toBe("App access approval");
  expect(approvals(ctx).options.map((option: { decision: string }) => option.decision)).toEqual([
    "accept",
    "decline",
    "cancel",
  ]);
  expect(await snapshot(ctx)).toContain("^A Approve · ^R Decline · ^X Cancel");
});

step("the tool waits for the user's answer", async (ctx: ClaudeWorld) => {
  await settle();
  expect(recorded(ctx, "approve")).toEqual([]);
  expect(approvals(ctx).count).toBe(1);
  expect(await snapshot(ctx)).toContain("● Working");
});

// --- why Full access still asked -------------------------------------------------------------

const OVERRIDES: Record<string, string> = {
  "Claude's own safety check on a recursive delete": "provider_check",
  "an ask rule in the user's Claude permissions": "ask_rule",
};

step(/^(.+) makes Claude ask to run a command$/, async (ctx: ClaudeWorld, cause: string) => {
  const fullAccessOverride = OVERRIDES[cause];
  if (!fullAccessOverride) throw new Error(`no such cause: ${cause}`);
  await ask(ctx, "rm -rf build", {
    reason: "Claude flagged this command",
    fullAccessOverride,
  });
});

step("the approval shows Claude's reason", async (ctx: ClaudeWorld) => {
  expect(approvals(ctx).reason).toBe("Claude flagged this command");
  expect(await snapshot(ctx)).toContain(approvals(ctx).reason);
});

step(
  /^the user can find out why Full access still asks, explained as (.+)$/,
  async (ctx: ClaudeWorld, explanation: string) => {
    const said = explanation === "the user's ask rule" ? "your ask rule" : explanation;
    expect(approvals(ctx).why).toBe(`Full access still asks: ${said}`);
    expect(await snapshot(ctx)).toContain(`Full access still asks: ${said}`);
  },
);

step(
  "Claude's safety check asks to run a command and forbids an always-allow rule",
  async (ctx: ClaudeWorld) => {
    // The MC offers no "always allow" for it (claude_approvals_prop_test.exs).
    await ask(ctx, "rm -rf build", {
      reason: "Claude flagged this command",
      fullAccessOverride: "provider_check",
      options: [
        { decision: "accept", label: "Approve" },
        { decision: "decline", label: "Decline" },
      ],
    });
  },
);

step("the user can only decline or approve it", async (ctx: ClaudeWorld) => {
  expect(approvals(ctx).options.map((option: { decision: string }) => option.decision)).toEqual([
    "accept",
    "decline",
  ]);
});

step("there is no way to always allow it for the session", async (ctx: ClaudeWorld) => {
  const screen = await snapshot(ctx);
  expect(screen).not.toContain("Always allow");
  await pressKey(ctx, "Ctrl+S");
  await settle();
  expect(recorded(ctx, "approve")).toEqual([]);
  expect(approvals(ctx).count).toBe(1);
});

step("Claude asks to run {string}", async (ctx: ClaudeWorld, command: string) => {
  await ask(ctx, command);
});

step(
  "the approval reads as an ordinary approval with no explanation of why Full access asked",
  async (ctx: ClaudeWorld) => {
    expect(approvals(ctx)).toMatchObject({ count: 1, reason: "", why: "" });
    expect(approvals(ctx).items[0].label).toBe("command: touch notes.txt");
    const screen = await snapshot(ctx);
    expect(screen).not.toContain("Full access still asks");
    expect(findObject(ctx, "approvalWhy").get("visible")).toBe(false);
  },
);

// --- Claude's settings limit Full access -------------------------------------------------------

// What the MC writes when Claude's settings turn bypassing off (thread_runtime.ex's
// `@bypass_notices`).
const BYPASS_LIMITED =
  "Claude's settings turn off bypassing permissions here, so this Full access thread runs in Auto mode and asks before the tools they guard run.";

step("the project's or the managed Claude settings restrict bypassing permissions", () => {});

step(
  "a Claude thread in Full access wants to run a tool those settings guard",
  async (ctx: ClaudeWorld) => {
    await openClaudeThread(ctx, "full-access");
    await addItem(ctx, "system_notice", { title: BYPASS_LIMITED, message: BYPASS_LIMITED });
    await ask(ctx, "rm -rf build");
  },
);

step("the user is asked for permission", async (ctx: ClaudeWorld) => {
  expect(approvals(ctx).count).toBe(1);
  expect(approvals(ctx).items[0].label).toBe("command: rm -rf build");
  expect(await snapshot(ctx)).toContain("▸ command: rm -rf build");
});

step("the thread says Claude's settings limited Full access", async (ctx: ClaudeWorld) => {
  // The approval after it leads the turn's work, so the notice is the one previous entry;
  // its row clips its tail, so its lead is what the screen must carry.
  await clickText(ctx, "+1 previous tool call");
  expect(await snapshot(ctx)).toContain("Claude's settings turn off bypassing");
});

// --- skill calls ---------------------------------------------------------------------------------

interface SkillWorld extends ClaudeWorld {
  skillArgs?: string;
}

step("Claude calls a skill", async (ctx: SkillWorld) => {
  await startRun(ctx);
  ctx.skillArgs = "--fast the-branch";
  const skills: Array<[string, string]> = [
    ["deploy", ctx.skillArgs],
    ["lint", ""],
  ];
  for (const [name, input] of skills) {
    await addItem(ctx, "dynamic_tool", { toolName: "Skill", title: `Skill: ${name}`, input });
  }
  // The turn's calls fold into one group; opening it shows each call.
  await settleRun(ctx, "completed", 30);
  const fold = linesOf(lastOf(ctx, "fold"))[0]!;
  if (fold.startsWith("▸ ")) await clickText(ctx, fold.slice(2));
  const group = linesOf(lastOf(ctx, "work"))[0]!;
  await clickText(ctx, group.slice(2).replace(/ ✗$/, ""));
});

const callRow = async (ctx: SkillWorld, name: string) =>
  (await snapshot(ctx)).split("\n").find((row) => row.includes(`Skill: ${name}`)) ?? "";

step("the row reads {string}", async (ctx: SkillWorld, title: string) => {
  expect(await callRow(ctx, "deploy")).toContain(title.replace("<name>", "deploy"));
});

step("expanding it shows only the arguments as plain text", async (ctx: SkillWorld) => {
  const row = await callRow(ctx, "deploy");
  expect(row).toContain(ctx.skillArgs!);
  expect(row).not.toContain('"--fast');
  expect(row).not.toContain("toolName");
});

step("a call with no arguments does not expand", async (ctx: SkillWorld) => {
  const row = await callRow(ctx, "lint");
  // Nothing follows its name but its status mark.
  expect(row).toMatch(/Skill: lint ✓\s*│/);
});

// --- compaction a steer cut short ---------------------------------------------------------------

const compactionItem = async (ctx: ClaudeWorld) =>
  (await turns(ctx)).items.find((item) => item.type === "compaction")!;

step("Claude is compacting the conversation of {string}", async (ctx: ClaudeWorld) => {
  await openClaudeThread(ctx, "full-access");
  await addItem(ctx, "compaction", { driver: "claudeAgent", status: "running" });
});

// The MC ends the compaction as cancelled and titles it so (thread_runtime.ex).
step("the user steers {string} with a new message", async (ctx: ClaudeWorld) => {
  const item = await compactionItem(ctx);
  await setItem(ctx, item.id as string, {
    status: "cancelled",
    title: "Context compaction stopped",
  });
  await settleRun(ctx, "interrupted", 30);
});

step("the compaction reads {string}", async (ctx: ClaudeWorld, title: string) => {
  // The settled turn folds its work; opening the fold shows the compaction.
  const fold = linesOf(lastOf(ctx, "fold"))[0]!;
  if (fold.startsWith("▸ ")) await clickText(ctx, fold.slice(2));
  expect(await snapshot(ctx)).toContain(title);
});

step("no compaction failure or error is recorded", async (ctx: ClaudeWorld) => {
  const screen = await snapshot(ctx);
  expect(screen).not.toContain("compaction failed");
  expect(screen).not.toContain("API Error");
  expect((await turns(ctx)).items.some((item) => item.type === "error")).toBe(false);
});

// --- background subagents ---------------------------------------------------------------------

const BACKGROUND = {
  subagentId: "task-1",
  origin: "provider_native",
  driver: "claudeAgent",
  providerInstanceId: "claudeAgent",
  childThreadId: null,
  title: "Tax tests",
  prompt: "write the tax tests",
};

const subagentItem = async (ctx: ClaudeWorld) =>
  (await turns(ctx)).items.find((item) => item.type === "subagent")!;

const subagentRow = async (ctx: ClaudeWorld) =>
  (await snapshot(ctx)).split("\n").find((row) => row.includes("Tax tests")) ?? "";

step("a background subagent reported completion while waiting", async (ctx: ClaudeWorld) => {
  await openClaudeThread(ctx, "full-access");
  await addItem(ctx, "subagent", { ...BACKGROUND, status: "completed", result: "done" });
});

step(
  "Claude resumes it under its original task while the parent is idle",
  async (ctx: ClaudeWorld) => {
    await setItem(ctx, (await subagentItem(ctx)).id as string, {
      status: "running",
      result: null,
      progress: "Re-running the suite",
    });
  },
);

step(
  "the same subagent shows as running in the thread and lineage with live progress",
  async (ctx: ClaudeWorld) => {
    const row = await subagentRow(ctx);
    expect(row).toContain("Working");
    expect((await turns(ctx)).items.filter((item) => item.type === "subagent")).toHaveLength(1);
    expect(await snapshot(ctx)).toContain("Re-running the suite");
  },
);

step("it settles as that same subagent when it completes again", async (ctx: ClaudeWorld) => {
  await setItem(ctx, (await subagentItem(ctx)).id as string, {
    status: "completed",
    result: "all green",
  });
  expect((await turns(ctx)).items.filter((item) => item.type === "subagent")).toHaveLength(1);
  expect(await subagentRow(ctx)).not.toContain("Working");
});

step(
  "the MC releases a Claude session with background subagents still running",
  async (ctx: ClaudeWorld) => {
    await openClaudeThread(ctx, "full-access");
    await addItem(ctx, "subagent", { ...BACKGROUND, status: "running", result: null });
    // The MC ends the subagents it ran as interrupted (thread_runtime.ex).
    await setItem(ctx, (await subagentItem(ctx)).id as string, { status: "interrupted" });
  },
);

step("the thread shows those subagents as interrupted", async (ctx: ClaudeWorld) => {
  expect(await subagentRow(ctx)).toContain("Stopped");
});

// --- a draft above a question ------------------------------------------------------------------

step(
  "Claude has a Markdown draft the user needs to review during a turn",
  async (ctx: ClaudeWorld) => {
    await openClaudeThread(ctx, "full-access");
  },
);

step("Claude sends it with send_to_user before asking a question", async (ctx: ClaudeWorld) => {
  await addItem(ctx, "assistant_message", { text: "## Draft plan\n\nShip the fix on Friday." });
  await addItem(ctx, "user_input_request", {
    requestId: "request-q",
    status: "waiting",
    questions: [
      {
        id: "q1",
        header: "Plan",
        question: "Is this plan right?",
        options: ["Yes", "No"].map((label) => ({ label, description: label })),
      },
    ],
  });
});

step("the user sees the complete draft above the question", async (ctx: ClaudeWorld) => {
  const rows = (await snapshot(ctx)).split("\n");
  const draft = rows.findIndex((row) => row.includes("Ship the fix on Friday."));
  const question = rows.findIndex((row) => row.includes("Is this plan right?"));
  expect(draft).toBeGreaterThanOrEqual(0);
  expect(question).toBeGreaterThan(draft);
});
