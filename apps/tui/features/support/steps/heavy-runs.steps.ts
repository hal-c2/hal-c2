// threads/heavy-runs.feature: the MC marks a thread whose agent, with everything it started,
// uses a lot (`heavyUse` on its row, HalC2.RunUse), and the client says so and offers the stop.
// The fake MC ends what it is asked to end as the real one does: `run.force-stop` or
// `provider-session.detach` leaves the run interrupted, nothing running, and no mark.
import { expect } from "bun:test";

import type { OrchestrationV2HeavyUse } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import { presentTuiThreadShell } from "../../../src/orchestrationV2Adapter.ts";
import { hostState, recorded, settle, shownText } from "../threadWorld.ts";
import { clickText, listedRow, openMenu, openWorking, palette, selectThread } from "../threadUi.ts";
import { currentRun, mcThreadRow, settleRun, startRun, type TurnWorld } from "../turnWorld.ts";
import { findObject, geometry, pressKey, snapshot, typeText } from "../world.ts";
import { objectRows } from "../design.ts";
import { callsTo, typeIntoPrompt } from "./composer.steps.ts";
import { chooseInPicker, runPaletteCommand } from "./controls.steps.ts";
import { chooseRow, mc, pageText, sectionState } from "../settingsWorld.ts";

interface HeavyWorld extends TurnWorld {
  heavy?: OrchestrationV2HeavyUse | undefined;
}

const GB = 1024 ** 3;
const OTHER = "Tax rounding";
const title = (ctx: HeavyWorld) => ctx.thread!.title;

/** The thread's row as the MC has it now, beside another thread's. */
async function pushRow(ctx: HeavyWorld): Promise<void> {
  const status = ctx.turns!.runs.at(-1)!.status;
  const row = presentTuiThreadShell(
    mcThreadRow(ctx, {
      ...(status === "running" ? {} : { activeRunId: null, activityRunStatus: null }),
      ...(ctx.heavy ? { heavyUse: ctx.heavy } : {}),
    }),
  );
  const shell = ctx.fake!.latestShell();
  ctx.fake!.emitShell({
    ...shell,
    threads: [row, { ...row, id: "t2", title: OTHER, heavyUse: undefined }],
  } as unknown as typeof shell);
  await settle();
}

/** The MC ended the agent and all it started: the run is over and nothing uses a lot. */
const mcEnds = (ctx: HeavyWorld) => async () => {
  delete ctx.heavy;
  if (ctx.turns!.runs.at(-1)!.status === "running") await settleRun(ctx, "interrupted", 40);
  await pushRow(ctx);
};

step("{string} is marked as using a lot of memory", async (ctx: HeavyWorld, id: string) => {
  await startRun(ctx, 30);
  expect(ctx.thread!.id as string).toBe(id);
  ctx.heavy = { memory: { used: 12.4 * GB, total: 16 * GB } };
  ctx.fake!.override("forceStop", mcEnds(ctx));
  ctx.fake!.override("stopSession", mcEnds(ctx));
  await pushRow(ctx);
});

// --- the processes of each thread ---------------------------------------------------------------

const processEntry = (pid: number, command: string, cpuPercent: number, threadId?: string) => ({
  pid,
  startTimeMs: 1_767_225_600_000 + pid,
  cpuPercent,
  rssBytes: 100 * 1024 ** 2,
  elapsed: "00:42",
  command,
  ...(threadId === undefined ? {} : { threadId }),
});

step("the user opens the process diagnostics", async (ctx: HeavyWorld) => {
  const processes = [
    processEntry(4000, "beam.smp", 9),
    processEntry(4102, "codex app-server", 5, "t1"),
    processEntry(4103, "/bin/zsh -l", 4, "t2"),
    processEntry(4104, "bun test --watch", 3, "t1"),
  ];
  mc(ctx).on("server.getProcessDiagnostics", () => ({
    serverPid: 4000,
    processCount: processes.length,
    totalRssBytes: 400 * 1024 ** 2,
    totalCpuPercent: 21,
    processes,
  }));
  await runPaletteCommand(ctx, "Diagnostics");
  expect(sectionState(ctx).id).toBe("diagnostics");
});

