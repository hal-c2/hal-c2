// terminal/*.feature: what the drawer does with a program's output (a history cut short, a
// colour query, a clear behind a full-screen program), where a terminal opens again, and an
// excerpt taken while a queued message is edited. The fake client plays the MC.
import { expect } from "bun:test";

import type { TuiComposerState } from "../../../src/host/composerState.ts";
import { TERMINAL_HISTORY_TAIL, type TuiTerminalState } from "../../../src/host/terminalState.ts";
import { step } from "../../steps.ts";
import { shell, thread } from "../fakeClient.ts";
import { chooseCommand } from "../threadUi.ts";
import { message, recorded } from "../threadWorld.ts";
import { paste, pressKey, settle, typeText, type World } from "../world.ts";
import { openDrawer, printToTerminal, type TerminalWorld } from "./terminal.steps.ts";

const terminal = (ctx: World) => ctx.host!.state.get("terminal") as TuiTerminalState;
const composer = (ctx: World) => ctx.host!.state.get("composer") as TuiComposerState;
const rows = (ctx: World) =>
  terminal(ctx).lines.map((line) => line.chunks.map((part) => part.text).join(""));
const screen = (ctx: World) => rows(ctx).join("\n");
const first = (ctx: World) => ctx.fake!.terminals.get("t1:term-1")!;

async function emit(ctx: World, event: Record<string, unknown>) {
  first(ctx).emit({ threadId: "t1", terminalId: "term-1", ...event } as never);
  await settle(ctx);
}

// --- What a replay shows ---------------------------------------------------------------------

/** The MC's history of the terminal, for the client that comes back to it. */
const kept = (ctx: TerminalWorld, history: string) => {
  ctx.history = { "term-1": history };
};

step(
  "the history limit cuts through a long window title command followed by {string}",
  async (ctx: TerminalWorld, after: string) => {
    await openDrawer(ctx);
    const title = "building the app ".repeat((2 * TERMINAL_HISTORY_TAIL) / 17);
    kept(ctx, `\x1b]0;${title}\x07${after}`);
  },
);

step(
  "the terminal prints an unfinished CSI followed by {string}",
  async (ctx: TerminalWorld, after: string) => {
    await openDrawer(ctx);
    // As it came, a byte at a time, and as the MC kept it.
    const output = `\x1b[31${after}`;
    for (const character of output) await printToTerminal(ctx, character);
    expect(screen(ctx)).toContain(after);
    kept(ctx, output);
  },
);

/** The connection drops and comes back; the client attaches anew and gets the history. */
async function reconnect(ctx: TerminalWorld) {
  ctx.fake!.emitConnection("reconnecting");
  ctx.fake!.emitConnection("connected");
  const history = ctx.history!["term-1"]!;
  await emit(ctx, { type: "snapshot", snapshot: { status: "running", pid: 1, history } });
}
step("the user reconnects to the terminal", reconnect);
step("the user reconnects to the session", reconnect);

step(
  "the replay shows {string} without exposing any of the title as output",
  (ctx: World, text: string) => {
    const shown = screen(ctx).replace("█", "").trim();
    // First, and by itself: bun takes minutes over the diff of a screenful of title.
    expect(shown).not.toContain("building the app");
    expect(shown).toBe(text);
  },
);

step("the replay includes {string}", (ctx: World, text: string) => {
  expect(screen(ctx)).toContain(text);
});

// --- Clearing behind a full-screen program -----------------------------------------------------

interface ProgramWorld extends TerminalWorld {
  before?: { readonly screen: string; readonly input: string[] };
}

/** What the program receives for an arrow key and a paste. */
async function inputOf(ctx: World): Promise<string[]> {
  const { writes } = first(ctx);
  const from = writes.length;
  await pressKey(ctx, "Up");
  await paste(ctx, "two\nlines");
  await settle(ctx);
  return writes.slice(from);
}

step(
  "a program uses the alternate screen and enhanced mouse and keyboard input",
  async (ctx: ProgramWorld) => {
    await openDrawer(ctx);
    await printToTerminal(ctx, "$ editor\r\n");
    // Application cursor keys, bracketed paste, SGR mouse reports.
    await printToTerminal(ctx, "\x1b[?1049h\x1b[?1h\x1b[?2004h\x1b[?1000h\x1b[?1006h");
    await printToTerminal(ctx, "\x1b[H\x1b[2JEDITOR\x1b[3;5Hsecond pane");
    ctx.before = { screen: screen(ctx), input: await inputOf(ctx) };
    expect(ctx.before.screen).toContain("second pane");
    expect(ctx.before.input).toEqual(["\x1bOA", "\x1b[200~two\nlines\x1b[201~"]);
  },
);

step("the user clears the terminal history", async (ctx: ProgramWorld) => {
  await chooseCommand(ctx, "Clear terminal");
  await settle(ctx);
  expect(recorded(ctx, "terminalClear")).toEqual([["t1", "term-1"]]);
  await emit(ctx, { type: "cleared" });
  if (ctx.host!.state.get("mode") !== "terminal") ctx.host!.dispatch("terminal.focus.toggle");
  await settle(ctx);
});

step(
  "the program keeps its screen and receives input in the same modes",
  async (ctx: ProgramWorld) => {
    expect({ screen: screen(ctx), input: await inputOf(ctx) }).toEqual(ctx.before!);
    // It draws on where it was, and the history is gone once it gives the screen back.
    await printToTerminal(ctx, "!");
    expect(rows(ctx)[2]).toContain("second pane!");
    await printToTerminal(ctx, "\x1b[?1049l");
    expect(screen(ctx)).not.toContain("editor");
  },
);

// --- Colour queries ------------------------------------------------------------------------------

