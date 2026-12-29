// Threads a usage limit stopped (features/threads/limited-threads.feature): the one notice
// that says how the thread goes on, resuming it now, and what a resume carries. The fake MC
// answers like the real one: a resume's message starts a run, a snooze moves the row.
import { expect } from "bun:test";
import { DEFAULT_SERVER_SETTINGS, ServerSettings } from "@hal-c2/contracts";
import * as DateTime from "effect/DateTime";
import * as Schema from "effect/Schema";

import { step } from "../../steps.ts";
import type { OrchestrationShellSnapshot } from "../../../src/connection.ts";
import { CONTINUE_PROMPT } from "../../../src/limitedThread.ts";
import { ENVIRONMENT_ID } from "../environment.ts";
import { PROVIDERS, thread } from "../fakeClient.ts";
import { deferred, hostState, openThread, recorded, settle, shownText } from "../threadWorld.ts";
import {
  chooseCommand,
  chooseMenuItem,
  clickText,
  contextMenu,
  fromMenu,
  openMenu,
  palette,
  selectThread,
  sidebar,
  statusText,
} from "../threadUi.ts";
import {
  itemsOf,
  lastOf,
  linesOf,
  messageItem,
  NOW_MS,
  setThread,
  settleRun,
  startRun,
  sync,
  time,
  turns,
  type TurnWorld,
} from "../turnWorld.ts";
import { findObject, pressKey, settle as settleAll, snapshot } from "../world.ts";
import { chooseInPicker, openModelPicker, runPaletteCommand } from "./controls.steps.ts";

type Row = Record<string, unknown>;

interface LimitWorld extends TurnWorld {
  /** The user's client is up with its accounts, as `connected` leaves it. */
  connected?: boolean;
  /** The limited thread's row, as the MC sends it. */
  limitRow?: Row;
  /** Answers the permission save the resume waits for. */
  saved?: ReturnType<typeof deferred<void>>;
  /** When the hub says its accounts go on. */
  hubReset?: string;
  /** Why the environment refuses to go on. */
  refusal?: string;
}

const OPUS = { instanceId: "claude", model: "opus" };
const CODEX = { instanceId: "codex", model: "gpt-5" };
const MESSAGE = "You've hit your usage limit.";

const decodeSettings = Schema.decodeSync(ServerSettings);

/** `HH:MM` on the scenario's day (`days` after it), as the MC writes it. */
const clock = (text: string, days = 0): string => {
  const [hour, minute] = text.split(":").map(Number);
  const day = new Date(NOW_MS);
  day.setDate(day.getDate() + days);
  day.setHours(hour!, minute!, 0, 0);
  return day.toISOString();
};

/** The Background's client, opened again with the accounts and models the user has. */
async function connected(ctx: LimitWorld): Promise<void> {
  if (ctx.connected) return;
  for (const cleanup of ctx.cleanups.splice(0).toReversed()) await cleanup();
  delete ctx.app;
  delete ctx.host;
  delete ctx.fake;
  ctx.threadTitle ??= "Port tests";
  // Ctrl+Shift+M and the like reach the app only from such a terminal.
  ctx.kittyKeyboard = true;
  await openThread(
    ctx,
    { ...thread(), title: ctx.threadTitle, modelSelection: OPUS, selectionRevision: 3 } as never,
    {
      providers: PROVIDERS,
      getServerConfig: async () =>
        ({
          settings: DEFAULT_SERVER_SETTINGS,
          environment: {
            environmentId: ENVIRONMENT_ID,
            capabilities: { threadSettlement: true },
          },
        }) as never,
    },
  );
  // Times read as the scenarios write them.
  ctx.host!.dispatch("timestampFormat.set", { format: "24-hour" });
  ctx.connected = true;
}

