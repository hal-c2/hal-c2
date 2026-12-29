// composer/queue-and-steer.feature and mc/orchestration/queue-and-steering.feature on the
// terminal client. The MC decides whether a send queues, steers or starts; the TUI sends the
// message through its one send path and shows the run, queue and marker the MC reports. The
// fake MC answers a send the way the MC does (a message on a run, with its intent), and the
// steps check that the TUI sent the right command and shows exactly that answer.
import { DEFAULT_SERVER_SETTINGS } from "@hal-c2/contracts";
import { expect } from "bun:test";
import * as DateTime from "effect/DateTime";

import { step } from "../../steps.ts";
import { PROVIDERS } from "../fakeClient.ts";
import { hostState, plain, recorded, type ThreadWorld } from "../threadWorld.ts";
import {
  addItem,
  itemsOf,
  linesOf,
  NOW_MS,
  settleRun,
  type ShownLine,
  shownItems,
  startRun,
  sync,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { pressKey, settle, snapshot, type World } from "../world.ts";
import { typeIntoPrompt } from "./composer.steps.ts";
import { runPaletteCommand } from "./controls.steps.ts";
import { message } from "../threadWorld.ts";

const time = (ms: number) => DateTime.makeUnsafe(new Date(ms));
const STEERED = "Steered the active turn";

/** The thread the Background opened is the projection's base from here on. */
export async function adopt(ctx: TurnWorld): Promise<void> {
  ctx.thread ??= ctx.fake!.currentThread("t1") as never;
  await turns(ctx);
}

/** The user's message rows, by text. */
const rowsOf = (ctx: ThreadWorld, text: string) =>
  itemsOf(ctx, "message").filter((item) => linesOf(item).some((row) => row.includes(text)));

/** The MC takes a message into the open turn as a steer (what its follow-up setting says). */
export async function steerInto(
  ctx: TurnWorld,
  text: string,
  runId: string,
  fields: Record<string, unknown> = {},
) {
  const fixture = await turns(ctx);
  const id = `steer:${text}`;
  const at = time(NOW_MS + 1000);
  fixture.messages.push({
    id,
    threadId: ctx.thread!.id,
    runId,
    nodeId: null,
    role: "user",
    text,
    attachments: [],
    streaming: false,
    createdAt: at,
    updatedAt: at,
    createdBy: "user",
    creationSource: "web",
    ...fields,
  });
  await addItem(ctx, "user_message", {
    id: `item:${id}`,
    messageId: id,
    text,
    inputIntent: "steer",
  });
}

/** The MC queues a message as a run of its own, `position` in line. */
export async function queueRun(ctx: TurnWorld, text: string, position: number, secondsAgo: number) {
  const id = await startRun(ctx, secondsAgo, "queued");
  const fixture = await turns(ctx);
  fixture.runs.find((run) => run.id === id)!.queuePosition = position;
  fixture.messages.find((message) => message.runId === id)!.text = text;
  await sync(ctx);
  return id;
}

const sentTexts = (ctx: World) => recorded(ctx, "sendReply").map((args) => args[1]);

// --- A goal on another provider ------------------------------------------------------------

step("the thread runs on OpenCode", async (ctx: TurnWorld) => {
  await adopt(ctx);
  ctx.thread = {
    ...ctx.thread!,
    modelSelection: { instanceId: "opencode", model: "big-pickle" },
  } as never;
  const fixture = await turns(ctx);
  fixture.thread = {
    ...fixture.thread,
    modelSelection: { instanceId: "opencode", model: "big-pickle" },
  };
  await startRun(ctx, 5, "running");
  await settle(ctx);
});

// The text goes as typed: the TUI does not read "/goal" itself, so a goal on a provider that
// has no such command is a plain message to the MC, which keeps the turn running.
step("the running turn keeps working", async (ctx: TurnWorld) => {
  await settle(ctx);
  expect(sentTexts(ctx)).toEqual(["/goal ship the fix"]);
  // Neither stopped nor queued behind itself.
  expect(recorded(ctx, "interrupt")).toEqual([]);
  expect(recorded(ctx, "stopSession")).toEqual([]);
  expect(hostState(ctx, "timeline").working).not.toBeNull();
  expect(hostState(ctx, "composer").isRunning).toBe(true);
  expect(hostState(ctx, "timeline").stopped).toBeNull();
  const screen = await snapshot(ctx);
  expect(screen).not.toContain("⏸ queued");
});

// --- A steer during a compaction the provider started ---------------------------------------

step("follow-ups steer", (ctx: TurnWorld & { followUps?: string }) => {
  // The MC's setting: the TUI has none, it sends and shows what the MC does with the message.
  ctx.followUps = "steer";
});

step("the running turn is compacting its context on its own", async (ctx: TurnWorld) => {
  await adopt(ctx);
  const run = await startRun(ctx, 20, "running");
  // The agent's own work, not a /compact the user sent: the run's message is something else.
  await addItem(ctx, "compaction", { driver: "codex", status: "running" });
  ctx.fake!.override("sendReply", async (_thread: unknown, text: unknown) => {
    await steerInto(ctx, String(text), run);
    return undefined;
  });
});

step("{string} steers the running turn", async (ctx: TurnWorld, text: string) => {
  await settle(ctx);
  expect(sentTexts(ctx)).toEqual([text]);
  const rows = rowsOf(ctx, text);
  expect(rows).toHaveLength(1);
  expect(linesOf(rows[0]!)).toContain(STEERED);
  expect(await snapshot(ctx)).toContain(STEERED);
});

step("it is not queued as a turn of its own", async (ctx: TurnWorld) => {
  expect(ctx.turns!.runs.filter((run) => run.status === "queued")).toEqual([]);
  expect(hostState(ctx, "composer").isRunning).toBe(true);
  for (const item of shownItems(ctx)) {
    expect(linesOf(item).join("\n")).not.toContain("⏸ queued");
    expect(linesOf(item).join("\n")).not.toContain("Send now");
  }
  expect(await snapshot(ctx)).not.toContain("⏸ queued");
  expect(recorded(ctx, "sendQueuedNow")).toEqual([]);
});

// --- A follow-up while the thread runs /compact -----------------------------------------------

step("the user's follow-up behaviour is to steer", async (ctx: TurnWorld) => {
  // The MC's setting, as "follow-ups steer" above: the TUI has none.
  await adopt(ctx);
});

step('{string} is running "/compact"', async (ctx: TurnWorld) => {
  await startRun(ctx, 20);
  Object.assign((await turns(ctx)).messages.at(-1)!, { text: "/compact" });
  await addItem(ctx, "compaction", { driver: "codex", status: "running" });
  let position = 0;
  // The MC queues whatever is sent while the thread compacts, a steer too.
  ctx.fake!.override("sendReply", async (_thread: unknown, text: unknown) => {
    await queueRun(ctx, String(text), ++position, 0);
    return undefined;
  });
});

// The TUI's modifier is a command of its own: Enter leaves the choice to the MC, "Queue
// message" asks for the queue.
step(
  "the user writes a follow-up, with or without the steer modifier held",
  async (ctx: TurnWorld) => {
    await typeIntoPrompt(ctx, "Also check the docs");
    await pressKey(ctx, "Enter");
    await settle(ctx);
    await typeIntoPrompt(ctx, "Then the changelog");
    await runPaletteCommand(ctx, "Queue message");
    await settle(ctx);
  },
);

step("the composer's send action queues it", async (ctx: TurnWorld) => {
  expect(recorded(ctx, "sendReply").map((args) => [args[1], args[6]])).toEqual([
    ["Also check the docs", undefined],
    ["Then the changelog", "queue"],
  ]);
  for (const text of ["Also check the docs", "Then the changelog"]) {
    const [row, ...more] = rowsOf(ctx, text);
    expect(more).toEqual([]);
    // Its controls are parts of its first line.
    const lines = row!.lines
      .flatMap((line) => [line, ...((line as { parts?: ShownLine[] }).parts ?? [])])
      .map((part) => plain(part.text))
      .join("\n");
    expect(lines).toContain("⏸ queued");
    // It waits for the compaction, or skips it: it cannot go into that turn.
    expect(lines).toContain("⏩ Skip compaction and send");
    expect(lines).not.toContain(STEERED);
  }
  // The compaction runs on, and the prompt is free for the next message.
  expect(recorded(ctx, "interrupt")).toEqual([]);
  expect(hostState(ctx, "composer")).toMatchObject({ isRunning: true, text: "" });
  expect(await snapshot(ctx)).toContain("Compacting for");
});

// --- A steer sent while the worktree is set up ----------------------------------------------

step(
  "thread {string} is still setting up its worktree for its first turn",
  async (ctx: TurnWorld) => {
    // The first run is accepted and has not begun: it has no start time.
    const run = await startRun(ctx, 0, "starting");
    ctx.fake!.override("sendReply", async (_thread: unknown, text: unknown) => {
      // The MC holds the steer for the run and delivers it as the run starts.
      const fixture = await turns(ctx);
      const starting = fixture.runs.find((candidate) => candidate.id === run)!;
      starting.status = "running";
      starting.startedAt = time(NOW_MS);
      await steerInto(ctx, String(text), run);
      return undefined;
    });
  },
);

step(
  "the user steers {string} with {string}",
  async (ctx: TurnWorld, _id: string, text: string) => {
    await typeIntoPrompt(ctx, text);
    await pressKey(ctx, "Enter");
    await settle(ctx);
  },
);

step(
  "{string} is delivered to the turn as soon as it starts",
  async (ctx: TurnWorld, text: string) => {
    expect(sentTexts(ctx)).toEqual([text]);
    const run = ctx.turns!.runs.at(-1)!;
    expect(run.status).toBe("running");
    const rows = rowsOf(ctx, text);
    expect(rows).toHaveLength(1);
    expect(linesOf(rows[0]!)).toContain(STEERED);
  },
);

step("it does not wait for the turn to end", async (ctx: TurnWorld) => {
  // Shown while the turn still works, as the run's own message and not as a queued one.
  expect(hostState(ctx, "timeline").working).not.toBeNull();
  expect(hostState(ctx, "composer").isRunning).toBe(true);
  expect(ctx.turns!.runs.every((run) => run.status === "running")).toBe(true);
  expect(await snapshot(ctx)).not.toContain("⏸ queued");
});

// --- A new send waits behind work already queued --------------------------------------------

step("a run just ended and an earlier queued message is ready", async (ctx: TurnWorld) => {
  await startRun(ctx, 30);
  await settleRun(ctx, "completed", 20);
  await queueRun(ctx, "earlier", 1, 5);
  ctx.fake!.override("sendReply", async (_thread: unknown, text: unknown) => {
    // The MC puts the new message in line behind the one already there.
    await queueRun(ctx, String(text), 2, 0);
    return undefined;
  });
});

step("the user sends another message before the queue advances", async (ctx: TurnWorld) => {
  await typeIntoPrompt(ctx, "another");
  await pressKey(ctx, "Enter");
  await settle(ctx);
});

step(
  "the earlier message runs first and the new message waits its turn",
  async (ctx: TurnWorld) => {
    expect(sentTexts(ctx)).toEqual(["another"]);
    // The TUI sent no start of its own for the earlier one and none for the new one.
    expect(recorded(ctx, "sendQueuedNow")).toEqual([]);
    expect(recorded(ctx, "interrupt")).toEqual([]);
    const rows = (await settle(ctx), itemsOf(ctx, "message"));
    const waiting = rows.filter((item) => linesOf(item).some((row) => row.includes("⏸ queued")));
    const order = waiting.map((item) => linesOf(item).find((row) => /earlier|another/.test(row)));
    expect(order.map((row) => /earlier|another/.exec(row!)![0])).toEqual(["earlier", "another"]);
    // Each stands in line at the place the MC gave it.
    const queued = (hostState(ctx, "timeline") as { items: unknown[] }).items.length > 0;
    expect(queued).toBe(true);
    const positions = ctx.fake!.currentThread("t1")!.messages.flatMap((m) => {
      const q = (m as unknown as { queued?: { position: number | null } }).queued;
      return q ? [[m.text, q.position]] : [];
    });
    expect(positions).toEqual([
      ["earlier", 1],
      ["another", 2],
    ]);
    expect(hostState(ctx, "timeline").working).toBeNull();
  },
);

// --- A steer that missed its turn -----------------------------------------------------------

step("the provider finished the turn before accepting a steer", async (ctx: TurnWorld) => {
  await startRun(ctx, 60);
  await addItem(ctx, "assistant_message", { id: "answer-1", text: "Cart done" });
  await settleRun(ctx, "completed", 30);
});

step("the steer starts the next run", async (ctx: TurnWorld) => {
  // The MC starts the steer as a run of its own: its message belongs to that run.
  const run = await startRun(ctx, 0, "running");
  const fixture = await turns(ctx);
  const message = fixture.messages.find((candidate) => candidate.runId === run)!;
  message.text = "use pnpm";
  await addItem(ctx, "user_message", {
    id: "item:steer",
    messageId: message.id,
    text: "use pnpm",
    inputIntent: "steer",
  });
  await addItem(ctx, "assistant_message", { id: "answer-2", text: "Using pnpm" });
});

step(
  "its message appears once in that run before the answer or start error",
  async (ctx: TurnWorld) => {
    await settle(ctx);
    const items = shownItems(ctx);
    const at = (text: string) =>
      items.findIndex((item) => linesOf(item).some((row) => row.includes(text)));
    const steer = rowsOf(ctx, "use pnpm");
    expect(steer).toHaveLength(1);
    expect(linesOf(steer[0]!)).toContain(STEERED);
    // After the earlier run's answer, before its own.
    expect(at("Cart done")).toBeGreaterThanOrEqual(0);
    expect(at("use pnpm")).toBeGreaterThan(at("Cart done"));
    expect(at("Using pnpm")).toBeGreaterThan(at("use pnpm"));
    const screen = plain({ chunks: [{ text: await snapshot(ctx) }] });
    expect(screen.split("use pnpm")).toHaveLength(2);
  },
);

// --- Resume sends an unaccepted replacement --------------------------------------------------

step(
  "the user restarted a turn with replacement text and an image and stopped it before acceptance",
  async (ctx: TurnWorld) => {
    await startRun(ctx, 60);
    await settleRun(ctx, "interrupted", 20);
    // The replacement run: the restart's message and image; the provider never accepted it.
    const replacement = await startRun(ctx, 10, "starting");
    const fixture = await turns(ctx);
    const message = fixture.messages.find((candidate) => candidate.runId === replacement)!;
    Object.assign(message, {
      text: "start over with tests first",
      attachments: [
        { type: "image", id: "att-shot", name: "shot.png", mimeType: "image/png", sizeBytes: 2048 },
      ],
    });
    await settleRun(ctx, "interrupted", 5);
    expect(hostState(ctx, "timeline").stopped).not.toBeNull();
    ctx.fake!.override("resumeRun", async () => {
      // As the MC answers: the replacement's text and image go again on a new run.
      const again = await startRun(ctx, 0);
      const resumed = fixture.messages.find((candidate) => candidate.runId === again)!;
      Object.assign(resumed, {
        text: message.text,
        attachments: message.attachments,
        resumedRunId: replacement,
      });
      await sync(ctx);
    });
  },
);

step("the user resumes the turn", async (ctx: TurnWorld) => {
  await pressKey(ctx, "Ctrl+X");
  await pressKey(ctx, "r");
  await ctx.host!.settled();
  await settle(ctx);
});

step(
  "the provider receives the replacement text and image as the current request",
  async (ctx: TurnWorld) => {
    // The TUI named the replacement run, the one the user stopped, and sent no text itself.
    expect(recorded(ctx, "resumeRun")).toEqual([["t1", "run-2"]]);
    expect(recorded(ctx, "sendReply")).toEqual([]);
    const current = ctx.turns!.messages.at(-1)!;
    expect(current).toMatchObject({ text: "start over with tests first", resumedRunId: "run-2" });
    expect((current.attachments as Array<{ name: string }>).map((a) => a.name)).toEqual([
      "shot.png",
    ]);
    // It shows as the running request, its image above it.
    expect(rowsOf(ctx, "start over with tests first").length).toBeGreaterThan(0);
    const image = itemsOf(ctx, "message").find(({ key }) => key === `media:${current.id}`)!;
    expect(linesOf(image).some((row) => row.includes("shot.png"))).toBe(true);
  },
);

step("later resumes do not resend accepted input", async (ctx: TurnWorld) => {
  // The resumed run is working: no Resume is offered for the input it has taken.
  expect(hostState(ctx, "timeline").stopped).toBeNull();
  await pressKey(ctx, "Ctrl+X");
  await pressKey(ctx, "r");
  await settle(ctx);
  expect(recorded(ctx, "resumeRun")).toHaveLength(1);
  expect(recorded(ctx, "sendReply")).toEqual([]);
});

// --- A goal the user queues on purpose --------------------------------------------------------

// --- A steer the provider has not taken yet --------------------------------------------------

step("Claude is running a command in the foreground of the turn", async (ctx: TurnWorld) => {
  await adopt(ctx);
  ctx.fake!.override("getServerConfig", async () => {
    return { settings: DEFAULT_SERVER_SETTINGS, providers: PROVIDERS } as never;
  });
  ctx.host!.dispatch("composer.providers.reload");
  await settle(ctx);
  const modelSelection = { instanceId: "claude", model: "opus" };
  const fixture = await turns(ctx);
  ctx.thread = { ...ctx.thread!, modelSelection } as never;
  fixture.thread = { ...fixture.thread, modelSelection, providerInstanceId: "claude" };
  const run = await startRun(ctx, 20, "running");
  await addItem(ctx, "command_execution", {
    id: "call-1",
    status: "running",
    input: "bun test",
    output: "",
  });
  // The MC writes the steer at once and marks it until Claude says it read it.
  ctx.fake!.override("sendReply", async (_thread: unknown, text: unknown) => {
    await steerInto(ctx, String(text), run, { steer: "pending" });
    return undefined;
  });
});

step("the user steers the turn", async (ctx: World) => {
  await typeIntoPrompt(ctx, "use the staging key");
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(sentTexts(ctx)).toEqual(["use the staging key"]);
});

const CLAUDE_WAITS = "Waiting for Claude to take this steer";

step("the thread shows the steer waiting for Claude to take it", async (ctx: ThreadWorld) => {
  const rows = rowsOf(ctx, "use the staging key");
  expect(rows).toHaveLength(1);
  expect(linesOf(rows[0]!)).toContain(CLAUDE_WAITS);
  const screen = await snapshot(ctx);
  expect(screen).toContain(CLAUDE_WAITS);
  expect(screen).not.toContain(STEERED);
});

step("it shows the turn as steered once Claude takes it", async (ctx: TurnWorld) => {
  const steer = (await turns(ctx)).messages.find((entry) => entry.steer === "pending")!;
  delete steer.steer;
  await sync(ctx);
  await settle(ctx);
  expect(linesOf(rowsOf(ctx, "use the staging key")[0]!)).toContain(STEERED);
  const screen = await snapshot(ctx);
  expect(screen).toContain(STEERED);
  expect(screen).not.toContain(CLAUDE_WAITS);
});

// --- A provider that takes nothing until its turn ends ---------------------------------------

step(
  "the provider can neither take a steer nor be stopped for {string}",
  async (ctx: TurnWorld, text: string) => {
    await adopt(ctx);
    const run = await startRun(ctx, 20, "running");
    const fixture = await turns(ctx);
    fixture.runs.find((entry) => entry.id === run)!.providerThreadId = "provider-thread-1";
    fixture.providerThreads = [{ id: "provider-thread-1", providerSessionId: "session-1" }];
    fixture.providerSessions = [
      {
        id: "session-1",
        capabilities: {
          turns: {
            supportsActiveSteering: false,
            supportsSteeringByInterruptRestart: false,
            supportsInterrupt: false,
          },
        },
      },
    ];
    await queueRun(ctx, text, 1, 5);
  },
);

step("the user is not offered to send {string} now", async (ctx: World, text: string) => {
  await settle(ctx);
  const rows = itemsOf(ctx as ThreadWorld, "message").filter((item) =>
    linesOf(item).includes(text),
  );
  expect(rows).toHaveLength(1);
  const parts = rows[0]!.lines.flatMap(
    (row) => (row as { parts?: { text: unknown; action: string }[] }).parts ?? [],
  );
  // It can still be edited and removed: only sending it now is gone, on the row and the palette.
  expect(parts.map((part) => part.action).filter((action) => action !== "")).toEqual([
    "composer.queue.edit",
    "composer.queue.remove",
  ]);
  expect(await snapshot(ctx)).not.toContain("Send now");
  await pressKey(ctx, "Ctrl+K");
  await settle(ctx);
  const titles = hostState(ctx as ThreadWorld, "palette").commands.map(
    (command: { title: string }) => command.title,
  );
  expect(titles).toContain("Edit a queued message");
  expect(titles).not.toContain("Send a queued message now");
  await pressKey(ctx, "Escape");
  // Its key says why instead of sending.
  ctx.host!.dispatch("composer.queue.sendNow", undefined);
  await settle(ctx);
  expect(recorded(ctx, "sendQueuedNow")).toEqual([]);
  expect(hostState(ctx as ThreadWorld, "status").text).toBe(
    "This agent can't take a message until its turn ends.",
  );
});

// The palette's "Queue message" sends the prompt with the queue follow-up (the desktop's
// `submit("queue")`). The MC answers by queueing it as a run of its own behind the turn.
step("the user queues {string}", async (ctx: World, text: string) => {
  ctx.fake!.override("sendReply", async (_thread: unknown, sent: unknown) => {
    // Streamed in as the MC does; settling here would wait on this very send.
    const detail = ctx.fake!.currentThread("t1")!;
    ctx.fake!.emitThread({
      ...detail,
      messages: [
        ...detail.messages,
        message("queued-goal", "user", String(sent), 5, {
          queued: { runId: "run-queued-goal", position: 1, held: false },
        } as never),
      ],
    });
    return undefined;
  });
  await typeIntoPrompt(ctx, text);
  await runPaletteCommand(ctx, "Queue message");
});

step("{string} is queued behind the running turn", async (ctx: World, text: string) => {
  await settle(ctx);
  // One send, with the queue follow-up and nothing else: no steer, no stop.
  const sent = recorded(ctx, "sendReply");
  expect(sent).toHaveLength(1);
  expect(sent[0]![1]).toBe(text);
  expect(sent[0]![6]).toBe("queue");
  expect(recorded(ctx, "interrupt")).toEqual([]);
  expect(recorded(ctx, "sendQueuedNow")).toEqual([]);
  // It waits in line and the turn keeps working.
  const rows = itemsOf(ctx, "message").filter((item) =>
    linesOf(item).some((row) => row.includes(text)),
  );
  expect(rows).toHaveLength(1);
  expect(linesOf(rows[0]!).some((row) => row.includes("⏸ queued"))).toBe(true);
  expect(await snapshot(ctx)).not.toContain(STEERED);
  expect(hostState(ctx, "composer").isRunning).toBe(true);
});

// --- A steer returned to the queue ------------------------------------------------------------

// As the MC leaves it: the steer's message is back on a queued run of its own and its turn
// item is gone, behind the turn the queue started meanwhile.
step("a steer is waiting in the queue again", async (ctx: TurnWorld) => {
  await adopt(ctx);
  await startRun(ctx, 60);
  await addItem(ctx, "assistant_message", { id: "answer-1", text: "Cart done" });
  await settleRun(ctx, "completed", 30);
  await startRun(ctx, 10, "running");
  await queueRun(ctx, "one more thing", 1, 0);
});

// The TUI has no fork of its own (the MC forks, from a finished run); a fork's history is
// the thread as of that run, which the MC builds. So both ways of looking are the open thread.
step("the user opens the thread or forks its history", async (ctx: TurnWorld) => {
  expect(recorded(ctx, "interrupt")).toEqual([]);
  await settle(ctx);
});

step("the conversation omits that message until it starts", async (ctx: TurnWorld) => {
  const rows = rowsOf(ctx, "one more thing");
  // Only the queue's row: no delivered bubble, no steer marker.
  expect(rows).toHaveLength(1);
  expect(linesOf(rows[0]!).some((row) => row.includes("⏸ queued"))).toBe(true);
  expect(linesOf(rows[0]!)).not.toContain(STEERED);
  const screen = await snapshot(ctx);
  expect(screen).not.toContain(STEERED);
  // Once its turn starts it shows once, as the turn's own message.
  const queued = ctx.turns!.runs.find((run) => run.status === "queued")!;
  ctx.turns!.runs.find((run) => run.status === "running")!.status = "completed";
  queued.status = "running";
  queued.queuePosition = null;
  queued.startedAt = time(NOW_MS);
  await sync(ctx);
  const started = rowsOf(ctx, "one more thing");
  expect(started).toHaveLength(1);
  expect(linesOf(started[0]!).some((row) => row.includes("⏸ queued"))).toBe(false);
});
