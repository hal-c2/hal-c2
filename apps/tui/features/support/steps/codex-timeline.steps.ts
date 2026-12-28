// providers/codex.feature: what the terminal shows of Codex's own reports in a turn, an MCP
// server that did not start and the command a subagent runs. The fake MC holds what the real one
// writes (apps/server-ex/test/steps/providers/codex_timeline_steps.exs).
import { expect } from "bun:test";
import * as DateTime from "effect/DateTime";

import { step } from "../../steps.ts";
import { clickText } from "../threadUi.ts";
import { settle } from "../threadWorld.ts";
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
  type TurnWorld,
} from "../turnWorld.ts";
import { snapshot } from "../world.ts";

interface CodexTimelineWorld extends TurnWorld {
  childCommand?: string;
}

/** The timeline item with `text` on a line, once the turns the timeline folds are open. */
async function itemWith(ctx: TurnWorld, text: string) {
  for (const fold of itemsOf(ctx, "fold")) {
    const label = linesOf(fold)[0]!;
    if (label.startsWith("▸ ")) await clickText(ctx, label.slice(2));
  }
  await settle();
  const found = shownItems(ctx).find((item) => linesOf(item).some((line) => line.includes(text)));
  if (!found) {
    const shown = shownItems(ctx).map((item) => `${item.kind}: ${linesOf(item).join(" / ")}`);
    throw new Error(`the timeline shows no "${text}":\n${shown.join("\n")}`);
  }
  return found;
}

// --- An MCP server that does not start --------------------------------------------------------

const MCP_TITLE = "MCP server example_mcp failed to start";
const MCP_ERROR =
  "MCP client for `example_mcp` failed to start: handshaking with MCP server failed";

step(
  "a Codex thread starts a turn with a configured MCP server that fails to start",
  async (ctx: TurnWorld) => {
    await startRun(ctx, 10);
    await addItem(ctx, "system_notice", {
      title: MCP_TITLE,
      message: MCP_ERROR,
      status: "completed",
    });
  },
);

step(
  "the thread shows a notice naming the failed MCP server and its error",
  async (ctx: TurnWorld) => {
    const rows = linesOf(await itemWith(ctx, MCP_TITLE)).map((row) => row.trim());
    // The error reads whole under the notice's title, however wide the pane.
    expect(rows.join(" ")).toContain(MCP_ERROR);
    const screen = await snapshot(ctx);
    for (const row of rows) expect(screen).toContain(row);
  },
);

// --- The command a subagent runs --------------------------------------------------------------

const SUBAGENT = {
  origin: "provider_native",
  driver: "codex",
  providerInstanceId: "codex",
  childThreadId: null,
  title: "Run the tests",
  prompt: "Run the tests",
};

/** A Codex subagent `id` of the turn under way and its row, running `command`, as the MC has them. */
async function runningSubagent(ctx: TurnWorld, id: string, command: string) {
  const fixture = await turns(ctx);
  fixture.subagents.push({
    ...SUBAGENT,
    id,
    threadId: "t1",
    runId: currentRun(ctx),
    parentNodeId: "node-1",
    createdBy: "agent",
    providerThreadId: null,
    nativeTaskRef: null,
    model: null,
    status: "running",
    result: null,
    progress: command,
    startedAt: DateTime.makeUnsafe(new Date(NOW_MS - 5000)),
    completedAt: null,
    updatedAt: DateTime.makeUnsafe(new Date(NOW_MS)),
  });
  await addItem(ctx, "subagent", {
    ...SUBAGENT,
    id: `turn-item:subagent:${id}`,
    subagentId: id,
    status: "running",
    result: null,
    progress: command,
  });
}

/** The subagent ends: the MC takes the command off it and its row as it writes the end. */
async function endSubagent(ctx: TurnWorld, id: string, status: string, result: string | null) {
  const { subagents, items } = await turns(ctx);
  const row = `turn-item:subagent:${id}`;
  for (const entity of [
    subagents.find((entry) => entry.id === id)!,
    items.find((item) => item.id === row)!,
  ])
    delete entity.progress;
  Object.assign(
    subagents.find((entry) => entry.id === id)!,
    { status, result },
  );
  await setItem(ctx, row, { status, result });
}

const subagentRow = async (ctx: TurnWorld) =>
  linesOf(await itemWith(ctx, SUBAGENT.title)).find((line) => line.includes(SUBAGENT.title))!;

step(
  "Codex spawned a native subagent that is running {string}",
  async (ctx: CodexTimelineWorld, command: string) => {
    ctx.childCommand = command;
    await startRun(ctx, 10);
    await runningSubagent(ctx, "native-child-1", command);
  },
);

step(
  "the subagent row shows the child's current command progress",
  async (ctx: CodexTimelineWorld) => {
    const row = await subagentRow(ctx);
    expect(row).toContain("Working");
    expect(row).toEndWith(ctx.childCommand!);
    expect(await snapshot(ctx)).toContain(ctx.childCommand!);
  },
);

step(
  "when the child finishes or the thread reopens idle, the live command progress is cleared",
  async (ctx: CodexTimelineWorld) => {
    const command = ctx.childCommand!;
    // The child finishes: its answer takes the command's place.
    await endSubagent(ctx, "native-child-1", "completed", "green");
    expect(await subagentRow(ctx)).toEndWith("green");
    expect(await snapshot(ctx)).not.toContain(command);
    await settleRun(ctx, "completed", 5);

    // Another still ran as the MC stopped: the thread opened again, idle, shows no command.
    await startRun(ctx, 5);
    await runningSubagent(ctx, "native-child-2", command);
    expect(await snapshot(ctx)).toContain(command);
    await endSubagent(ctx, "native-child-2", "interrupted", null);
    await settleRun(ctx, "interrupted", 5);
    await itemWith(ctx, SUBAGENT.title);
    expect(shownItems(ctx).flatMap(linesOf).join("\n")).not.toContain(command);
    expect(await snapshot(ctx)).not.toContain(command);
  },
);
