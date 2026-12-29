// source-control/worktrees-and-setup-scripts.feature on the terminal client: what a setup script
// prints in the thread's "setup" terminal, a setup the first turn waits for, and a worktree made
// again from the branch's own remote. The MC runs the script and git (apps/server-ex/test/steps);
// the fakes play back what it sends, and the steps check what the client shows of it.
import { expect } from "bun:test";
import type { TerminalMetadataStreamEvent } from "@hal-c2/contracts";

import type { TuiTerminalState } from "../../../src/host/terminalState.ts";
import { step } from "../../steps.ts";
import { objectRows } from "../design.ts";
import {
  focusPanel,
  gitState,
  ready,
  scm,
  setCheckout,
  setDetail,
  vcsStatus,
} from "../gitWorld.ts";
import { listedRow } from "../threadUi.ts";
import { timelineText } from "../threadWorld.ts";
import { addItem, settleRun, startRun, sync, turns, type TurnWorld } from "../turnWorld.ts";
import { pressKey, resize, settle, snapshot, type World } from "../world.ts";
import { typeIntoPrompt } from "./composer.steps.ts";
import { openThread, type TerminalWorld } from "./terminal.steps.ts";

// --- What the script prints -------------------------------------------------------------------

// The bytes the MC's step prints: DEC's and xterm's cursor save and restore, a curly underline in
// a colour of its own (colon parameters), a private parameter, an intermediate byte.
const PRINTED =
  "\x1b7step 1 of 2\x1b8\x1b[s\x1b[u\r\n\x1b[4:3m\x1b[58:2::255:0:0mstep 2 of 2\x1b[59m\x1b[4:0m\r\n\x1b[>4;2m\x1b(Bdone\r\n";
const PROGRESS = ["step 1 of 2", "step 2 of 2", "done"];

const drawer = (ctx: World) => ctx.host!.state.get("terminal") as TuiTerminalState;

step(
  "a setup script uses cursor save and restore and curly underline formatting",
  async (ctx: TerminalWorld) => {
    await openThread(ctx);
    // The MC runs the script in a terminal of the thread's own.
    ctx.fake!.emitTerminalMetadata({
      type: "upsert",
      terminal: {
        threadId: "t1",
        terminalId: "setup",
        cwd: "/work/shop/cart",
        worktreePath: "/work/shop/cart",
        status: "running",
        hasRunningSubprocess: true,
      },
    } as unknown as TerminalMetadataStreamEvent);
    await settle(ctx);
  },
);

step("the user reads its output", async (ctx: TerminalWorld) => {
  await pressKey(ctx, "Ctrl+E");
  await settle(ctx);
  expect(drawer(ctx).tabs.map((tab) => tab.id)).toContain("setup");
  if (drawer(ctx).activeId !== "setup") {
    ctx.host!.dispatch("terminal.select", { id: "setup" });
    await settle(ctx);
  }
  const terminal = ctx.fake!.terminals.get("t1:setup")!;
  // A byte at a time: a sequence is cut wherever the script's writes end.
  for (const data of PRINTED) {
    terminal.emit({
      type: "output",
      threadId: "t1",
      terminalId: "setup",
      createdAt: "2026-07-13T00:00:00.000Z",
      data,
    } as never);
  }
  await settle(ctx);
});

