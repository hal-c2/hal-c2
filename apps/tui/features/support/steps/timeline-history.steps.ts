// features/timeline/scrolling-and-links.feature on the terminal client: threads too long
// to load whole. The real client (streamSyncWorld.ts) opens them from a fake MC that sends
// the newest 150 items, inside a turn when it ran more, and the rest in pages; steps read
// both what crossed the wire and what the timeline shows.
import { expect } from "bun:test";

import { step } from "../../steps.ts";
import { synced, type Synced, type SyncWorld } from "../streamSyncWorld.ts";
import { clickText, settle, timelineText } from "../threadWorld.ts";
import {
  addItem,
  itemsOf,
  lastOf,
  linesOf,
  putCommands,
  setThread,
  settleRun,
  startRun,
  turns,
} from "../turnWorld.ts";
import { pressKey, snapshot, typeText } from "../world.ts";

interface HistoryWorld extends SyncWorld {
  /** The title of the thread the fake MC serves once the user opens it. */
  served?: string;
}

/** The turn items a client asks for at a time (client-runtime's THREAD_WINDOW_ITEMS). */
const PAGE = 150;

/** Text that fills the view: a timeline with room in it loads earlier turns by itself. */
const TALL = Array.from({ length: 60 }, (_, line) => `Line ${line} of the report.`).join("\n\n");

/** A finished turn: the user's `asked` (null: an agent started it), `calls` commands, a reply. */
async function turn(
  ctx: HistoryWorld,
  asked: string | null,
  from: number,
  calls: number,
  reply?: string,
) {
  const run = await startRun(ctx, 60 * 60 - from, "running");
  const { messages } = await turns(ctx);
  if (asked === null) messages.pop();
  else messages[messages.length - 1] = { ...messages.at(-1)!, text: asked };
  await putCommands(ctx, from, calls);
  await addItem(ctx, "assistant_message", {
    id: `reply-${run}`,
    text: reply ?? `Reply of ${run}.`,
  });
  await settleRun(ctx, "completed", calls);
}

/** The thread as its MC sends it to the client, which pages it for the shell. */
async function open(ctx: HistoryWorld): Promise<Synced> {
  const state = await synced(ctx);
  const { client } = state;
  ctx.fake!.override("loadOlderThreadTurns", (id, goal) => client.loadOlderThreadTurns(id, goal));
  ctx.fake!.override("interrupt", (id, runId) => client.interrupt(id, runId));
  ctx.fake!.override("sendReply", (...args) => client.sendReply(...args));
  return state;
}

/** `the user opens "Fix login"` (files.steps.ts), for a thread a step here left with its MC. */
export const servedThreadOpener = (ctx: HistoryWorld, title: string) =>
  ctx.served === title ? async () => void (await open(ctx)) : null;

/** The commands the client holds, by number, in the order it shows them. */
const loadedCalls = (ctx: HistoryWorld): number[] =>
  ctx.thread!.activities.flatMap((activity) => {
    const call = /cart-(\d+)/.exec(JSON.stringify(activity.payload));
    return call ? [Number(call[1])] : [];
  });
const numbers = (from: number, count: number) => Array.from({ length: count }, (_, n) => from + n);

const calls = (rows: ReadonlyArray<string>) =>
  rows.filter((row) => row.startsWith("turn-item:call-"));
const threadSub = (ctx: HistoryWorld) => ctx.synced!.mc.subs[0]!;
const loadingEnds = async (ctx: HistoryWorld, what: string) => {
  await ctx.synced!.until(() => ctx.page?.loadingOlder === false, what);
  await settle();
};
const foldLines = (ctx: HistoryWorld) => itemsOf(ctx, "fold").map((item) => linesOf(item)[0]!);

// --- a last turn of many tool calls -------------------------------------------------------