/** Sends the thread list: the limited thread, and "Tax rounding" on Codex. */
async function showRow(ctx: LimitWorld, change: Row = {}): Promise<void> {
  ctx.limitRow = { ...ctx.limitRow, ...change };
  const other = {
    ...ctx.limitRow,
    id: "t2",
    title: "Tax rounding",
    session: { status: "idle" },
    latestTurn: null,
    modelSelection: CODEX,
    lastErrorClass: null,
    usageLimitResetAt: null,
    limitRecovery: null,
    snoozedUntil: null,
    snoozedAt: null,
    settledOverride: null,
    settledAt: null,
  };
  const shell = ctx.fake!.latestShell();
  ctx.fake!.emitShell({
    ...shell,
    threads: [ctx.limitRow, other] as unknown as OrchestrationShellSnapshot["threads"],
  });
  await settle();
}

/** The MC takes a message: the run it starts goes on in the thread, ahead of what waits. */
async function goesOn(ctx: LimitWorld, text: string): Promise<void> {
  const fixture = ctx.turns!;
  const current = ctx.fake!.currentThread("t1")!;
  fixture.thread = {
    ...fixture.thread,
    modelSelection: current.modelSelection,
    runtimeMode: current.runtimeMode,
    interactionMode: current.interactionMode,
    selectionRevision: current.selectionRevision,
  };
  // A message of the user's releases what the limit held.
  for (const run of fixture.runs) if (run.status === "queued") run.queueHeld = false;
  await startRun(ctx);
  fixture.messages.at(-1)!.text = text;
  await sync(ctx);
  await showRow(ctx, {
    session: { status: "running" },
    latestTurn: ctx.thread!.latestTurn,
    lastErrorClass: null,
    usageLimitResetAt: null,
    limitRecovery: null,
  });
}

/**
 * The thread's run stopped on its account's limit, ten minutes ago: the error stored with
 * the run, the row the MC sends for it and, with `row`, what is known of the limit.
 */
async function limited(ctx: LimitWorld, row: Row = {}): Promise<void> {
  await connected(ctx);
  const fixture = await turns(ctx);
  await setThread(ctx, { modelSelection: OPUS, selectionRevision: 3 });
  await startRun(ctx, 3600);
  const stoppedAt = time(NOW_MS - 600_000);
  fixture.items.push({
    id: "limit",
    threadId: "t1",
    runId: "run-1",
    nodeId: null,
    providerThreadId: null,
    providerTurnId: null,
    nativeItemRef: null,
    parentItemId: null,
    ordinal: 0,
    status: "failed",
    title: null,
    startedAt: stoppedAt,
    completedAt: stoppedAt,
    updatedAt: stoppedAt,
    type: "error",
    failure: { class: "usage_limit", message: MESSAGE, code: null, retryable: false },
  });
  await settleRun(ctx, "failed", 3000);
  ctx.limitRow = {
    id: "t1",
    projectId: "p1",
    title: ctx.threadTitle,
    updatedAt: DateTime.formatIso(stoppedAt),
    session: { status: "error", lastError: MESSAGE },
    lastErrorClass: "usage_limit",
    latestTurn: ctx.thread!.latestTurn,
    modelSelection: OPUS,
    runtimeMode: "full-access",
    interactionMode: "default",
    selectionRevision: 3,
  };
  const fake = ctx.fake!;
  fake.override("sendReply", (async (sent: { id: string }, text: string) => {
    if (ctx.refusal) throw new Error(ctx.refusal);
    if (sent.id === "t1") await goesOn(ctx, text);
    return undefined;
  }) as never);
  fake.override("snoozeThread", (async (_id: string, until: string) => {
    await showRow(ctx, { snoozedUntil: until, snoozedAt: time(ctx.nowMs!) });
  }) as never);
  fake.override("unsnoozeThread", (async () => {
    await showRow(ctx, { snoozedUntil: null, snoozedAt: null });
  }) as never);
  fake.override("settleThread", (async () => {
    await showRow(ctx, {
      settledOverride: "settled",
      settledAt: new Date(NOW_MS).toISOString(),
    });
  }) as never);
  await showRow(ctx, row);
}

const scheduled = (resetAt: string): Row => ({
  usageLimitResetAt: resetAt,
  limitRecovery: { runId: "run-1", resetAt, autoResume: true, instanceId: "claude" },
});

