// providers/claude.feature: a long idle Claude thread compacts before the next message (the
// chip in the composer's footer: a click, Alt+H or the palette), and the compactions the MC
// starts itself stay quiet. The fake MC below offers and decides as the real one does
// (`HalC2.Claude.IdleCompaction`): what the client sends with the message is all it goes by.
import { expect } from "bun:test";
import { DEFAULT_SERVER_SETTINGS } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import { PROVIDERS } from "../fakeClient.ts";
import { listedRow } from "../threadUi.ts";
import { hostState, openThread, plain, recorded, timelineText } from "../threadWorld.ts";
import {
  addItem,
  NOW_MS,
  projection,
  setItem,
  setThread,
  settleRun,
  startRun,
  sync,
  time,
  turns,
} from "../turnWorld.ts";
import { clickObject, findObject, pressKey, settle, snapshot, typeText } from "../world.ts";
import { composer } from "./composer.steps.ts";
import { runPaletteCommand } from "./controls.steps.ts";
import { type StatusWorld, syncRow } from "./threads-status.steps.ts";
import { workingRow } from "./timeline-streaming.steps.ts";

type Mode = "onReturn" | "beforeCacheExpires" | "off";

interface CompactWorld extends StatusWorld {
  /** What the thread's row offers to compact, as the MC's `IdleCompaction.offer/1` has it. */
  offer?: { tokens: number; from: number } | null;
  /** The thread's row and the runs it had before the MC compacted it. */
  atRest?: unknown;
  sentText?: string;
  /** What "the user sends a message" does (timeline-holds.steps.ts). */
  send?: () => Promise<void>;
}

const HOUR = 3_600;
const CLAUDE = { instanceId: "claudeAgent", model: "claude-opus-5-5" };

/** The accounts as the MC serves them: Claude's says when its idle threads compact. */
const pushProviders = async (ctx: CompactWorld, idleCompaction: Mode) => {
  const claude = {
    instanceId: "claudeAgent",
    driver: "claudeAgent",
    displayName: "Claude",
    enabled: true,
    installed: true,
    status: "ready",
    idleCompaction,
    slashCommands: [],
    models: [{ slug: CLAUDE.model, name: "Opus 5.5", isCustom: false, capabilities: null }],
  };
  ctx.host!.dispatch("composer.providers.changed", [...PROVIDERS, claude] as never);
  await settle(ctx);
};

/** The thread's row, with the offer while the conversation it is for is at rest. */
const syncOffer = (ctx: CompactWorld) =>
  syncRow(ctx, {
    latestUserMessageAt: ctx.turns!.runs[0]!.requestedAt,
    ...(ctx.offer
      ? {
          compactOffer: {
            tokens: ctx.offer.tokens,
            from: time(ctx.offer.from),
            providerInstanceId: "claudeAgent",
          },
        }
      : {}),
  });

/** A run the MC starts with its own "/compact", as its messages say why. */
async function startCompaction(
  ctx: CompactWorld,
  idleCompaction: "onReturn" | "beforeCacheExpires",
) {
  await startRun(ctx, 40);
  Object.assign((await turns(ctx)).messages.at(-1)!, {
    text: "/compact",
    createdBy: "system",
    creationSource: "server",
    idleCompaction,
  });
  return addItem(ctx, "compaction", {
    id: "compaction-1",
    driver: "claudeAgent",
    status: "running",
    title:
      idleCompaction === "onReturn"
        ? "Compacting after being idle…"
        : "Compacting before the cache expires…",
  });
}

/** A run of the user's message `text`: started, or queued behind the compaction. */
async function startMessage(ctx: CompactWorld, text: string, status: "running" | "queued") {
  await startRun(ctx, 30, status);
  Object.assign((await turns(ctx)).messages.at(-1)!, { text });
  await sync(ctx);
}

/** The MC takes a message: it compacts first only if the client says the user left that on. */
function servesMessages(ctx: CompactWorld) {
  ctx.fake!.override("sendReply", async (_thread, text, _files, model, ...rest) => {
    const compactFirst = rest[5] === true;
    ctx.sentText = text;
    if (model) await setThread(ctx, { modelSelection: model });
    if (/^\/compact(\s|$)/.test(text)) {
      await startMessage(ctx, text, "running");
      await addItem(ctx, "compaction", { driver: "claudeAgent", status: "running" });
    } else if (compactFirst && ctx.offer) {
      await startCompaction(ctx, "onReturn");
      await startMessage(ctx, text, "queued");
    } else await startMessage(ctx, text, "running");
    ctx.offer = null;
    return undefined;
  });
}