step(
  "the last turn of {string} ran {int} tool calls after the user's message",
  async (ctx: HistoryWorld, title: string, count: number) => {
    await setThread(ctx, { title });
    await turn(ctx, "Why does the login fail?", 0, 5);
    await turn(ctx, "Fix the login", 1000, count);
    ctx.served = title;
  },
);

step("the user's last message is shown", (ctx: HistoryWorld) => {
  expect(threadSub(ctx).rows).toContain("message:message:run-2");
  expect(timelineText(ctx).join("\n")).toContain("Fix the login");
});

step(
  "the turn's work is shown folded, with up to {int} of its items loaded",
  (ctx: HistoryWorld, most: number) => {
    const sent = threadSub(ctx).rows!.filter((row) => row.startsWith("turn-item:"));
    // The reply and the newest calls: nothing of the turn before, which is not asked for either.
    expect(sent).toHaveLength(most);
    expect(sent).toContain("turn-item:reply-run-2");
    expect(loadedCalls(ctx)).toEqual(numbers(1000 + 600 - (most - 1), most - 1));
    expect(threadSub(ctx).pages).toEqual([]);
    expect(foldLines(ctx)).toHaveLength(1);
    expect(foldLines(ctx)[0]).toStartWith("▸ Worked for 10m");
    expect(itemsOf(ctx, "work")).toEqual([]);
    expect(timelineText(ctx).join("\n")).toContain("Reply of run-2.");
  },
);

// --- opening a turn that is loaded in part -------------------------------------------------

const BIG_TURN = 500;

step(
  "a finished turn of {string} holds more work items than were loaded",
  async (ctx: HistoryWorld, title: string) => {
    await setThread(ctx, { title });
    await turn(ctx, "Why does the login fail?", 0, 5);
    await turn(ctx, "Fix the login", 1000, BIG_TURN);
    await open(ctx);
    expect(loadedCalls(ctx)).toHaveLength(PAGE - 1);
  },
);

step("the user expands its work", async (ctx: HistoryWorld) => {
  ctx.synced!.mc.holdPages();
  await clickText(ctx, linesOf(lastOf(ctx, "fold"))[0]!.slice(2));
  await ctx.synced!.mc.until(() => ctx.synced!.mc.held === 1, "the client to ask for the rest");
  await settle();
});

step("the user sees that its items are loading", (ctx: HistoryWorld) => {
  expect(timelineText(ctx)).toContain(
    `▴ Loading ${BIG_TURN + 1 - PAGE} earlier items of this turn…`,
  );
  expect(loadedCalls(ctx)).toHaveLength(PAGE - 1);
});

step("its items are shown once they arrive", async (ctx: HistoryWorld) => {
  const { mc, until } = ctx.synced!;
  mc.releaseHeld();
  await until(() => loadedCalls(ctx).length === 2 * PAGE - 1, "the first page of the turn");
  await settle();
  expect(loadedCalls(ctx)).toEqual(numbers(1000 + BIG_TURN - 2 * PAGE + 1, 2 * PAGE - 1));
  expect(timelineText(ctx).join("\n")).toContain(`Ran ${2 * PAGE - 1} commands`);
  // The rest is on its way too, a page after another.
  await mc.until(() => mc.held === 1, "the client to ask for the next page");
  expect(timelineText(ctx)).toContain(
    `▴ Loading ${BIG_TURN + 1 - 2 * PAGE} earlier items of this turn…`,
  );
});

step("a failed load can be retried", async (ctx: HistoryWorld) => {
  const { mc, until } = ctx.synced!;
  const rest = `${BIG_TURN + 1 - 2 * PAGE} earlier items of this turn`;
  mc.drop(true);
  await loadingEnds(ctx, "the load to end with its connection");
  await clickText(ctx, `Load ${rest}`);
  await until(() => ctx.page?.error != null, "the load to fail");
  await settle();
  expect(timelineText(ctx)).toContain(`▴ Could not load ${rest} · Retry`);
  mc.releasePages();
  mc.reachable();
  await mc.until(() => mc.live === 1, "the client to follow the thread again");
  await clickText(ctx, "Retry");
  await until(() => ctx.page?.partialTurn === null, "the rest of the turn");
  await settle();
  expect(loadedCalls(ctx)).toEqual(numbers(1000, BIG_TURN));
  const shown = timelineText(ctx).join("\n");
  expect(shown).toContain(`Ran ${BIG_TURN} commands`);
  expect(shown).not.toContain("of this turn");
  // Only the turn was asked for: the one before it still waits for the user.
  expect(shown).toContain("Load earlier turns");
});