/** Opens a listed thread by its row, wherever the list keeps it. */
async function openListed(ctx: LimitWorld, title: string): Promise<void> {
  for (const row of sidebar(ctx).rows)
    if (row.kind === "section" && !row.expanded)
      ctx.host!.dispatch("sidebar.section.toggle", { section: row.section });
  await settle();
  await selectThread(ctx, title);
}

/** `the user opens "Port tests"` (files.steps.ts): away from it first, so it is opened anew. */
export function limitedThreadOpener(ctx: LimitWorld, title: string): (() => Promise<void>) | null {
  if (!ctx.limitRow || ctx.limitRow.title !== title) return null;
  return async () => {
    ctx.fake!.emitThread({ ...thread(), id: "t2", title: "Tax rounding" } as never);
    await openListed(ctx, "Tax rounding");
    await openListed(ctx, title);
  };
}

const noticeLines = (ctx: LimitWorld) => linesOf(lastOf(ctx, "notice"));
/** What the notice says, without its dismiss and the actions under it. */
const notice = (ctx: LimitWorld) => noticeLines(ctx)[0]!;
const offers = (ctx: LimitWorld) =>
  noticeLines(ctx)
    .slice(1)
    .map((line) => line.trim().replace(/^⧉ /, ""));

const RECOVERIES = ["Resume thread", "Resume at the reset", "Resumes on its own", "Wake now"];

async function resume(ctx: LimitWorld): Promise<void> {
  await clickText(ctx, "Resume thread");
  await settle();
}

/** The one message that went out: to which thread, on which model, against which revision. */
function continuation(ctx: LimitWorld) {
  const sent = recorded(ctx, "sendReply");
  expect(sent).toHaveLength(1);
  const [to, text, images, selection, context, base] = sent[0]! as [
    { id: string; runtimeMode: string; interactionMode: string },
    string,
    unknown[],
    unknown,
    unknown,
    number | undefined,
  ];
  expect(text).toBe(CONTINUE_PROMPT);
  expect(images).toEqual([]);
  expect(context).toBeUndefined();
  return { to, selection, base };
}

// --- Stopped on a limit -----------------------------------------------------------------------

step(
  "{string} stopped on a usage limit that resets tomorrow at {word}",
  (ctx: LimitWorld, _title: string, at: string) =>
    limited(ctx, { usageLimitResetAt: clock(at, 1) }),
);
step(
  "{string} stopped on a usage limit that resets at {word}",
  async (ctx: LimitWorld, _title: string, at: string) => {
    await limited(ctx, { usageLimitResetAt: clock(at) });
    expect(offers(ctx)).toEqual(["Resume thread", "Resume at the reset"]);
  },
);
step("{string} stopped on a usage limit", (ctx: LimitWorld) => limited(ctx));
step("{string} stopped on a usage limit of its model", (ctx: LimitWorld) => limited(ctx));
step("the agent stopped {string} on a limit without saying when it resets", (ctx: LimitWorld) =>
  limited(ctx),
);
step("{string} is scheduled to resume at the reset", async (ctx: LimitWorld) => {
  // 14:00 in Oslo, two hours ahead of UTC in September, at 10:00 there.
  await limited(ctx, scheduled(new Date(Date.UTC(2026, 8, 23, 12, 0)).toISOString()));
  ctx.nowMs = Date.UTC(2026, 8, 23, 8, 0);
});
step(
  "{string} is snoozed until its limit resets at {word} and set to resume then",
  async (ctx: LimitWorld, _title: string, at: string) => {
    const reset = clock(at);
    await limited(ctx, {
      ...scheduled(reset),
      snoozedUntil: reset,
      snoozedAt: new Date(NOW_MS).toISOString(),
    });
  },
);

// --- When it resets, and in whose time ---------------------------------------------------------

step("the user set the time format to {string}", async (ctx: LimitWorld, format: string) => {
  await connected(ctx);
  ctx.host!.dispatch("timestampFormat.set", { format: "12-hour" });
  ctx.host!.dispatch("timestampFormat.set", { format });
  await settle();
});

