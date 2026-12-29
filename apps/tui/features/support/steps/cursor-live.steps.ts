// providers/cursor.feature, what Cursor is doing as the terminal shows it while it happens: a
// shell command's lines, and a Task subagent's own thread. The fake MC sends what
// cursor_steps.exs finds on the MC's streams.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { clickText, deferred, recorded, settle } from "../threadWorld.ts";
import {
  addCommand,
  addItem,
  setItem,
  settleRun,
  startRun,
  sync,
  type TurnWorld,
} from "../turnWorld.ts";
import { snapshot } from "../world.ts";
import {
  addClaudeSubagent,
  cardOf,
  openMember,
  ownThread,
  shownLines,
  subagentEnds,
} from "./subagent-states.steps.ts";
import { listChildThread } from "./timeline-subagents.steps.ts";

// --- a running shell command -------------------------------------------------------------------

interface PrintingWorld extends TurnWorld {
  /** Cursor prints `text` more, and the client has the call's output as it then is. */
  prints?: (text: string) => Promise<void>;
  /** The command exits, with no more to print. */
  exits?: () => Promise<void>;
}

/** The command's own lines on the screen, from top to bottom. */
const printed = async (ctx: TurnWorld) =>
  [...(await snapshot(ctx)).matchAll(/ {4}(step \d|warning: slow) /g)].map(([, line]) => line);

step(
  "Cursor runs a shell command that prints progress lines before exiting",
  async (ctx: PrintingWorld) => {
    await startRun(ctx);
    let output = "";
    let running = true;
    let fetched = deferred();
    ctx.fake!.override("getCommandOutput", async () => {
      fetched.resolve();
      return { output, running };
    });
    ctx.prints = async (text) => {
      output += text;
      fetched = deferred();
      // The MC says only how much there is; the client asks for the output itself, at once or
      // when its wait between two fetches is over.
      await setItem(ctx, "call-1", { outputSize: output.length });
      await fetched.promise;
      await settle();
    };
    ctx.exits = async () => {
      running = false;
      await setItem(ctx, "call-1", { status: "completed", exitCode: 0 });
      await settle();
    };
    await addCommand(ctx, 1, "running");
  },
);

step(
  "the thread shows the command's stdout and stderr lines as they arrive",
  async (ctx: PrintingWorld) => {
    const row = () => shownLines(ctx).find((line) => line.includes("bun test cart-1"));
    await clickText(ctx, "bun test cart-1");
    expect(await printed(ctx)).toEqual([]);
    await ctx.prints!("step 1\n");
    expect(await printed(ctx)).toEqual(["step 1"]);
    // What it writes to stderr stands where it came.
    await ctx.prints!("warning: slow\n");
    expect(await printed(ctx)).toEqual(["step 1", "warning: slow"]);
    expect(row()).toContain("Running");
    await ctx.prints!("step 2\n");
    expect(await printed(ctx)).toEqual(["step 1", "warning: slow", "step 2"]);
    expect(row()).toContain("Running");
    for (const asked of recorded(ctx, "getCommandOutput")) expect(asked).toEqual(["t1", "call-1"]);
    await ctx.exits!();
    expect(row()).not.toContain("Running");
    expect(await printed(ctx)).toEqual(["step 1", "warning: slow", "step 2"]);
  },
);

// --- a Task subagent's thread --------------------------------------------------------------------

const TASK = { id: "thread-claude-1", title: "Count the modules" };

interface TaskWorld extends TurnWorld {
  child?: TurnWorld;
}

step(
  "a running Cursor turn spawns a Task subagent and emits live taskUpdate deltas",
  async (ctx: TaskWorld) => {
    ctx.columns = 130;
    await listChildThread(ctx, [TASK]);
    await startRun(ctx, 60);
    await addClaudeSubagent(ctx, 1, TASK.title, {
      driver: "cursor",
      providerInstanceId: "cursor",
      model: "composer-2",
    });
    ctx.child = ownThread(ctx, TASK);
    await startRun(ctx.child, 50);
    await addItem(ctx.child, "assistant_message", { text: "Looking around." });
  },
);

step("the user opens the child thread while the Task is still running", async (ctx: TaskWorld) => {
  expect(cardOf(ctx, TASK.title)).toContain("Working");
  await openMember(ctx, TASK.title, ctx.child!);
});

step(
  "the child thread displays mid-flight thinking, tool calls, and assistant text live without duplicating them on completion",
  async (ctx: TaskWorld) => {
    const child = ctx.child!;
    // Below the way back to the parent, the prompt and the time.
    const work = () =>
      shownLines(ctx)
        .slice(3)
        .filter((line) => line && !line.startsWith("⧉ Copy"));
    const onScreen = async (texts: ReadonlyArray<string>) => {
      const screen = await snapshot(ctx);
      for (const text of texts) expect(screen.split(text)).toHaveLength(2);
    };
    expect(work()).toEqual(["Looking around."]);
    // It stays open: each thing the Task does joins what is on the screen.
    await addItem(child, "reasoning", {
      id: "thought",
      text: "Modules live",
      status: "running",
      streaming: true,
    });
    expect(work()).toEqual(["Looking around.", "✱ Thinking ⟳  Modules live"]);
    await setItem(child, "thought", {
      text: "Modules live in lib.",
      status: "completed",
      streaming: false,
    });
    await addItem(child, "file_search", { id: "search", pattern: "defmodule", status: "running" });
    const searching = "▤ Searched files ⟳ Running  defmodule";
    expect(work()).toEqual(["Looking around.", "• Modules live in lib.", searching]);
    await onScreen(work());
    await setItem(child, "search", { status: "completed", results: [{ fileName: "lib/a.ex" }] });
    // Its answer grows as Cursor writes it.
    await addItem(child, "assistant_message", { id: "answer", text: "There are", streaming: true });
    const searched = "▤ Searched files ✓  defmodule";
    expect(work()).toEqual(["Looking around.", searched, "There are"]);
    await setItem(child, "answer", { text: "There are three modules.", streaming: false });
    const all = ["Looking around.", searched, "There are three modules."];
    expect(work()).toEqual(all);
    // The Task ends, then the turn that started it: nothing is said twice.
    await settleRun(child, "completed", 50);
    await subagentEnds(ctx, 1, "completed", "There are three modules.");
    await settleRun(ctx, "completed", 60);
    await sync(child);
    expect(work()).toEqual(["▸ Worked for 50s", "There are three modules."]);
    await onScreen(work());
    await clickText(ctx, "Worked for 50s");
    await clickText(ctx, "Searched code 1 time");
    const unfolded = [
      "▾ Worked for 50s",
      "Looking around.",
      "▾ Searched code 1 time",
      "• Modules live in lib. ✓",
      searched,
      "There are three modules.",
    ];
    expect(work()).toEqual(unfolded);
    await onScreen(unfolded);
  },
);