step("the integrated terminal is shown in light mode", async (ctx: TerminalWorld) => {
  ctx.hostOptions = {
    ...ctx.hostOptions,
    outerColours: () => ({ text: null, background: [250, 250, 245], mode: "light" }),
  };
  await openDrawer(ctx);
});

step("a CLI in the terminal sends an OSC 11 background color query", async (ctx: TerminalWorld) => {
  await typeText(ctx, "cli");
  await settle(ctx);
  first(ctx).writes.length = 0;
  // Its output comes cut anywhere.
  for (const part of ["starting\x1b]1", "1;?", "\x1b", "\\"]) await printToTerminal(ctx, part);
});

step(
  "the terminal replies with the active light background color so the CLI picks readable light-mode colors",
  async (ctx: TerminalWorld) => {
    expect(first(ctx).writes).toEqual(["\x1b]11;rgb:fafa/fafa/f5f5\x1b\\"]);
    // Text is asked for the same way; coming back to it all asks nothing again.
    await printToTerminal(ctx, "\x1b]10;?\x07");
    expect(first(ctx).writes.slice(1)).toEqual(["\x1b]10;rgb:0000/0000/0000\x1b\\"]);
    kept(ctx, "starting\x1b]11;?\x1b\\\x1b]10;?\x07");
    await reconnect(ctx);
    expect(first(ctx).writes).toHaveLength(2);
  },
);

// --- A terminal whose thread moved on --------------------------------------------------------------

const CHECKOUT = "/workspace/project-one";
const WORKTREE = "/worktrees/feature";

step("a thread's terminal runs in the project's checkout", async (ctx: TerminalWorld) => {
  await openDrawer(ctx);
  expect(first(ctx).attach).toMatchObject({ cwd: CHECKOUT, worktreePath: null });
  ctx.fake!.emitTerminalMetadata({
    type: "snapshot",
    terminals: [
      {
        threadId: "t1",
        terminalId: "term-1",
        cwd: CHECKOUT,
        worktreePath: null,
        status: "running",
        hasRunningSubprocess: false,
      },
    ],
  } as never);
  await pressKey(ctx, "Ctrl+E");
  await settle(ctx);
  expect(terminal(ctx).open).toBe(false);
});

step("the thread has since moved to a worktree", async (ctx: TerminalWorld) => {
  const moved = { worktreePath: WORKTREE, branch: "feature" };
  ctx.fake!.emitShell(
    shell(shell().threads.map((row) => (row.id === "t1" ? { ...row, ...moved } : row)) as never),
  );
  ctx.fake!.emitThread({ ...thread(), ...moved });
  await settle(ctx);
});

step("the user opens that terminal again", async (ctx: TerminalWorld) => {
  await pressKey(ctx, "Ctrl+E");
  await settle(ctx);
});

step("it opens in the project's checkout", async (ctx: TerminalWorld) => {
  expect(first(ctx).attachCount).toBe(2);
  expect(first(ctx).attach).toMatchObject({ cwd: CHECKOUT, worktreePath: null });
  // Restarted, it is still there; a new terminal goes where the thread is now.
  ctx.host!.dispatch("terminal.restart");
  await settle(ctx);
  expect(recorded(ctx, "terminalRestart")).toEqual([
    [expect.objectContaining({ cwd: CHECKOUT, worktreePath: null })],
  ]);
  ctx.host!.dispatch("terminal.new");
  await settle(ctx);
  expect(ctx.fake!.terminals.get("t1:term-2")!.attach).toMatchObject({
    cwd: WORKTREE,
    worktreePath: WORKTREE,
  });
});

// --- An excerpt for a queued message -----------------------------------------------------------------

const QUEUED = "why does this fail?";
const FAILURE = "FAIL total adds tax: expected 10.50, got 10.51";

step("the user is editing a queued message in the thread composer", async (ctx: TerminalWorld) => {
  await openDrawer(ctx);
  ctx.fake!.emitThread({
    ...thread(),
    messages: [
      ...thread().messages,
      message("queued-a", "user", QUEUED, 6, {
        queued: { runId: "run-a", position: 1, held: false },
      } as never),
    ],
  });
  await printToTerminal(ctx, FAILURE);
  // The thread's own draft, which the edit stands in front of.
  ctx.host!.dispatch("composer.text.set", { text: "the draft" });
  ctx.host!.dispatch("composer.queue.edit", { runId: "run-a" });
  await settle(ctx);
  expect(composer(ctx).text).toBe(QUEUED);
});

step(
  "the user selects output in the terminal and chooses {string}",
  async (ctx: TerminalWorld, title: string) => {
    // Its name in the TUI's palette.
    expect(title).toBe("Add to chat");
    await chooseCommand(ctx, "Add terminal output to the prompt…");
    await settle(ctx);
    await pressKey(ctx, "Enter");
    await settle(ctx);
  },
);

step(
  "the terminal excerpt is inserted into the queued message being edited",
  async (ctx: TerminalWorld) => {
    expect(composer(ctx).text).toBe(QUEUED);
    expect(composer(ctx).contexts.map((chip) => chip.kind)).toEqual(["terminal"]);
    ctx.host!.dispatch("composer.submit");
    await settle(ctx);
    const saved = recorded(ctx, "editQueued");
    expect(saved).toHaveLength(1);
    expect(saved[0]!.slice(0, 2)).toEqual(["t1", "run-a"]);
    expect(JSON.stringify(saved[0])).toContain(FAILURE);
    expect(recorded(ctx, "sendReply")).toEqual([]);
    // The draft comes back as it was, without the excerpt.
    expect(composer(ctx).text).toBe("the draft");
    expect(composer(ctx).contexts).toHaveLength(0);
  },
);