/** A Claude thread whose last turn left `tokens` of history and ended `idleSeconds` ago. */
async function idleThread(ctx: CompactWorld, tokens: number, idleSeconds: number) {
  if (!ctx.app) {
    ctx.columns = 130;
    await openThread(ctx, undefined, { providers: PROVIDERS });
  }
  const documents = (ctx as { settingsFixture?: { documents: Map<string, any> } }).settingsFixture;
  const mode: Mode = documents?.documents.get("")?.settings.idleCompaction ?? "onReturn";
  await turns(ctx);
  ctx.nowMs = NOW_MS;
  await setThread(ctx, { modelSelection: CLAUDE, providerInstanceId: "claudeAgent" });
  await startRun(ctx, idleSeconds + 300);
  await addItem(ctx, "assistant_message", { text: "Tax is added to the cart." });
  await settleRun(ctx, "completed", 300);
  // The cache Claude wrote lasts an hour; a short conversation is offered nothing.
  const from = NOW_MS - idleSeconds * 1000 + HOUR * 1000;
  ctx.offer = tokens >= 100_000 ? { tokens, from } : null;
  servesMessages(ctx);
  await pushProviders(ctx, mode);
  await syncOffer(ctx);
}

const chip = (ctx: CompactWorld) => plain(composer(ctx).footer.compact);
const longIdle = (ctx: CompactWorld) => idleThread(ctx, 140_000, 2 * HOUR);

async function send(ctx: CompactWorld, text: string) {
  await typeText(ctx, text);
  await settle(ctx);
  await pressKey(ctx, "Enter");
  await settle(ctx);
}

/** What each message went with: its text, and whether it asked to compact first. */
const sends = (ctx: CompactWorld) =>
  recorded(ctx, "sendReply").map((args) => [args[1], args[9] === true]);

async function offers(ctx: CompactWorld, text: string) {
  expect(chip(ctx)).toContain(text);
  expect(await snapshot(ctx)).toContain(text);
}

async function offersNothing(ctx: CompactWorld) {
  expect(composer(ctx).footer.compact).toBeNull();
  expect(await snapshot(ctx)).not.toMatch(/(Compact|Keep) \d+k/);
}

/** The compaction ends, and the MC starts what waits behind it. */
async function compactionEnds(ctx: CompactWorld, why: "onReturn" | "beforeCacheExpires") {
  const fixture = await turns(ctx);
  const run = fixture.runs.find((entry) => entry.userMessageId === "message:run-2")!;
  await setItem(ctx, "compaction-1", {
    status: "completed",
    title:
      why === "onReturn"
        ? "Context compacted after being idle"
        : "Context automatically compacted before cache expiry",
    beforeTokenCount: 140_000,
    afterTokenCount: 1_192,
  });
  Object.assign(run, { status: "completed", completedAt: time(NOW_MS - 20_000) });
  const next = fixture.runs.find((entry) => entry.status === "queued");
  if (next) Object.assign(next, { status: "running", startedAt: time(NOW_MS - 10_000) });
  await sync(ctx);
}

// --- the offer, and what the message goes with ---------------------------------------------

step(
  /^a Claude thread with (?<tokens>[\d,]+) tokens of history (?:that )?has been idle for (?<n>\d+) (?<unit>hours|minutes)$/,
  (ctx: CompactWorld, tokens: string, n: string, unit: string) =>
    idleThread(ctx, Number(tokens.replaceAll(",", "")), Number(n) * (unit === "hours" ? HOUR : 60)),
);

step("the composer offers {string} for the next send", offers);

step("the conversation is compacted first", async (ctx: CompactWorld) => {
  expect(sends(ctx)).toEqual([[ctx.sentText, true]]);
  expect(await workingRow(ctx)).toContain("Compacting after being idle…");
});

