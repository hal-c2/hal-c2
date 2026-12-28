// timeline/runs-and-queue.feature: what the thread says about runs that is only true with
// the MC's newest word. Resume while a request waits is read off the projection the MC
// streams (turnWorld.ts); a Stop that finds the work already ended, and a queued run that
// starts in a thread loaded from a recent turn on, go through the real client on a fake MC
// (streamSyncWorld.ts).
import { expect } from "bun:test";

import type { TimelineState } from "../../../src/host/timelineState.ts";
import { step } from "../../steps.ts";
import { objectRows } from "../design.ts";
import { synced, threadRows, type SyncWorld } from "../streamSyncWorld.ts";
import { clickText, palette } from "../threadUi.ts";
import { recorded, timelineText } from "../threadWorld.ts";
import {
  addCommand,
  addItem,
  currentRun,
  itemsOf,
  linesOf,
  NOW_MS,
  setItem,
  setRequest,
  settleRun,
  startRun,
  time,
  type TurnWorld,
} from "../turnWorld.ts";
import { pressKey, settle, snapshot, typeText } from "../world.ts";
import { runPaletteCommand } from "./controls.steps.ts";

const timeline = (ctx: TurnWorld) => ctx.host!.state.get("timeline") as TimelineState;
const iso = (ms: number) => new Date(ms).toISOString();

// --- Resume while a request waits ----------------------------------------------------------

const REQUESTS = ["ask-approval", "ask-input"];

step(
  "a thread's latest run ended while an approval or user-input request is still pending",
  async (ctx: TurnWorld) => {
    await startRun(ctx, 30);
    await addItem(ctx, "assistant_message", { text: "Reading cart" });
    await addItem(ctx, "approval_request", {
      requestId: REQUESTS[0],
      requestKind: "command",
      prompt: "rm -r dist",
      status: "waiting",
    });
    await addItem(ctx, "user_input_request", {
      requestId: REQUESTS[1],
      status: "waiting",
      questions: [
        { id: "where", header: "Where", question: "Deploy where?", options: [{ label: "Here" }] },
      ],
    });
    // The user stopped it: the MC ends the run and leaves both requests open.
    await settleRun(ctx, "interrupted", 5);
  },
);

/** Neither the end of the timeline, the keys nor the palette offers a Resume. */
async function resumeHidden(ctx: TurnWorld) {
  await settle(ctx);
  expect(timeline(ctx).stopped).toBeNull();
  expect(await snapshot(ctx)).not.toContain("^X r resume");
  await pressKey(ctx, "Ctrl+X");
  await pressKey(ctx, "r");
  await ctx.host!.settled();
  await settle(ctx);
  expect(recorded(ctx, "resumeRun")).toEqual([]);
  await pressKey(ctx, "Ctrl+K");
  await typeText(ctx, "resume");
  await settle(ctx);
  expect(palette(ctx).commands.map((command) => command.title)).not.toContain("Resume");
  await pressKey(ctx, "Esc");
  await settle(ctx);
}

step(
  'the "Resume thread" action is hidden until the pending request is resolved',
  async (ctx: TurnWorld) => {
    await resumeHidden(ctx);
    // One of the two answered: the other still waits.
    await setRequest(ctx, REQUESTS[0]!, { status: "resolved" });
    await resumeHidden(ctx);
    await setRequest(ctx, REQUESTS[0]!, { status: "pending" });
    await setRequest(ctx, REQUESTS[1]!, { status: "resolved" });
    await resumeHidden(ctx);
    await setRequest(ctx, REQUESTS[0]!, { status: "resolved" });
    await settle(ctx);
    expect((await objectRows(ctx, "stopped")).join("\n")).toContain("^X r resume");
    await runPaletteCommand(ctx, "Resume");
    await ctx.host!.settled();
    await settle(ctx);
    expect(recorded(ctx, "resumeRun")).toEqual([["t1", currentRun(ctx)]]);
  },
);

// --- A Stop of what already ended ------------------------------------------------------------

const TEST = "npm-test";
const SERVER = "npm-run-dev";

step(
  "the client's saved copy of {string} shows {string} running",
  async (ctx: SyncWorld, _title: string, command: string) => {
    await startRun(ctx, 60);
    await addItem(ctx, "command_execution", { id: TEST, input: command, output: "" });
    await addItem(ctx, "command_execution", { id: SERVER, input: "npm run dev", output: "" });
    await addItem(ctx, "assistant_message", { text: "Both are started." });
    await settleRun(ctx, "completed", 5);
    for (const id of [TEST, SERVER]) {
      await setItem(ctx, id, { status: "running", completedAt: null });
    }
    await synced(ctx);
    expect(runningCommands(ctx)).toEqual([command, "npm run dev"]);
    expect(await snapshot(ctx)).toContain(`Running: ${command}`);
  },
);

