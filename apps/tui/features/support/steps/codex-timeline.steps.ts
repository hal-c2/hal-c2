// providers/codex.feature: what the terminal shows of Codex's own reports in a turn, an MCP
// server that did not start and the command a subagent runs. The fake MC holds what the real one
// writes (apps/server-ex/test/steps/providers/codex_timeline_steps.exs).
import { expect } from "bun:test";
import * as DateTime from "effect/DateTime";

import { step } from "../../steps.ts";
import { chooseCommand, clickText } from "../threadUi.ts";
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
import { findObject, geometry, pressKey, settle as settled, snapshot } from "../world.ts";
import { PNG } from "./appearance.steps.ts";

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

// --- An image saved on a Windows MC -----------------------------------------------------------

const WINDOWS_SHOP = String.raw`C:\work\shop`;

/**
 * How the MC writes a saved image into the reply (server-ex codex/generated_images.ex embed/1):
 * a drive path with forward slashes, one on a share as a `file:` address.
 */
const embed = (path: string) => {
  const portable = path.replaceAll("\\", "/");
  return `![](<${portable.startsWith("//") ? `file:${portable}` : portable}>)`;
};

step("the MC runs on Windows", async (ctx: TurnWorld) => {
  ctx.hostOptions = { ...ctx.hostOptions, inlineImages: "direct", imageProtocol: "kitty" };
});

step("Codex saved a generated image at {string}", async (ctx: TurnWorld, written: string) => {
  // A table's cell reads the ledger's `\\` as one `\`, and a share's path starts with two.
  const path = written.startsWith("\\") ? `\\${written}` : written;
  const share = /^\\\\[^\\]+\\[^\\]+/.exec(path)?.[0];
  await turns(ctx);
  // The MC reads a share only for a project that is on it.
  const cwd = share ?? WINDOWS_SHOP;
  const shell = ctx.fake!.latestShell()!;
  ctx.fake!.emitShell({
    ...shell,
    projects: shell.projects.map((project) => ({ ...project, workspaceRoot: cwd })),
  });
  ctx.fake!.override("readFileBase64", async (from, asked) =>
    // Windows takes either slash; anything else names no file there.
    from === cwd && asked.replaceAll("/", "\\") === path
      ? { contents: Buffer.from(PNG).toString("base64"), byteLength: PNG.length, truncated: false }
      : null,
  );
  await startRun(ctx, 30);
  await addItem(ctx, "assistant_message", {
    id: "reply",
    text: `Here is your fox.\n\n${embed(path)}`,
  });
  await settleRun(ctx, "completed", 5);
});

step(
  "the user reads the reply on the desktop, the phone or the terminal",
  async (ctx: TurnWorld) => {
    // The reply names the picture by its file, which nothing has asked the MC for yet.
    const screen = await snapshot(ctx);
    expect(screen).toContain("fox.png");
    expect(screen).not.toContain("![](");
    expect(ctx.fake!.calls.filter((call) => call.method === "readFileBase64")).toEqual([]);
  },
);

step("the image loads", async (ctx: TurnWorld) => {
  const drawn = async () => {
    await settled(ctx);
    const { visible, width, height } = geometry(findObject(ctx, "fileViewerImage"));
    expect(visible).toBe(true);
    expect(Math.min(width, height)).toBeGreaterThan(1);
  };
  await clickText(ctx, "fox.png");
  await drawn();
  await pressKey(ctx, "Esc");
  await pressKey(ctx, "Esc");
  expect(ctx.host!.state.get("mode")).toBe("compose");
  // The same from the keyboard.
  await chooseCommand(ctx, "Open a file reference in $EDITOR…");
  await settled(ctx);
  await pressKey(ctx, "Enter");
  await drawn();
});