step("the composer says the limit resets tomorrow at {word}", async (ctx: LimitWorld, at) => {
  expect(notice(ctx)).toBe(`⚠ Usage limit reached · resets tomorrow at ${at}`);
  // It is the last thing above the prompt, where the user types.
  expect(hostState(ctx, "timeline").items.at(-1).kind).toBe("notice");
  expect(await snapshot(ctx)).toContain(`resets tomorrow at ${at}`);
});

step(
  "the user's device is set to the {string} time zone",
  async (ctx: LimitWorld, zone: string) => {
    await connected(ctx);
    const before = process.env.TZ;
    ctx.cleanups.push(() => {
      if (before === undefined) delete process.env.TZ;
      else process.env.TZ = before;
    });
    process.env.TZ = zone;
  },
);

step(
  "the resume notice gives the time in {string} and names that zone",
  async (ctx: LimitWorld, zone: string) => {
    expect(notice(ctx)).toBe(`⚠ Usage limit reached · Resumes 14:00 (${zone})`);
    expect(await snapshot(ctx)).toContain(`Resumes 14:00 (${zone})`);
  },
);

// --- A limit of a hub's accounts -----------------------------------------------------------------
// Codex says only that it is out of usage; the MC asks the hub the turn went through when it
// goes on, and the thread's row carries that (usage_limits_steps.exs).

step(
  "the CLIProxyAPI hub reports that all accounts are cooling down for an hour",
  async (ctx: LimitWorld) => {
    await connected(ctx);
    ctx.hubReset = new Date(NOW_MS + 3_600_000).toISOString();
  },
);

step("a turn hits that limit", async (ctx: LimitWorld) => {
  await limited(ctx, { usageLimitResetAt: ctx.hubReset, modelSelection: CODEX });
});

step("the thread offers to resume in an hour using the hub's reset", async (ctx: LimitWorld) => {
  const at = new Date(ctx.hubReset!).toTimeString().slice(0, 5);
  expect(notice(ctx)).toBe(`⚠ Usage limit reached · resets ${at}`);
  expect(offers(ctx)).toEqual(["Resume thread", "Resume at the reset"]);
  expect(await snapshot(ctx)).toContain(`resets ${at}`);
  // Taking the offer sets the resume for the hub's time, to the letter.
  ctx.fake!.override("setLimitRecovery", (async (_id: string, recovery: Row) => {
    await showRow(ctx, { limitRecovery: { ...recovery, instanceId: "codex" } });
  }) as never);
  await clickText(ctx, "Resume at the reset");
  expect(recorded(ctx, "setLimitRecovery")).toEqual([
    ["t1", { runId: "run-1", resetAt: ctx.hubReset, autoResume: true }],
  ]);
  expect(notice(ctx)).toContain(`Usage limit reached · Resumes ${at}`);
});

// --- One notice --------------------------------------------------------------------------------

step("one limit notice says {string}", async (ctx: LimitWorld, says: string) => {
  expect(itemsOf(ctx, "notice")).toHaveLength(1);
  expect(notice(ctx)).toContain(`Usage limit reached · ${says}`);
  expect((await snapshot(ctx)).split("Usage limit reached")).toHaveLength(2);
});

step("the limit notice says {string}", async (ctx: LimitWorld, says: string) => {
  await openListed(ctx, "Port tests");
  expect(itemsOf(ctx, "notice")).toHaveLength(1);
  expect(notice(ctx)).toContain(`Usage limit reached · ${says} (`);
  expect(await snapshot(ctx)).toContain(says);
});

step("{string} is offered once, on that notice", async (ctx: LimitWorld, label: string) => {
  expect(offers(ctx).filter((offer) => offer === label)).toHaveLength(1);
  expect((await snapshot(ctx)).split(label)).toHaveLength(2);
  // It does what it says, for this thread.
  await clickText(ctx, label);
  expect(recorded(ctx, "unsnoozeThread").map((args) => args[0])).toEqual(["t1"]);
  await showRow(ctx, {
    snoozedUntil: ctx.limitRow!.usageLimitResetAt,
    snoozedAt: new Date(NOW_MS).toISOString(),
  });
});