/** The commands the thread says are running in the background. */
const runningCommands = (ctx: SyncWorld) =>
  (
    (ctx.thread as { pendingBackgroundTasks?: { description?: string }[] } | null)
      ?.pendingBackgroundTasks ?? []
  ).map((task) => task.description);

step("the MC finished {string} long ago", async (ctx: SyncWorld) => {
  const { mc } = ctx.synced!;
  // The end never reached this client: the MC logged it and did not send it.
  mc.append(
    [
      [
        "turn-item",
        TEST,
        {
          s: { status: "completed", completedAt: iso(NOW_MS - 50_000), output: "ok", exitCode: 0 },
        },
      ],
    ],
    true,
  );
});

step("the user presses Stop in {string}", async (ctx: SyncWorld) => {
  const state = ctx.synced!;
  ctx.fake!.override("interrupt", (id, run) => state.client.interrupt(id, run));
  await clickText(ctx, "■ Stop");
  await state.mc.until(() => state.mc.commands.length > 0, "the Stop at the MC");
  await settle(ctx);
});

step(
  "{string} shows as finished, also after the app is reopened",
  async (ctx: SyncWorld, command: string) => {
    const state = ctx.synced!;
    const finished = () => !runningCommands(ctx).includes(command);
    await state.until(finished, `"${command}" to finish`);
    await settle(ctx);
    const shownFinished = async () => {
      const screen = await snapshot(ctx);
      expect(screen).not.toContain(`Running: ${command}`);
      expect(screen).toContain("Running: npm run dev");
      // The turn's own row of it too, once the work is opened.
      expect(ctx.thread!.activities.find((row) => row.id === TEST)?.payload).toMatchObject({
        status: "completed",
      });
    };
    await shownFinished();
    await state.reopen();
    await shownFinished();
  },
);

step("work that is still running stays shown as running", async (ctx: SyncWorld) => {
  const state = ctx.synced!;
  expect(runningCommands(ctx)).toEqual(["npm run dev"]);
  // One Stop, of the run that left the work, and nothing else.
  expect(state.mc.commands).toMatchObject([
    { type: "run.interrupt", threadId: "t1", runId: currentRun(ctx) },
  ]);
  expect(state.mc.commands).toHaveLength(1);
});

// --- A queued run in a thread loaded from a recent turn on -----------------------------------

const FOLLOW_UP = "Then round the totals";
const STEER = "Round down";
/** Turns of 90 commands: the newest three are more than the 200 items a client loads. */
const OLD_RUNS = 4;
const ITEMS_PER_RUN = 90;

/** The MC writes what `change` does to the thread, and sends it to who follows the thread. */
async function onMc(ctx: SyncWorld, change: (fixture: Fixture) => void) {
  const before = new Map(threadRows(ctx).map(([kind, id, row]) => [`${kind}:${id}`, row]));
  change(ctx.turns!);
  const events = threadRows(ctx)
    .filter(([kind, id, row]) => !Bun.deepEquals(before.get(`${kind}:${id}`), row))
    .map(([kind, id, row]) => [kind, id, { s: row }] as const);
  ctx.synced!.mc.append(events);
}

type Fixture = NonNullable<TurnWorld["turns"]>;
const runOf = (fixture: Fixture, id: string) => fixture.runs.find((run) => run.id === id)!;

/** An item after every one the thread has, as the MC numbers them. */
function writeItem(
  fixture: Fixture,
  runId: string,
  id: string,
  atMs: number,
  fields: Record<string, unknown>,
) {
  fixture.items.push({
    ...fixture.items.at(-1)!,
    id,
    runId,
    ordinal: fixture.items.length,
    input: undefined,
    output: undefined,
    exitCode: undefined,
    startedAt: time(atMs),
    completedAt: time(atMs),
    updatedAt: time(atMs),
    ...fields,
  });
}

/** A run that starts: after every run that already did, its message the first of its items. */
function starts(
  fixture: Fixture,
  id: string,
  text: string,
  atMs: number,
  inputIntent: "turn_start" | "queued_turn" = "turn_start",
) {
  Object.assign(runOf(fixture, id), {
    ordinal: Math.max(...fixture.runs.map((run) => Number(run.ordinal))) + 1,
    status: "running",
    queuePosition: null,
    startedAt: time(atMs),
    completedAt: null,
  });
  writeItem(fixture, id, `item:message:${id}`, atMs, {
    type: "user_message",
    createdBy: "user",
    creationSource: "web",
    messageId: `message:${id}`,
    text,
    attachments: [],
    inputIntent,
  });
}

