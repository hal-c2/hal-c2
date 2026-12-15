// features/providers/codex.feature's timeline scenarios on the terminal client.
// The fake MC holds the entities the real MC writes for them
// (apps/server-ex/test/steps/providers/codex_timeline_steps.exs); the steps read
// what the terminal shows.
import { expect } from "bun:test";
import * as DateTime from "effect/DateTime";

import { step } from "../../steps.ts";
import { findObject, pressKey, snapshot } from "../world.ts";
import { clickText, hostState, openThread, plain, recorded, settle } from "../threadWorld.ts";
import {
  addItem,
  currentRun,
  itemsOf,
  linesOf,
  NOW_MS,
  setItem,
  settleRun,
  shownItems,
  startRun,
  turns,
  type ShownLine,
  type TurnWorld,
} from "../turnWorld.ts";

export interface CodexWorld extends TurnWorld {
  /** The turn item a scenario follows, and the label its row reads. */
  followed?: string;
  followedLabel?: string;
  hookReason?: string;
  pendingHook?: string;
  childCommand?: string;
  questionId?: string;
}

/** Every line the timeline shows, in order. */
const timelineLines = (ctx: TurnWorld): ShownLine[] =>
  shownItems(ctx).flatMap((item) => item.lines);

/**
 * The line naming `text`, as plain text, once the user has opened every turn
 * the timeline folds away; fails with what the timeline shows.
 */
async function lineWith(ctx: TurnWorld, text: string): Promise<string> {
  for (const fold of itemsOf(ctx, "fold")) {
    const label = linesOf(fold)[0]!;
    // A long fold label wraps across screen rows; its start names it.
    if (label.startsWith("▸ ")) await clickText(ctx, label.slice(2, 18));
  }
  await settle();
  const found = timelineLines(ctx).find((line) => plain(line.text).includes(text));
  if (!found) {
    const shown = shownItems(ctx)
      .map((item) => `${item.kind}: ${linesOf(item).join(" / ")}`)
      .join("\n");
    throw new Error(`the timeline shows no "${text}":\n${shown}`);
  }
  return plain(found.text);
}

/**
 * Whether the screen shows `text`, which a narrow pane may wrap across rows (with
 * the sidebar's rows between): its words, in order.
 */