step("{string} is sent once compaction finishes", async (ctx: CompactWorld, text: string) => {
  const waiting = () => ctx.thread!.messages.find((message) => message.text === text)!;
  expect(waiting()).toHaveProperty("queued");
  await compactionEnds(ctx, "onReturn");
  expect(waiting()).not.toHaveProperty("queued");
  expect(await workingRow(ctx)).toContain("Working for");
  expect(timelineText(ctx)).toContain(text);
});

step(
  "the composer offers {string} on a long idle Claude thread",
  async (ctx: CompactWorld, text: string) => {
    await longIdle(ctx);
    await offers(ctx, text);
  },
);

step(
  "the user switches it to {string} and sends {string}",
  async (ctx: CompactWorld, kept: string, text: string) => {
    await pressKey(ctx, "Alt+h");
    await settle(ctx);
    await offers(ctx, kept);
    // A click and the palette switch it as the key does.
    await clickObject(ctx, "composerCompactFirst");
    await settle(ctx);
    await offers(ctx, "Compact 140k");
    await runPaletteCommand(ctx, "Keep the full history for the next message");
    await offers(ctx, kept);
    await send(ctx, text);
  },
);

step(
  "{string} is sent with the full history and nothing is compacted",
  async (ctx: CompactWorld, text: string) => {
    expect(sends(ctx)).toEqual([[text, false]]);
    expect(await workingRow(ctx)).toContain("Working for");
    expect(await snapshot(ctx)).not.toContain("Compacting");
  },
);

step("the choice is cleared once that turn starts", async (ctx: CompactWorld) => {
  await offersNothing(ctx);
  // The thread rests again, as long: compacting is on as at first.
  await settleRun(ctx, "completed", 20);
  ctx.offer = { tokens: 140_000, from: NOW_MS - 1 };
  await syncOffer(ctx);
  await offers(ctx, "Compact 140k");
});

step(
  "the user switched the compact chip to {string} on a long idle Claude thread",
  async (ctx: CompactWorld, kept: string) => {
    await longIdle(ctx);
    await pressKey(ctx, "Alt+h");
    await settle(ctx);
    await offers(ctx, kept);
  },
);

step("the send fails", async (ctx: CompactWorld) => {
  ctx.fake!.override("sendReply", () => Promise.reject(new Error("The disk is full.")));
  await send(ctx, "Carry on");
  expect(composer(ctx).notice).toContain("The disk is full.");
});

step("the chip still says {string}", async (ctx: CompactWorld, kept: string) => {
  await offers(ctx, kept);
  // Sent again, it still goes with the full history.
  servesMessages(ctx);
  await pressKey(ctx, "Enter");
  await settle(ctx);
  expect(sends(ctx)).toEqual([
    ["Carry on", false],
    ["Carry on", false],
  ]);
});

step(
  "a long idle Claude thread that would compact before its next Claude send",
  async (ctx: CompactWorld) => {
    await longIdle(ctx);
    await offers(ctx, "Compact 140k");
    ctx.send = () => send(ctx, "Carry on");
  },
);

step("the user switches the thread's model to Codex", async (ctx: CompactWorld) => {
  ctx.host!.dispatch("composer.model.select", { instanceId: "codex", model: "gpt-5" });
  await settle(ctx);
  expect(plain(composer(ctx).footer.model)).toContain("GPT-5");
});

step("the compact chip disappears from the composer", offersNothing);

step(
  "the thread hands off to Codex immediately without compacting Claude first",
  async (ctx: CompactWorld) => {
    expect(sends(ctx)).toEqual([["Carry on", false]]);
    expect(recorded(ctx, "sendReply")[0]![3]).toMatchObject({ instanceId: "codex" });
    expect((await turns(ctx)).runs.at(-1)).toMatchObject({ status: "running" });
    expect(await snapshot(ctx)).not.toContain("Compacting");
  },
);

step("the composer offers no compact chip", offersNothing);

step("the next message is sent as it is", async (ctx: CompactWorld) => {
  await send(ctx, "Carry on");
  expect(sends(ctx)).toEqual([["Carry on", false]]);
});

step("the thread is compacted once, with those instructions", async (ctx: CompactWorld) => {
  expect(sends(ctx)).toEqual([["/compact keep the API notes", false]]);
  const compactions = (await turns(ctx)).items.filter((item) => item.type === "compaction");
  expect(compactions).toHaveLength(1);
});