step(
  "only the progress text appears without stray digits or formatting codes",
  async (ctx: TerminalWorld) => {
    const lines = drawer(ctx).lines.map((line) =>
      line.chunks
        .map((part) => part.text)
        .join("")
        .trimEnd(),
    );
    // The last is the shell's cursor.
    expect(lines.filter((line) => line !== "")).toEqual([...PROGRESS, "█"]);
    // The drawer as drawn: its tab strip, then the same three lines and nothing else.
    const drawn = (await objectRows(ctx, "drawer")).join("\n");
    for (const line of PROGRESS) expect(drawn).toContain(line);
    expect(drawn).not.toMatch(/\[|4:3|58:2|\(B|4;2/);
  },
);

// --- A setup the first turn waits for ----------------------------------------------------------

const conversation = (ctx: TurnWorld) => timelineText(ctx).join("\n");

step("the worktree uses Bash with a multiline command editor enabled", async (ctx: TurnWorld) => {
  // The shell is the MC's. The client sees a first run that waits for the setup.
  await startRun(ctx, 0, "preparing");
  const fixture = await turns(ctx);
  const run = fixture.runs[0]!;
  run.startedAt = null;
  await addItem(ctx, "command_execution", {
    id: `turn-item:workspace-preparation:${run.id}`,
    title: "Starting setup script",
    input: "Preparing workspace",
    status: "running",
  });
  expect(conversation(ctx)).toContain("Starting setup script");
  expect(conversation(ctx)).not.toContain("✓");
  expect(await snapshot(ctx)).toContain("Setting up");
});

step("its multiline setup script succeeds", async (ctx: TurnWorld) => {
  // The MC releases the run: the setup's item is done and the agent's turn begins.
  const fixture = await turns(ctx);
  const run = fixture.runs[0]!;
  Object.assign(fixture.items.at(-1)!, { status: "completed", completedAt: run.requestedAt });
  Object.assign(run, { status: "running", startedAt: run.requestedAt });
  await sync(ctx);
});

step("setup reports success and the waiting agent starts", async (ctx: TurnWorld) => {
  // Its line says it went well, and nothing says it still runs or failed.
  const screen = await snapshot(ctx);
  for (const text of [conversation(ctx), screen]) {
    expect(text).toContain("Starting setup script ✓");
    expect(text).not.toMatch(/Setting up|preparation failed/);
  }
  expect(screen).toContain("Working");
  await addItem(ctx, "assistant_message", { id: "answer-1", text: "Listed the files." });
  await settleRun(ctx, "completed", 5);
  expect(await snapshot(ctx)).toContain("Listed the files.");
});

// --- A worktree made again from a remote that is not "origin" -----------------------------------

const WORKTREE = "/work/shop/cart";
const BRANCH = "feature/cart";

step(
  "a thread's worktree and branch are gone and its only remote is {string}",
  async (ctx: World, remote: string) => {
    const { detail } = scm(ctx, { title: "Recover the cart" });
    setDetail(ctx, { ...detail, branch: BRANCH, worktreePath: WORKTREE } as never);
    // Nothing is left of the checkout to read.
    setCheckout(ctx, vcsStatus({ isRepo: false, refName: null, hasUpstream: false }));
    await ready(ctx);
    ctx.fake!.override("sendReply", async () => {
      // The MC makes the worktree again as the turn starts, and its watch of the folder reports it.
      setCheckout(
        ctx,
        vcsStatus({
          refName: BRANCH,
          hasPrimaryRemote: true,
          hasUpstream: true,
          upstreamRef: `${remote}/${BRANCH}`,
        }),
      );
    });
  },
);

step("the user restores the worktree", async (ctx: World) => {
  // A message to its thread does it.
  await typeIntoPrompt(ctx, "Carry on");
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

step("the branch starts at its pushed tip on {string}", async (ctx: World, remote: string) => {
  const sent = ctx.fake!.calls.filter((call) => call.method === "sendReply");
  expect(sent).toHaveLength(1);
  // The thread went with its own worktree and branch, which are what the MC makes again.
  expect(sent[0]!.args[0]).toMatchObject({ branch: BRANCH, worktreePath: WORKTREE });
  expect(gitState(ctx).branch).toBe(BRANCH);
  // Neither ahead nor behind, of the branch on that remote.
  const tip = `up to date with ${remote}/${BRANCH}`;
  // Room for the branch's whole name.
  await resize(ctx, 220);
  await focusPanel(ctx);
  expect(gitState(ctx).syncLine).toBe(tip);
  expect(await snapshot(ctx)).toContain(tip);
  expect(listedRow(ctx, "Recover the cart")).toBeDefined();
});