const screenShows = (screen: string, text: string) =>
  new RegExp(
    text
      .split(/\s+/)
      .map((word) => word.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"))
      .join("[\\s\\S]*?"),
  ).test(screen);

/** Whether any line of the timeline names `text`. */
const showsText = (ctx: TurnWorld, text: string) =>
  timelineLines(ctx).some((line) => plain(line.text).includes(text));

/** Stop the latest run as the MC does: the open items with it, then the run. */
async function endTurn(ctx: TurnWorld, status: "completed" | "failed" | "interrupted") {
  const fixture = await turns(ctx);
  const run = currentRun(ctx);
  const open = fixture.items.filter(
    (item) => item.runId === run && ["running", "pending", "waiting"].includes(String(item.status)),
  );
  // An unfinished web search is cancelled by a turn that completes (thread_runtime.ex).
  for (const item of open) {
    const settled = status === "completed" && item.type === "web_search" ? "cancelled" : status;
    await setItem(ctx, String(item.id), { status: settled });
  }
  await settleRun(ctx, status, 5);
}

// --- a patch over several files ---------------------------------------------------------

const PATCH_DIFF = [
  "diff --git a/a.ts b/a.ts",
  "--- a/a.ts",
  "+++ b/a.ts",
  "@@ -1 +1 @@",
  "-export const a = 1;",
  "+export const a = 2;",
  "diff --git a/b.ts b/b.ts",
  "new file mode 100644",
  "--- /dev/null",
  "+++ b/b.ts",
  "@@ -0,0 +1 @@",
  "+export const b = 1;",
  "diff --git a/e.ts b/e.ts",
  "deleted file mode 100644",
  "--- a/e.ts",
  "+++ /dev/null",
  "@@ -1 +0,0 @@",
  "-export const e = 1;",
  "diff --git a/c.ts b/d.ts",
  "similarity index 100%",
  "rename from c.ts",
  "rename to d.ts",
].join("\n");

step(
  "Codex applies one patch that edits {string}, adds {string}, deletes {string} and renames {string} to {string}",
  async (
    ctx: CodexWorld,
    edited: string,
    added: string,
    deleted: string,
    from: string,
    to: string,
  ) => {
    await startRun(ctx, 10);
    ctx.followed = await addItem(ctx, "file_change", {
      fileName: edited,
      diffStr: PATCH_DIFF,
      changes: [
        { operation: "update", path: edited },
        { operation: "add", path: added },
        { operation: "delete", path: deleted },
        { operation: "update", path: to, oldPath: from },
      ],
    });
  },
);

step(
  "the change in the timeline lists {string}, {string}, {string} and {string}",
  async (ctx: CodexWorld, ...files: string[]) => {
    const screen = await snapshot(ctx);
    for (const file of files) {
      await lineWith(ctx, file);
      expect(screen).toContain(file);
    }
  },
);

step("the rename shows it came from {string}", async (ctx: CodexWorld, from: string) => {
  const line = await lineWith(ctx, `← ${from}`);
  expect(line).toContain(`d.ts ← ${from}`);
  expect(await snapshot(ctx)).toContain(`d.ts ← ${from}`);
});

step("the change shows every file's diff", async (ctx: CodexWorld) => {
  await clickText(ctx, "Changed 4 files");
  await settle();
  const diff = hostState(ctx, "diff");
  expect(diff).toMatchObject({ open: true });
  expect(diff.files.map((file: { path: string }) => file.path)).toEqual([
    "a.ts",
    "b.ts",
    "e.ts",
    "d.ts",
  ]);
  const screen = await snapshot(ctx);
  for (const path of ["a.ts", "b.ts", "e.ts", "d.ts"]) {
    expect(findObject(ctx, `diffBody-${path}`).get("visible")).toBe(true);
    expect(screen).toContain(path);
  }
});

// --- a compaction Codex never finished ---------------------------------------------------

step(
  "Codex started compacting the thread and never reported the compaction finished",
  async (ctx: CodexWorld) => {
    await startRun(ctx, 10);
    ctx.followed = await addItem(ctx, "compaction", { status: "running" });
    ctx.followedLabel = "Context compacted";
  },
);

step("the turn is stopped by the user", (ctx: CodexWorld) => endTurn(ctx, "interrupted"));
step("the turn fails", (ctx: CodexWorld) => endTurn(ctx, "failed"));
step("the turn ends", (ctx: CodexWorld) => endTurn(ctx, "completed"));

step("the compaction no longer reads as running", async (ctx: CodexWorld) => {
  const row = await lineWith(ctx, "Context compacted");
  expect(row).not.toContain("Running");
  expect(hostState(ctx, "timeline").working).toBeNull();
});

/**
 * "it reads …" for the row a Codex scenario follows (timeline-tool-calls.steps.ts
 * owns the step): the row's status word, as the terminal draws it.
 */
export async function followedRowReads(ctx: CodexWorld, text: string): Promise<void> {
  const row = await lineWith(ctx, ctx.followedLabel!);
  expect(row).toContain(`${text}`);
  expect(await snapshot(ctx)).toContain(row.trim());
}

// --- a turn a Codex hook stopped ---------------------------------------------------------

/** The MC's interrupt result for a hook's stop (turn_writer.ex, thread_runtime.ex hook_stop_reason). */
async function hookStops(ctx: CodexWorld, event: string, reason: string) {
  ctx.hookReason = `${event} hook (project): ${reason}`;
  await addItem(ctx, "run_interrupt_result", {
    id: `turn-item:run:${currentRun(ctx)}:signal:interrupt-result`,
    title: "Interrupted",
    status: "interrupted",
    message: ctx.hookReason,
  });
  await endTurn(ctx, "interrupted");
}

step(
  "a Codex hook stops the running turn with the reason {string}",
  async (ctx: CodexWorld, reason: string) => {
    await startRun(ctx, 10);
    await addItem(ctx, "command_execution", { status: "running", input: "bun test" });
    ctx.pendingHook = reason;
  },
);

step("Codex ends the turn as interrupted", (ctx: CodexWorld) =>
  hookStops(ctx, "preCompact", ctx.pendingHook!),
);

step("the turn reads as stopped with {string}", async (ctx: CodexWorld, reason: string) => {
  expect(hostState(ctx, "timeline").working).toBeNull();
  const row = await lineWith(ctx, reason);
  expect(row).toContain("preCompact hook");
  const screen = await snapshot(ctx);
  expect(screenShows(screen, `preCompact hook (project): ${reason}`)).toBe(true);
  expect(screen).toMatch(/stopped/i);
});

step("a Codex hook with an unfamiliar event name stops a run", async (ctx: CodexWorld) => {
  await startRun(ctx, 10);
  await addItem(ctx, "command_execution", { status: "running", input: "bun test" });
  await hookStops(ctx, "preModelRequest", "Budget exhausted");
});

step("the user sees the hook's stop reason", async (ctx: CodexWorld) => {
  const screen = await snapshot(ctx);
  expect(await lineWith(ctx, "Budget exhausted")).toContain("preModelRequest hook");
  expect(screenShows(screen, "preModelRequest hook (project): Budget exhausted")).toBe(true);
});

// --- an MCP server that fails to start ----------------------------------------------------

step(
  "a Codex thread starts a turn with a configured MCP server that fails to start",
  async (ctx: CodexWorld) => {
    await startRun(ctx, 10);
    await addItem(ctx, "system_notice", {
      title: "MCP server example_mcp failed to start",
      message: "MCP client for `example_mcp` failed to start: handshaking with MCP server failed",
      status: "completed",
    });
  },
);

step(
  "the thread shows a notice naming the failed MCP server and its error",
  async (ctx: CodexWorld) => {
    await lineWith(ctx, "MCP server example_mcp failed to start");
    // The error reads in full under the notice's title.
    const notice = shownItems(ctx).find((item) =>
      linesOf(item).some((line) => line.includes("MCP server example_mcp failed to start")),
    )!;
    const error =
      "MCP client for `example_mcp` failed to start: handshaking with MCP server failed";
    expect(
      linesOf(notice)
        .map((line) => line.trim())
        .join(" "),
    ).toContain(error);
    const screen = await snapshot(ctx);
    expect(screen).toContain("example_mcp failed to start");
    expect(screenShows(screen, error)).toBe(true);
  },
);

// --- a native subagent's live command -----------------------------------------------------

const NATIVE_CHILD = "native-child-1";

/** The subagent and its row as the MC writes them, with `fields` on both. */
async function nativeSubagent(ctx: CodexWorld, fields: Record<string, unknown>) {
  const fixture = await turns(ctx);
  const entity = {
    id: NATIVE_CHILD,
    threadId: "t1",
    runId: currentRun(ctx),
    parentNodeId: "node-1",
    origin: "provider_native",
    createdBy: "agent",
    driver: "codex",
    providerInstanceId: "codex",
    providerThreadId: NATIVE_CHILD,
    childThreadId: null,
    nativeTaskRef: NATIVE_CHILD,
    prompt: "Run the tests",
    title: "Run the tests",
    model: null,
    status: "running",
    result: null,
    progress: null,
    startedAt: DateTime.makeUnsafe(new Date(NOW_MS - 5000)),
    completedAt: null,
    updatedAt: DateTime.makeUnsafe(new Date(NOW_MS)),
    ...fields,
  };
  const index = fixture.subagents.findIndex((entry) => entry.id === NATIVE_CHILD);
  if (index >= 0) fixture.subagents[index] = { ...fixture.subagents[index], ...entity };
  else fixture.subagents.push(entity);
  const row = `turn-item:subagent:${NATIVE_CHILD}`;
  if (fixture.items.some((item) => item.id === row)) return setItem(ctx, row, fields);
  await addItem(ctx, "subagent", {
    id: row,
    subagentId: NATIVE_CHILD,
    origin: "provider_native",
    driver: "codex",
    providerInstanceId: "codex",
    childThreadId: null,
    title: "Run the tests",
    prompt: "Run the tests",
    result: null,
    progress: null,
    status: "running",
    ...fields,
  });
}

const subagentRow = (ctx: CodexWorld) => lineWith(ctx, "Run the tests");

step(
  "Codex spawned a native subagent that is running {string}",
  async (ctx: CodexWorld, command: string) => {
    ctx.childCommand = command;
    await startRun(ctx, 10);
    await nativeSubagent(ctx, { progress: command });
  },
);

step("the subagent row shows the child's current command progress", async (ctx: CodexWorld) => {
  // The row reads the child's command while it runs, not the prompt it was given.
  const row = await lineWith(ctx, ctx.childCommand!);
  expect(row).toContain("Working");
  expect(await snapshot(ctx)).toContain(ctx.childCommand!);
});

step(
  "when the child finishes or the thread reopens idle, the live command progress is cleared",
  async (ctx: CodexWorld) => {
    const command = ctx.childCommand!;
    // The child finishes: its answer replaces the command.
    await nativeSubagent(ctx, { status: "completed", progress: null, result: "green" });
    expect(showsText(ctx, command)).toBe(false);
    expect(await snapshot(ctx)).not.toContain(command);
    // Another child still ran when the MC stopped; the thread reopened idle clears it.
    await endTurn(ctx, "completed");
    await startRun(ctx, 5);
    const fixture = await turns(ctx);
    fixture.subagents.length = 0;
    fixture.items.splice(
      fixture.items.findIndex((item) => item.id === `turn-item:subagent:${NATIVE_CHILD}`),
      1,
    );
    await nativeSubagent(ctx, { progress: command });
    expect(await subagentRow(ctx)).toContain(command);
    await endTurn(ctx, "interrupted");
    await nativeSubagent(ctx, { status: "interrupted", progress: null });
    expect(showsText(ctx, command)).toBe(false);
    expect(await snapshot(ctx)).not.toContain(command);
  },
);

// --- a question under Codex's own identifier ----------------------------------------------

step("Codex asks a question with the identifier {string}", async (ctx: CodexWorld, id: string) => {
  ctx.questionId = id;
  await startRun(ctx, 10);
  // Options as Codex sends them, with the description the MC fills in.
  await addItem(ctx, "user_input_request", {
    requestId: "request-1",
    status: "waiting",
    questions: [
      {
        id,
        header: "Pick",
        question: "Which one?",
        options: ["Red", "Blue"].map((label) => ({ label, description: label })),
      },
    ],
  });
});

step("the user submits an answer", async (ctx: CodexWorld) => {
  expect(await snapshot(ctx)).toContain("Which one?");
  expect(hostState(ctx, "mode")).toBe("userInput");
  await pressKey(ctx, "Enter");
  await settle();
});

step(
  "Codex receives the answer under {string} including the spaces",
  (ctx: CodexWorld, id: string) => {
    expect(recorded(ctx, "respondUserInput")).toEqual([["t1", "request-1", { [id]: "Red" }]]);
  },
);

// --- a search the turn left unfinished ----------------------------------------------------

step("Codex started a web search but never reported its outcome", async (ctx: CodexWorld) => {
  await startRun(ctx, 10);
  await addItem(ctx, "web_search", { status: "running", patterns: ["tax rates 1"] });
});

/** The search row of the turn that searched `pattern`. */
const searchRow = (ctx: CodexWorld, pattern: string) => lineWith(ctx, pattern);

step(
  "the search is cancelled on success and otherwise shares the turn's failed or interrupted status",
  async (ctx: CodexWorld) => {
    expect(await searchRow(ctx, "tax rates 1")).toContain("Cancelled");
    const endings = [
      ["failed", "Failed"],
      ["interrupted", "Stopped"],
    ] as const;
    for (const [index, [ending, label]] of endings.entries()) {
      const pattern = `tax rates ${index + 2}`;
      await startRun(ctx, 5);
      await addItem(ctx, "web_search", { status: "running", patterns: [pattern] });
      expect(await searchRow(ctx, pattern)).toContain("Running");
      await endTurn(ctx, ending);
      expect(await searchRow(ctx, pattern)).toContain(label);
      expect(await searchRow(ctx, pattern)).not.toContain("Running");
    }
    expect(hostState(ctx, "timeline").working).toBeNull();
  },
);

// --- an image a tool returns -----------------------------------------------------------------

const TOOL_IMAGE_LINK = "http://mc.test/a/tool.png";

// The MC saves the tool's data address as a thread attachment and leaves an image
// block naming it in the output (apps/server-ex/lib/hal_c2/codex/tool_images.ex).
step("a Codex tool call returns an image as embedded image data", async (ctx: CodexWorld) => {
  await openThread(ctx, undefined, {
    getAttachmentUrl: async (id) => (id === "att-tool-image" ? TOOL_IMAGE_LINK : null),
  });
  await startRun(ctx, 10);
  await addItem(ctx, "dynamic_tool", {
    toolName: "screenshot",
    input: { window: "main" },
    output: [
      { type: "inputText", text: "The main window." },
      {
        type: "image",
        id: "att-tool-image",
        name: "tool-image",
        mimeType: "image/png",
        sizeBytes: 2048,
      },
    ],
  });
  await endTurn(ctx, "completed");
});

step("the user expands the tool call", async (ctx: CodexWorld) => {
  await lineWith(ctx, "screenshot");
  await clickText(ctx, "screenshot");
  await settle();
});

step("the image is shown", async (ctx: CodexWorld) => {
  const image = await lineWith(ctx, "tool-image · 2 KB");
  expect(image).toContain(TOOL_IMAGE_LINK);
  expect(await lineWith(ctx, "The main window.")).toBeTruthy();
  expect(recorded(ctx, "getAttachmentUrl")).toContainEqual(["att-tool-image"]);
  expect(await snapshot(ctx)).toContain("tool-image · 2 KB");
});

step("no image data text is shown", async (ctx: CodexWorld) => {
  const screen = await snapshot(ctx);
  expect(screen).not.toMatch(/data:image|base64|"type"/);
  expect(timelineLines(ctx).some((line) => /data:image|base64/.test(plain(line.text)))).toBe(false);
});