// --- earlier turns, a bounded page at a time -------------------------------------------------

/** The user scrolls up to `text` and clicks it. */
async function clickAbove(ctx: HistoryWorld, text: string) {
  for (let page = 0; page < 10 && !(await snapshot(ctx)).includes(text); page += 1) {
    await pressKey(ctx, "PgUp");
  }
  await clickText(ctx, text);
}

const loadEarlierOnce = async (ctx: HistoryWorld) => {
  await clickAbove(ctx, "Load earlier turns");
  await loadingEnds(ctx, "the earlier turns");
  expect(ctx.fake!.calls.filter((call) => call.method === "loadOlderThreadTurns")).toHaveLength(1);
};

/** The pages of the one request: each bounded, together with what was loaded all of the calls. */
const expectPages = (ctx: HistoryWorld, sizes: ReadonlyArray<number>) => {
  const { pages, rows } = threadSub(ctx);
  expect(pages.map((page) => page.items)).toEqual(sizes.map(() => PAGE));
  expect(
    pages.map((page) => page.rows.filter((row) => row.startsWith("turn-item:")).length),
  ).toEqual([...sizes]);
  // No call is sent twice, and none is left out between two pages.
  const sent = [...pages.map((page) => page.rows), rows!].flatMap((part) => calls(part));
  expect(new Set(sent).size).toBe(sent.length);
};

step(
  "the turns loaded in {string} start in the middle of a long run of tool calls",
  async (ctx: HistoryWorld, title: string) => {
    await setThread(ctx, { title });
    await turn(ctx, "Why does the login fail?", 0, 400);
    await turn(ctx, "Fix the login", 1000, 20);
    await turn(ctx, "And the logout", 2000, 200);
    await open(ctx);
    expect(ctx.page).toMatchObject({ hasMore: true, partialTurn: { turnId: "run-3" } });
    expect(timelineText(ctx).join("\n")).not.toContain("Why does the login fail?");
  },
);

step("the user loads earlier turns once", loadEarlierOnce);

step(
  "earlier history keeps loading, a bounded page at a time, until the user message that started the run",
  (ctx: HistoryWorld) => {
    // The rest of the last run, then the runs before it: the first is long, and is whole too.
    expectPages(ctx, [51, 150, 150, 122]);
    expect(loadedCalls(ctx)).toEqual([
      ...numbers(0, 400),
      ...numbers(1000, 20),
      ...numbers(2000, 200),
    ]);
    const shown = timelineText(ctx);
    const at = (text: string) => shown.findIndex((line) => line.includes(text));
    expect(at("Why does the login fail?")).toBeGreaterThanOrEqual(0);
    expect(at("Why does the login fail?")).toBeLessThan(at("Reply of run-1."));
    expect(ctx.page).toMatchObject({ hasMore: false, partialTurn: null, error: null });
  },
);

step(
  "an older completed agent-started run spans several activity-only history pages before its turn start",
  async (ctx: HistoryWorld) => {
    await setThread(ctx, { title: "Nightly audit" });
    await turn(ctx, null, 0, 400);
    await turn(ctx, "Fix what it found", 1000, PAGE - 1, TALL);
    await open(ctx);
    expect(ctx.page).toMatchObject({ hasMore: true, partialTurn: null });
    expect(loadedCalls(ctx)).toEqual(numbers(1000, PAGE - 1));
  },
);

step('the user clicks "Load earlier turns" once', loadEarlierOnce);