step(
  "the conversation is compacted first and then {string} is sent",
  async (ctx: CompactWorld, text: string) => {
    expect(sends(ctx)).toEqual([[text, true]]);
    await compactionEnds(ctx, "onReturn");
    expect((await turns(ctx)).runs.map((run) => run.status)).toEqual([
      "completed",
      "completed",
      "running",
    ]);
  },
);

// --- what the timeline shows of it -----------------------------------------------------------

step("the timeline shows no {string} message", async (ctx: CompactWorld, text: string) => {
  expect(timelineText(ctx)).not.toContain(text);
  expect(await snapshot(ctx)).not.toContain(text);
});

step(
  "the working row reads {string} while {string} waits",
  async (ctx: CompactWorld, reads: string, text: string) => {
    expect(await workingRow(ctx)).toContain(reads);
    // One status: no divider of its own, and no "Working for".
    const screen = await snapshot(ctx);
    expect(screen.split("Compacting")).toHaveLength(2);
    expect(screen).not.toContain("Working for");
    expect(ctx.thread!.messages.find((message) => message.text === text)).toHaveProperty("queued");
  },
);

const TOKENS = "140k → 1.2k tokens";

step(
  "once it ends the divider reads {string} with the token counts before and after",
  async (ctx: CompactWorld, reads: string) => {
    await compactionEnds(ctx, "onReturn");
    const screen = await snapshot(ctx);
    const divider = screen.split("\n").find((line) => line.includes(reads));
    expect(divider, screen).toContain(TOKENS);
    expect(screen).not.toContain("Compacting");
    expect(timelineText(ctx)).not.toContain("/compact");
  },
);

// --- the MC compacts it before the cache expires ----------------------------------------------

step(
  "idle Claude threads are compacted before their prompt cache expires",
  async (ctx: CompactWorld) => {
    ctx.columns = 130;
    await openThread(ctx, undefined, {
      providers: PROVIDERS,
      getServerConfig: async () =>
        ({
          settings: DEFAULT_SERVER_SETTINGS,
          environment: { capabilities: { threadVisitedTracking: true } },
        }) as never,
    });
    await pushProviders(ctx, "beforeCacheExpires");
  },
);

const row = (ctx: CompactWorld) => listedRow(ctx, ctx.thread!.title)!.thread;

/** The row as the MC sends it all the while: its last turn is still the user's. */
const quietRow = (ctx: CompactWorld) => {
  const [run] = ctx.turns!.runs;
  return syncRow(ctx, {
    latestRunId: run!.id,
    latestRunRequestedAt: run!.requestedAt,
    latestRunStartedAt: run!.startedAt,
    latestRunCompletedAt: run!.completedAt,
    activeRunId: null,
    activityRunStatus: null,
    activityRunStartedAt: null,
    status: run!.status,
    latestUserMessageAt: run!.requestedAt,
  });
};

async function compactsQuietly(ctx: CompactWorld) {
  await idleThread(ctx, 140_000, 58 * 60);
  await pushProviders(ctx, "beforeCacheExpires");
  ctx.atRest = row(ctx);
  ctx.offer = null;
  await startCompaction(ctx, "beforeCacheExpires");
  await quietRow(ctx);
}

step("the MC compacts the idle thread {string}", async (ctx: CompactWorld, id: string) => {
  await compactsQuietly(ctx);
  expect(ctx.thread!.id as string).toBe(id);
});

step(
  "{string} does not show as Working in the sidebar and does not move",
  async (ctx: CompactWorld, id: string) => {
    expect(row(ctx)).toEqual(ctx.atRest as never);
    expect(row(ctx)).toMatchObject({ threadId: id, section: "active" });
    expect(await workingRow(ctx)).toContain("Compacting before the cache expires…");
    await compactionEnds(ctx, "beforeCacheExpires");
    await quietRow(ctx);
    expect(row(ctx)).toEqual(ctx.atRest as never);
  },
);

// The terminal raises none of its own: a finished turn it tells of is an unread row, and the
// open thread's latest turn, which are the user's still.
step("no notification says {string} is done", async (ctx: CompactWorld, _id: string) => {
  expect(ctx.thread!.latestTurn).toMatchObject({ turnId: "run-1" });
  expect(row(ctx).statusLabel ?? "").not.toContain("Done");
  expect(hostState(ctx, "timeline").working).toBeNull();
});