step(
  "no separate usage-limit error or snooze row shows for the same stop",
  async (ctx: LimitWorld) => {
    const shown = hostState(ctx, "timeline").items.flatMap(linesOf) as string[];
    // The run's stored error is the notice; its own words are drawn nowhere else.
    expect(shown.filter((line) => line.includes(MESSAGE))).toEqual([]);
    expect(shown.filter((line) => /snooz/i.test(line))).toEqual([]);
    expect(shown.filter((line) => /usage limit/i.test(line))).toHaveLength(1);
    expect(await snapshot(ctx)).not.toContain(MESSAGE);
  },
);

// A snoozed thread is woken before it is snoozed again; the resume stays set throughout.
step(
  /^the user snoozes "([^"]*)" until (\d\d:\d\d)$/,
  async (ctx: LimitWorld, title: string, at: string) => {
    const option = { kind: "at" as const, day: "today" as const, time: at };
    ctx.fake!.settings.emitServerSettings(decodeSettings({ snoozeOptions: [option] }));
    expect(notice(ctx)).toContain("Resumes 14:00");
    await clickText(ctx, "Wake now");
    expect(offers(ctx)).not.toContain("Wake now");
    expect(notice(ctx)).toContain("Resumes 14:00");
    await fromMenu(ctx, title, "Snooze");
    const choice = contextMenu(ctx)!.rows.find((row) => row.kind === "item" && !row.disabled);
    await chooseMenuItem(ctx, (choice as { label: string }).label);
    expect(recorded(ctx, "snoozeThread")).toEqual([["t1", clock(at)]]);
  },
);

step("the limit notice offers no recovery actions", async (ctx: LimitWorld) => {
  expect(recorded(ctx, "settleThread").map((args) => args[0])).toEqual(["t1"]);
  await openListed(ctx, "Port tests");
  expect(notice(ctx)).toContain("Usage limit reached");
  expect(offers(ctx)).toEqual([]);
  const screen = await snapshot(ctx);
  for (const label of RECOVERIES) expect(screen).not.toContain(label);
  // Nor anywhere else the user would look for one.
  const menu = await openMenu(ctx, "Port tests");
  expect(menu.rows.map((row) => (row.kind === "item" ? row.label : ""))).not.toContain(
    "Resume thread",
  );
  await pressKey(ctx, "Escape");
  await pressKey(ctx, "Ctrl+K");
  expect(palette(ctx).commands.map((command) => command.title)).not.toContain("Resume thread");
});

// --- Going on ----------------------------------------------------------------------------------

step("{string} is queued behind the limit", async (ctx: LimitWorld, text: string) => {
  await startRun(ctx, 0, "queued");
  const fixture = ctx.turns!;
  Object.assign(fixture.runs.at(-1)!, { queuePosition: 1, queueHeld: true });
  fixture.messages.at(-1)!.text = text;
  await sync(ctx);
  expect(linesOf(messageItem(ctx, "message:run-2"))[0]).toBe("⏸ queued · held");
});
step("nothing is queued in {string}", (ctx: LimitWorld) => {
  expect(ctx.turns!.runs.filter((run) => run.status === "queued")).toEqual([]);
});

step("the user is offered {string}", async (ctx: LimitWorld, label: string) => {
  expect(offers(ctx)).toEqual([label]);
  expect(await snapshot(ctx)).toContain(label);
  // The thread's menu and the palette offer it too.
  const menu = await openMenu(ctx, "Port tests");
  expect(menu.rows).toContainEqual(expect.objectContaining({ kind: "item", label }));
  await pressKey(ctx, "Escape");
  await pressKey(ctx, "Ctrl+K");
  expect(palette(ctx).commands.map((command) => command.title)).toContain(label);
  await pressKey(ctx, "Escape");
});

step("the user resumes the thread", resume);
step("the user resumes {string}", resume);

step("{string} continues where it left off", async (ctx: LimitWorld) => {
  expect(continuation(ctx).to.id).toBe("t1");
  expect(statusText(ctx)).toBe("Resumed Port tests.");
  expect(ctx.thread!.latestTurn).toMatchObject({ state: "running" });
  const screen = await snapshot(ctx);
  expect(screen).toContain(CONTINUE_PROMPT);
  expect(screen).not.toContain("Usage limit reached");
});