step(
  "the agent of {string} and the processes it started are listed under {string}",
  async (ctx: HeavyWorld) => {
    const rows = sectionState(ctx).lines.map((line) => line.trimEnd());
    const from = rows.findIndex((line) => line.includes("4000"));
    expect(rows.slice(from, from + 6).map((line) => line.replace(/\s+/g, " ").trim())).toEqual([
      expect.stringMatching(/4000 .*beam\.smp$/),
      `${title(ctx)} 2 processes · 8.0% · 200 MB`,
      expect.stringMatching(/^4102 .*codex app-server$/),
      expect.stringMatching(/^4104 .*bun test --watch$/),
      `${OTHER} 1 process · 4.0% · 100 MB`,
      expect.stringMatching(/^4103 .*zsh -l$/),
    ]);
    // One that is no thread's says nothing of any.
    await chooseRow(ctx, "beam.smp");
    expect(pageText(ctx)).toContain("Process 4000");
    expect(pageText(ctx)).not.toContain("Open ");
    await pressKey(ctx, "Escape");
    // And each opens its thread, from its own page too.
    await selectThread(ctx, OTHER);
    await runPaletteCommand(ctx, "Diagnostics");
    await chooseRow(ctx, "codex app-server");
    await chooseRow(ctx, `Open ${title(ctx)}`);
    expect(hostState(ctx, "settingsSection").open).toBe(false);
    expect(hostState(ctx, "sidebar").activeThreadKey).toBe(listedRow(ctx, title(ctx))!.key);
  },
);

/** Click the Working shelf's header, which closes it when it is open. */
const pressSection = (ctx: HeavyWorld) => clickText(ctx, "▾ Working");

const listed = async (ctx: HeavyWorld): Promise<string> => {
  await snapshot(ctx);
  return listedRow(ctx, title(ctx))!.lines.map(shownText).join("\n");
};

step("the thread list shows that {string} is using a lot of memory", async (ctx: HeavyWorld) => {
  expect(await listed(ctx)).toContain("a lot of memory");
  expect((await objectRows(ctx, "sidebarList")).join("\n")).toContain("a lot of memory");
  // Its own row only, and a closed shelf says what it hides.
  await selectThread(ctx, OTHER);
  await pressSection(ctx);
  expect((await objectRows(ctx, "sidebarList")).join("\n")).toContain("Working (2) 1 uses a lot");
  await openWorking(ctx);
  expect(listedRow(ctx, OTHER)!.lines.map(shownText).join("\n")).not.toContain("a lot");
});

step("the mark on {string} is cleared", async (ctx: HeavyWorld) => {
  // A stop clears it on the MC; else the thread calms down on its own.
  if (ctx.heavy) {
    delete ctx.heavy;
    await pushRow(ctx);
  }
  expect(hostState(ctx, "heavyUse")).toBeNull();
  expect(await snapshot(ctx)).not.toContain("a lot of memory");
});

step("the thread list no longer does", async (ctx: HeavyWorld) => {
  expect(await listed(ctx)).not.toContain("a lot");
  expect(await snapshot(ctx)).not.toContain("a lot of memory");
});

step("{string} has a running turn", async (ctx: HeavyWorld) => {
  expect(ctx.fake!.latestShell().threads[0]!.session?.activeTurnId as string).toBe(currentRun(ctx));
});

step("{string} is idle with a dev server still going", async (ctx: HeavyWorld) => {
  await settleRun(ctx, "completed", 20);
  await pushRow(ctx);
});

/** `the user opens "t1"` (files.steps.ts): away from it first, so it is opened anew. */
export function heavyThreadOpener(ctx: HeavyWorld, id: string): (() => Promise<void>) | null {
  if (!ctx.heavy || ctx.thread?.id !== id) return null;
  return async () => {
    await selectThread(ctx, OTHER);
    expect(headerShown(ctx)).toBe(false);
    await selectThread(ctx, title(ctx));
  };
}