step(
  "HAL-C2 continues loading through the activity-only pages until the turn start appears",
  async (ctx: HistoryWorld) => {
    expectPages(ctx, [150, 150, 101]);
    expect(loadedCalls(ctx)).toEqual([...numbers(0, 400), ...numbers(1000, PAGE - 1)]);
    // Its fold holds the run from its first call: opening it leaves nothing to load.
    expect(foldLines(ctx)).toHaveLength(2);
    await clickAbove(ctx, foldLines(ctx)[0]!.slice(2));
    expect(timelineText(ctx).join("\n")).toContain("Ran 400 commands");
    expect(timelineText(ctx).join("\n")).not.toContain("of this turn");
  },
);

const NOTES = [100, 200, 300, 400];

step(
  "a long thread was started by an agent with no user turn and has earlier messages and work rows",
  async (ctx: HistoryWorld) => {
    await setThread(ctx, { title: "Nightly audit" });
    await startRun(ctx, 60 * 60, "running");
    (await turns(ctx)).messages.pop();
    for (const [part, end] of NOTES.entries()) {
      await putCommands(ctx, part * 100, 100);
      await addItem(ctx, "assistant_message", { id: `note-${end}`, text: `Checked ${end}.` });
    }
    await settleRun(ctx, "completed", 60);
    await open(ctx);
  },
);

step(
  'the user clicks "Load earlier turns" from the initial snapshot',
  async (ctx: HistoryWorld) => {
    expect(threadSub(ctx).rows!.filter((row) => row.startsWith("turn-item:"))).toHaveLength(PAGE);
    await loadEarlierOnce(ctx);
  },
);

step(
  "the MC resolves the cursor against the unfolded rows and returns the adjacent earlier page without dropping middle messages",
  async (ctx: HistoryWorld) => {
    expectPages(ctx, [150, 104]);
    expect(loadedCalls(ctx)).toEqual(numbers(0, 400));
    await clickText(ctx, foldLines(ctx)[0]!.slice(2));
    const shown = timelineText(ctx).filter((line) => /^Checked \d+\.$/.test(line.trim()));
    expect(shown.map((line) => line.trim())).toEqual(NOTES.map((end) => `Checked ${end}.`));
  },
);

// --- a slow connection holds up nothing else ---------------------------------------------------

step(
  "the user is loading earlier turns of {string} over a slow connection",
  async (ctx: HistoryWorld, title: string) => {
    await setThread(ctx, { title });
    await turn(ctx, "Why does the login fail?", 0, 200);
    await startRun(ctx, 30);
    await putCommands(ctx, 1000, PAGE);
    await addItem(ctx, "assistant_message", { id: "so-far", text: TALL });
    const { mc } = await open(ctx);
    mc.holdPages();
    await clickAbove(ctx, "Load earlier turns");
    await mc.until(() => mc.held === 1, "the client to ask for earlier turns");
    await settle();
    expect(timelineText(ctx).join("\n")).toContain("Loading earlier turns");
  },
);

step(
  "the user stops the running turn and sends {string}",
  async (ctx: HistoryWorld, text: string) => {
    await pressKey(ctx, "Ctrl+X");
    await pressKey(ctx, "i");
    await settle();
    await typeText(ctx, text);
    await settle();
    await pressKey(ctx, "Enter");
    await settle();
  },
);

step(
  "the stop and the message reach the MC without waiting for the earlier turns",
  async (ctx: HistoryWorld) => {
    const { mc } = ctx.synced!;
    await mc.until(() => mc.commands.length >= 2, "the stop and the message");
    expect(mc.commands).toMatchObject([
      { type: "run.interrupt", runId: "run-2" },
      { type: "message.dispatch", text: "try again" },
    ]);
    // The page the user asked for is still on its way.
    expect(mc.held).toBe(1);
    expect(threadSub(ctx).pages).toEqual([]);
    expect(ctx.page?.loadingOlder).toBe(true);
  },
);