step("{string} runs after it", async (ctx: LimitWorld, text: string) => {
  // It waits behind the turn that went on, no longer held, and this client asks nothing of it.
  expect(linesOf(messageItem(ctx, "message:run-2"))).toEqual(["⏸ queued", text]);
  expect(ctx.thread!.latestTurn).toMatchObject({ turnId: "run-3", state: "running" });
  const asked = ctx.fake!.calls.map((call) => call.method);
  expect(asked.filter((method) => /queue/i.test(method))).toEqual([]);
  // The MC starts it once that turn ends.
  await settleRun(ctx, "completed", 60);
  Object.assign(ctx.turns!.runs[1]!, {
    status: "running",
    startedAt: time(NOW_MS + 60_000),
    queuePosition: null,
  });
  await sync(ctx);
  expect(linesOf(messageItem(ctx, "message:run-2")).join("\n")).not.toContain("queued");
});

/** The model the composer shows, as drawn. */
const modelShown = (ctx: LimitWorld): string =>
  shownText(findObject(ctx, "composerModel").get("text"));

step("the user picked another model or account in the composer", async (ctx: LimitWorld) => {
  await openModelPicker(ctx);
  await chooseInPicker(ctx, "GPT-5 Codex");
  expect(modelShown(ctx)).toBe("model 5 Codex ▾");
});
step(
  "the thread continues on the picked model and account, not the limited one",
  (ctx: LimitWorld) => {
    const sent = continuation(ctx);
    expect(sent.to.id).toBe("t1");
    expect(sent.selection).toMatchObject({ instanceId: "codex", model: "gpt-5-codex" });
  },
);

step(
  "the user switched the composer of {string} to plan mode",
  async (ctx: LimitWorld, _title: string) => {
    await runPaletteCommand(ctx, "Switch to plan mode");
  },
);
step("{string} continues in plan mode", (ctx: LimitWorld) => {
  expect(continuation(ctx).to).toMatchObject({ id: "t1", interactionMode: "plan" });
  // The thread was in plan mode before the message reached it.
  const asked = ctx.fake!.calls.map((call) => call.method);
  expect(recorded(ctx, "setInteractionMode")).toEqual([["t1", "plan"]]);
  expect(asked.indexOf("setInteractionMode")).toBeLessThan(asked.indexOf("sendReply"));
  expect(ctx.thread!.interactionMode).toBe("plan");
});

step("the environment refuses to continue {string}", (ctx: LimitWorld) => {
  ctx.refusal = "the Claude session is signed out";
});
step("the user is told once why it could not continue", async (ctx: LimitWorld) => {
  expect(continuation(ctx).to.id).toBe("t1");
  const screen = (await snapshot(ctx)).replace(/\s+/g, " ");
  expect(screen.split("Not resumed: the Claude session is signed out")).toHaveLength(2);
  expect(screen.split("signed out")).toHaveLength(2);
  // The thread stays as it was, and can be resumed again.
  expect(offers(ctx)).toEqual(["Resume thread"]);
});

// --- Switching threads while it saves ------------------------------------------------------------