const headerShown = (ctx: HeavyWorld) => geometry(findObject(ctx, "heavyUse")).visible;
const headerLine = async (ctx: HeavyWorld) => (await objectRows(ctx, "heavyUse")).join(" ");

step("it says the run is using a lot of memory, and how much", async (ctx: HeavyWorld) => {
  await snapshot(ctx);
  expect(await headerLine(ctx)).toContain("Using a lot of memory: 12.4 GB of 16.0 GB");
});

step("it offers {string}", async (ctx: HeavyWorld, stop: string) => {
  expect(await headerLine(ctx)).toContain(`[${stop} ^X h]`);
  // The thread's own menu in the list offers the same.
  const menu = await openMenu(ctx, title(ctx));
  expect(menu.items.map((item) => item.label)).toContain(`${stop}…`);
  await pressKey(ctx, "Esc");
  // And it is the stop that works in this state, asked for first.
  await clickText(ctx, `[${stop}`);
  expect(await snapshot(ctx)).toContain(`${stop}: ${title(ctx)} uses a lot of memory`);
  await chooseInPicker(ctx, stop);
  const running = stop === "Force stop";
  expect(recorded(ctx, "forceStop")).toEqual(running ? [["t1", currentRun(ctx)]] : []);
  expect(recorded(ctx, "stopSession")).toEqual(running ? [] : [["t1"]]);
});

step(
  "the user stops the run of {string} from where it is shown",
  async (ctx: HeavyWorld, id: string) => {
    expect(ctx.thread!.id as string).toBe(id);
    await clickText(ctx, "[Force stop");
    // Nothing ends before the user confirms, knowing what ends.
    const shown = await snapshot(ctx);
    expect(recorded(ctx, "forceStop")).toEqual([]);
    expect(shown).toContain("a dev server");
    await chooseInPicker(ctx, "Force stop");
  },
);

step("the agent of {string} and everything it started end", async (ctx: HeavyWorld) => {
  // The MC's stop, which ends them all, and only of that run.
  expect(recorded(ctx, "forceStop")).toEqual([["t1", "run-1"]]);
  expect(recorded(ctx, "stopSession")).toEqual([]);
  expect(hostState(ctx, "timeline").working).toBeNull();
});

step(
  "the next message to {string} resumes its conversation in a fresh session",
  async (ctx: HeavyWorld, id: string) => {
    await typeIntoPrompt(ctx, "Add shipping too");
    await pressKey(ctx, "Enter");
    await settle();
    const sent = callsTo(ctx, "sendReply");
    expect(sent).toHaveLength(1);
    expect(sent[0]!.args[0]).toMatchObject({ id });
    expect(sent[0]!.args[1]).toBe("Add shipping too");
    // Resumed, not started over: nothing asks for a session without the conversation.
    expect(sent[0]!.args[8]).not.toBe(true);
  },
);

step(
  "the user looks for {string} in the command palette while {string} is open",
  async (ctx: HeavyWorld, query: string, id: string) => {
    expect(hostState(ctx, "timeline").kind).not.toBe("none");
    expect(ctx.thread!.id as string).toBe(id);
    await pressKey(ctx, "Ctrl+K");
    await typeText(ctx, query);
    await settle();
  },
);

step(
  "it offers to stop the run of {string} that is using a lot of memory",
  async (ctx: HeavyWorld) => {
    const command = palette(ctx).commands.find(({ title }) => title.includes("a lot of memory"));
    expect(command?.title).toBe("Force stop: it uses a lot of memory");
    expect(await snapshot(ctx)).toContain("Force stop: it uses a lot of memory");
    const down = palette(ctx).commands.findIndex(({ id }) => id === command!.id);
    for (let i = palette(ctx).index; i < down; i += 1) await pressKey(ctx, "Down");
    await pressKey(ctx, "Enter");
    await settle();
    await chooseInPicker(ctx, "Force stop");
    expect(recorded(ctx, "forceStop")).toEqual([["t1", currentRun(ctx)]]);
  },
);