const runsCommand = (fixture: Fixture, runId: string, input: string, atMs: number) =>
  writeItem(fixture, runId, `call:${runId}`, atMs, {
    type: "command_execution",
    status: "running",
    completedAt: null,
    input,
    output: "",
  });

step(
  "a thread with only its recent history loaded has a queued follow-up",
  async (ctx: SyncWorld) => {
    for (let n = 1; n <= OLD_RUNS; n += 1) {
      await startRun(ctx, (OLD_RUNS - n + 1) * 60, "completed");
      await addCommand(ctx, n * 1000);
      const { items } = ctx.turns!;
      const first = items.at(-1)!;
      for (let at = 1; at < ITEMS_PER_RUN; at += 1) {
        items.push({ ...first, id: `call-${n * 1000 + at}`, ordinal: items.length });
      }
    }
    await startRun(ctx, 30);
    await addCommand(ctx, 1);
    const queued = await startRun(ctx, 20, "queued");
    const fixture = ctx.turns!;
    runOf(fixture, queued).queuePosition = 1;
    fixture.messages.find((message) => message.runId === queued)!.text = FOLLOW_UP;
    const state = await synced(ctx);
    expect(state.mc.subs.at(-1)!.floor).toBeGreaterThan(1);
    expect(state.page?.hasMore).toBe(true);
    expect(messagesReading(ctx, FOLLOW_UP)).toHaveLength(1);
  },
);

/** The message rows showing a text. */
const messagesReading = (ctx: SyncWorld, text: string) =>
  itemsOf(ctx, "message").filter((item) => linesOf(item).some((row) => row.includes(text)));

// The follow-up was queued 20 seconds ago, and the steer sent 10 seconds ago.
const STEERED_AT = NOW_MS - 10_000;
const STEER_DONE_AT = NOW_MS - 5000;

step("a steer sent after it ran first", async (ctx: SyncWorld) => {
  await onMc(ctx, (fixture) => {
    const at = time(STEERED_AT);
    // It ended the running turn and went ahead of the queue as a run of its own.
    Object.assign(runOf(fixture, "run-5"), { status: "interrupted", completedAt: at });
    const sent = fixture.messages.find((message) => message.runId === "run-5")!;
    const run = { ...runOf(fixture, "run-5"), id: "run-7", userMessageId: "message:run-7" };
    fixture.runs.push({ ...run, requestedAt: at });
    const steer = { ...sent, id: "message:run-7", runId: "run-7", text: STEER };
    fixture.messages.push({ ...steer, createdAt: at, updatedAt: at });
    starts(fixture, "run-7", STEER, STEERED_AT);
    runsCommand(fixture, "run-7", "bun test rounding", STEERED_AT + 1000);
  });
  const state = ctx.synced!;
  await state.until(() => messagesReading(ctx, STEER).length === 1, "the steer");
  await onMc(ctx, (fixture) => {
    const done = { status: "completed", completedAt: time(STEER_DONE_AT) };
    Object.assign(fixture.items.at(-1)!, { ...done, exitCode: 0 });
    Object.assign(runOf(fixture, "run-7"), done);
  });
  await state.until(() => ctx.thread?.latestTurn?.state === "completed", "the steer's turn");
});

step("the queued follow-up starts", async (ctx: SyncWorld) => {
  await onMc(ctx, (fixture) => {
    starts(fixture, "run-6", FOLLOW_UP, NOW_MS - 3000, "queued_turn");
    runsCommand(fixture, "run-6", "bun test totals", NOW_MS - 2000);
  });
  await ctx.synced!.until(
    () => ctx.thread?.latestTurn?.turnId === ("run-6" as never),
    "the follow-up's turn",
  );
  await settle(ctx);
});

/** The follow-up is the last message, no longer queued, with its command under it. */
function followUpShown(ctx: SyncWorld) {
  const [shown, ...more] = messagesReading(ctx, FOLLOW_UP);
  expect(more).toEqual([]);
  expect(linesOf(shown!).join("\n")).not.toContain("⏸ queued");
  const rows = timelineText(ctx);
  const at = (text: string) => rows.findIndex((row) => row.includes(text));
  expect(at(STEER)).toBeGreaterThanOrEqual(0);
  expect(at(FOLLOW_UP)).toBeGreaterThan(at(STEER));
  expect(at("bun test totals")).toBeGreaterThan(at(FOLLOW_UP));
}

step("its message and the agent's work appear in the thread", (ctx: SyncWorld) => {
  followUpShown(ctx);
});

step("they are still there after a reload", async (ctx: SyncWorld) => {
  await ctx.synced!.reopen();
  expect(ctx.synced!.page?.hasMore).toBe(true);
  followUpShown(ctx);
});