step(
  /^the timeline of "(?<id>[^"]+)" shows "(?<reads>[^"]+)" with the token counts$/,
  async (ctx: CompactWorld, _id: string, reads: string) => {
    const screen = await snapshot(ctx);
    const divider = screen.split("\n").find((line) => line.includes(reads));
    expect(divider, screen).toContain(TOKENS);
    expect(timelineText(ctx)).not.toContain("/compact");
  },
);

step(
  "the MC's compaction of the idle thread {string} fails",
  async (ctx: CompactWorld, _id: string) => {
    await compactsQuietly(ctx);
    await setItem(ctx, "compaction-1", { status: "failed", title: "Context compaction failed" });
    await addItem(ctx, "error", {
      status: "failed",
      title: "Compaction failed",
      failure: {
        class: "provider_error",
        code: "compaction_failed",
        message: "Prompt is too long",
        retryable: false,
      },
    });
    await settleRun(ctx, "failed", 10);
    await syncRow(ctx, { lastError: "Prompt is too long", lastErrorClass: "provider_error" });
  },
);

step(
  "{string} shows the failure in the sidebar and the timeline",
  async (ctx: CompactWorld, _id: string) => {
    expect(row(ctx).statusLabel).toContain("Failed");
    const screen = await snapshot(ctx);
    expect(screen).toContain("Compaction failed");
    expect(screen).toContain("Prompt is too long");
    expect(ctx.thread!.latestTurn).toMatchObject({ turnId: "run-2", state: "error" });
  },
);

step("the user has read {string}", async (ctx: CompactWorld, _id: string) => {
  await idleThread(ctx, 140_000, 58 * 60);
  await setThread(ctx, { lastVisitedAt: time(NOW_MS - 60_000) });
  await syncOffer(ctx);
  expect(row(ctx).unread).toBe(false);
});

step("the MC compacted the idle thread {string}", async (ctx: CompactWorld, _id: string) => {
  ctx.offer = null;
  await startCompaction(ctx, "beforeCacheExpires");
  await compactionEnds(ctx, "beforeCacheExpires");
  await quietRow(ctx);
  expect(row(ctx).unread).toBe(false);
});

step("{string} is unread on every device", async (ctx: CompactWorld, id: string) => {
  expect(recorded(ctx, "markThreadUnread")).toEqual([[id]]);
  // The MC puts the mark just before the user's turn ended, and its rows say so everywhere.
  const ended = projection(ctx).runs[0]!.completedAt!;
  await setThread(ctx, { lastVisitedAt: time(Number(ended.epochMilliseconds) - 1) });
  await quietRow(ctx);
  expect(row(ctx).unread).toBe(true);
});

// --- the setting ------------------------------------------------------------------------------

step(
  "a long idle Claude thread was not compacted before its prompt cache expired",
  (ctx: CompactWorld) => longIdle(ctx),
);

step("the user returns to the thread", async (ctx: CompactWorld) => {
  const mode = plain(composer(ctx).footer.model);
  expect(mode).toContain("Opus");
});

step("the composer offers to compact on the next send", async (ctx: CompactWorld) => {
  await offers(ctx, "Compact 140k");
  await send(ctx, "Carry on");
  expect(sends(ctx)).toEqual([["Carry on", true]]);
});

step(
  "the thread was already compacted before its prompt cache expired",
  async (ctx: CompactWorld) => {
    // As the MC did at 58 minutes: the summary is what is left, and there is nothing to offer.
    ctx.offer = null;
    await startCompaction(ctx, "beforeCacheExpires");
    await compactionEnds(ctx, "beforeCacheExpires");
    await quietRow(ctx);
    await offersNothing(ctx);
    expect(await snapshot(ctx)).toContain("Context automatically compacted before cache expiry");
  },
);

step("the composer offers no compact chip and nothing is compacted", async (ctx: CompactWorld) => {
  // The row still says what it holds: the choice is what hides the chip.
  expect(ctx.offer).not.toBeNull();
  await offersNothing(ctx);
  await send(ctx, "Carry on");
  expect(sends(ctx)).toEqual([["Carry on", false]]);
  expect(findObject(ctx, "composerCompactFirst").get("visible")).toBe(false);
});