step(
  "{string} on Claude Opus and {string} on Codex are both open",
  async (ctx: LimitWorld, first: string, second: string) => {
    await limited(ctx);
    expect(ctx.limitRow).toMatchObject({ title: first, modelSelection: OPUS });
    ctx.fake!.emitThread({ ...thread(), id: "t2", title: second } as never);
    await openListed(ctx, second);
    await openListed(ctx, first);
  },
);
step(
  "resuming {string} has to save a changed permission first",
  async (ctx: LimitWorld, _title: string) => {
    const saved = (ctx.saved = deferred());
    ctx.held = (ctx.held ?? 0) + 1;
    ctx.fake!.override("setRuntimeMode", (async (id: string, runtimeMode: string) => {
      await saved.promise;
      const current = ctx.fake!.currentThread(id)!;
      ctx.fake!.emitThread({ ...current, runtimeMode, selectionRevision: 4 } as never);
      return 4;
    }) as never);
    await pressKey(ctx, "Ctrl+O");
    await chooseInPicker(ctx, "Supervised");
    expect(recorded(ctx, "setRuntimeMode")).toEqual([["t1", "approval-required"]]);
  },
);
step(
  "the user resumes {string} and opens {string} before the save returns",
  async (ctx: LimitWorld, _first: string, second: string) => {
    await resume(ctx);
    await openListed(ctx, second);
    expect(recorded(ctx, "sendReply")).toEqual([]);
    expect(modelShown(ctx)).toBe("model GPT-5 ▾");
    ctx.held = 0;
    ctx.saved!.resolve();
    await settleAll(ctx);
  },
);
step("{string} continues on Claude Opus", (ctx: LimitWorld, title: string) => {
  const sent = continuation(ctx);
  expect(sent.to.id).toBe("t1");
  expect(sent.selection).toEqual(OPUS);
  // Against the selection the saved permission made, so the MC takes it.
  expect(sent.base).toBe(4);
  expect(ctx.fake!.currentThread("t1")!.runtimeMode).toBe("approval-required");
  expect(statusText(ctx)).toBe(`Resumed ${title}.`);
});

// --- Who sent the continuation -------------------------------------------------------------------

step("{string} is scheduled to resume at {word}", (ctx: LimitWorld, _title: string, at: string) =>
  limited(ctx, scheduled(clock(at))),
);
step("it continues on its own at {word}", async (ctx: LimitWorld, at: string) => {
  ctx.nowMs = Date.parse(clock(at));
  await goesOn(ctx, CONTINUE_PROMPT);
  // As the MC stores the message it sends for the user (limit_recovery.ex).
  Object.assign(ctx.turns!.messages.at(-1)!, {
    creationSource: "server",
    usageLimitContinuationOfRunId: "run-1",
  });
  await sync(ctx);
});
step("the continuation message is shown as sent by HAL-C2", async (ctx: LimitWorld) => {
  const lines = linesOf(messageItem(ctx, "message:run-2")).join("\n");
  expect(lines).toContain("from HAL-C2");
  expect(lines).toContain(CONTINUE_PROMPT);
  expect((await snapshot(ctx)).split("from HAL-C2")).toHaveLength(2);
  expect(recorded(ctx, "sendReply")).toEqual([]);
});
step("messages the user sent before keep their sender", (ctx: LimitWorld) => {
  const lines = linesOf(messageItem(ctx, "message:run-1")).join("\n");
  expect(lines).toContain("Add tax to the cart");
  expect(lines).not.toContain("from HAL-C2");
});

// --- Snoozing one with no known reset --------------------------------------------------------------

step("a usage limit with no reset time holds a queued follow-up", async (ctx: LimitWorld) => {
  await limited(ctx);
  await startRun(ctx, 0, "queued");
  Object.assign(ctx.turns!.runs.at(-1)!, { queuePosition: 1, queueHeld: true });
  ctx.turns!.messages.at(-1)!.text = "also update the changelog";
  await sync(ctx);
});
step("the user snoozes the thread for an hour", async (ctx: LimitWorld) => {
  await chooseCommand(ctx, "Snooze thread…");
  const choice = contextMenu(ctx)!.rows.find(
    (row) => row.kind === "item" && row.label.startsWith("In 1 hour"),
  );
  await chooseMenuItem(ctx, (choice as { label: string }).label);
});
step("the thread is snoozed with the follow-up still queued", async (ctx: LimitWorld) => {
  expect(recorded(ctx, "snoozeThread")).toEqual([["t1", clock("11:00")]]);
  expect(statusText(ctx)).toStartWith("Snoozed until 11:00");
  await openListed(ctx, "Port tests");
  expect(sidebar(ctx).rows).toContainEqual(
    expect.objectContaining({ kind: "section", section: "snoozed" }),
  );
  expect(linesOf(messageItem(ctx, "message:run-2"))).toEqual([
    "⏸ queued · held",
    "also update the changelog",
  ]);
  const asked = ctx.fake!.calls.map((call) => call.method);
  expect(asked.filter((method) => /queue|sendReply/i.test(method))).toEqual([]);
});
