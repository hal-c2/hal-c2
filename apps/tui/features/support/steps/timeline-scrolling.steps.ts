// features/timeline/scrolling-and-links.feature on the terminal client: a long
// thread read through the real timeline view (a scroll view over the host's
// rows), its scroll offset read back from the QML object.
import { expect, setSystemTime } from "bun:test";
import type { OrchestrationThread } from "@hal-c2/contracts";

import { step } from "../../steps.ts";
import { recordingEditor } from "./timeline-singles.steps.ts";
import { thread } from "../fakeClient.ts";
import { threadKey } from "../../../src/host/sidebarState.ts";
import {
  hostState,
  latestTurn,
  message,
  numberedLines,
  openThread,
  plain,
  recorded,
  settle,
  timelineText,
  updateThread,
  type ThreadWorld,
} from "../threadWorld.ts";
import { findObject, pressKey, snapshot, typeText } from "../world.ts";
import { statusText } from "../threadUi.ts";
import { KEYMAP_LAYERS } from "../../../src/keymap.ts";
import { synced, type SyncWorld } from "../streamSyncWorld.ts";
import { addCommand, startRun } from "../turnWorld.ts";

export interface ScrollWorld extends ThreadWorld {
  /** The offset the view was at when a step noted it. */
  offset?: number;
  /** The reply the agent is writing, as it stands. */
  reply?: string;
  /** A message being read and the screen row it sat on. */
  anchor?: { text: string; row: number };
}

const LONG = 40;

export const timelineView = (ctx: ScrollWorld) => findObject(ctx, "timeline");
export const offset = (ctx: ScrollWorld) => Number(timelineView(ctx).get("contentY"));
/** Rows between the bottom of the view and the bottom of the content. */
const fromEnd = (ctx: ScrollWorld) => {
  const view = timelineView(ctx);
  return Number(view.get("contentHeight")) - Number(view.get("layoutHeight")) - offset(ctx);
};
export const atEnd = (ctx: ScrollWorld) => fromEnd(ctx) <= 1;

export const replies = (count: number, prefix = "Reply", from = 0) =>
  Array.from({ length: count }, (_, i) =>
    message(
      `${prefix}-${i}`,
      "assistant",
      `${prefix} ${i}\n\nSecond paragraph of ${prefix} ${i}.`,
      from + i,
    ),
  );

export async function render(ctx: ScrollWorld) {
  await snapshot(ctx);
  await snapshot(ctx);
}

export async function scrollUp(ctx: ScrollWorld, pages = 2) {
  for (let i = 0; i < pages; i += 1) {
    await pressKey(ctx, "PgUp");
    await snapshot(ctx);
  }
  expect(atEnd(ctx)).toBe(false);
  ctx.offset = offset(ctx);
}

/** The agent's reply, still streaming, with `text` written so far. */
async function writeReply(ctx: ScrollWorld, text: string) {
  ctx.reply = text;
  await updateThread(ctx, (detail) => ({
    messages: [
      ...detail.messages.filter((entry) => entry.id !== "m-live"),
      message("m-live", "assistant", text, 90, { streaming: true }),
    ],
  }));
  await render(ctx);
}

function addThread(ctx: ScrollWorld, id: string, title: string): string {
  const current = ctx.fake!.latestShell();
  const row = { ...current.threads[0]!, id, title } as (typeof current.threads)[number];
  ctx.fake!.emitShell({ ...current, threads: [...current.threads, row] });
  return threadKey(id as never);
}

async function open(ctx: ScrollWorld, key: string) {
  ctx.host!.dispatch("thread.open", { key });
  await settle();
}

const detailOf = (id: string, title: string, messages: OrchestrationThread["messages"]) =>
  ({ ...thread(), id, title, messages }) as unknown as OrchestrationThread;

// --- following -------------------------------------------------------------------------

step("the user is looking at a long thread in {string}", async (ctx: ScrollWorld) => {
  ctx.hostOptions = { ...ctx.hostOptions, ...recordingEditor(ctx) };
  await openThread(ctx, { ...thread(), messages: replies(LONG) } as never);
  await render(ctx);
  expect(Number(timelineView(ctx).get("contentHeight"))).toBeGreaterThan(
    Number(timelineView(ctx).get("layoutHeight")) * 2,
  );
});

step("the user is at the end of the thread", async (ctx: ScrollWorld) => {
  expect(atEnd(ctx)).toBe(true);
});

step("the agent writes more of its reply", async (ctx: ScrollWorld) => {
  await writeReply(ctx, "Tax is computed per line.");
  await writeReply(ctx, "Tax is computed per line.\n\nThen it is added to the total.");
});

step("the new text stays in view", async (ctx: ScrollWorld) => {
  expect(await snapshot(ctx)).toContain("Then it is added to the total.");
  expect(atEnd(ctx)).toBe(true);
});

step("a reply with a table sits just above the end", async (ctx: ScrollWorld) => {
  const table = "| item | price |\n| --- | --- |\n| cart | 10 |\n| tax | 2 |";
  await updateThread(ctx, (detail) => ({
    messages: [
      ...detail.messages,
      message("m-table", "assistant", table, 80),
      message("m-last", "assistant", "That is the table.", 81),
    ],
  }));
  await render(ctx);
  expect(atEnd(ctx)).toBe(true);
  ctx.offset = offset(ctx);
});

step("nothing new is written", async (ctx: ScrollWorld) => {
  for (let i = 0; i < 3; i += 1) {
    await settle();
    await snapshot(ctx);
  }
});

step("the view does not move", (ctx: ScrollWorld) => {
  expect(offset(ctx)).toBe(ctx.offset!);
});

step("the timeline is following a streaming reply", async (ctx: ScrollWorld) => {
  const cell = "a long description of what this part of the cart costs";
  await writeReply(ctx, `| item | why |\n| --- | --- |\n| cart | ${cell} |\n| tax | ${cell} |`);
  expect(atEnd(ctx)).toBe(true);
});

/** One wheel event over the row that shows `text`. */
async function wheelOver(ctx: ScrollWorld, text: string, direction: "up" | "right") {
  const y = (await snapshot(ctx)).split("\n").findIndex((row) => row.includes(text));
  expect(y).toBeGreaterThanOrEqual(0);
  await ctx.app!.mockMouse.scroll(50, y, direction);
  await settle();
}

step(
  "the user scrolls horizontally across a table with a slight upward drift",
  async (ctx: ScrollWorld) => {
    // The clock stands still over the swipe, so its events are as close as a trackpad's.
    setSystemTime(new Date());
    try {
      for (const direction of ["right", "right", "up", "right", "up", "right"] as const)
        await wheelOver(ctx, "tax", direction);
    } finally {
      setSystemTime();
    }
  },
);

step("the timeline keeps following new text", async (ctx: ScrollWorld) => {
  expect(atEnd(ctx)).toBe(true);
  await writeReply(ctx, `${ctx.reply}\n\nThe totals are checked.`);
  expect(await snapshot(ctx)).toContain("The totals are checked.");
  expect(atEnd(ctx)).toBe(true);
  const end = offset(ctx);
  // Once the swipe is over, the wheel scrolls the timeline again.
  setSystemTime(new Date(Date.now() + 1_000));
  try {
    await wheelOver(ctx, "tax", "up");
  } finally {
    setSystemTime();
  }
  await snapshot(ctx);
  expect(offset(ctx)).toBeLessThan(end);
});

// --- scrolling away --------------------------------------------------------------------

step("the agent is writing its reply", async (ctx: ScrollWorld) => {
  await writeReply(ctx, "Tax is computed per line.");
});

step("the user scrolls up to an earlier message", (ctx: ScrollWorld) => scrollUp(ctx));

step("the user has scrolled away from the end while the agent writes", async (ctx: ScrollWorld) => {
  await writeReply(ctx, "Tax is computed per line.");
  await scrollUp(ctx);
});

step("the view stays on that message while the reply grows", async (ctx: ScrollWorld) => {
  const height = () => Number(timelineView(ctx).get("contentHeight"));
  const before = height();
  await writeReply(ctx, `${ctx.reply}\n\nThen it is added to the total.`);
  expect(height()).toBeGreaterThan(before);
  expect(offset(ctx)).toBe(ctx.offset!);
});

step("the user is offered a way to scroll to the end", async (ctx: ScrollWorld) => {
  expect(await snapshot(ctx)).toContain("Scroll to end");
});

step("the user scrolls to the end", async (ctx: ScrollWorld) => {
  for (let i = 0; i < 40 && !atEnd(ctx); i += 1) {
    await pressKey(ctx, "PgDn");
    await snapshot(ctx);
  }
  expect(atEnd(ctx)).toBe(true);
});

step("the latest output is shown", async (ctx: ScrollWorld) => {
  expect(await snapshot(ctx)).toContain(ctx.reply!.split("\n\n").at(-1)!);
  expect(await snapshot(ctx)).not.toContain("Scroll to end");
});

step("the view follows new output again", async (ctx: ScrollWorld) => {
  await writeReply(ctx, `${ctx.reply}\n\nThe totals are checked.`);
  expect(await snapshot(ctx)).toContain("The totals are checked.");
  expect(atEnd(ctx)).toBe(true);
});

// --- opening a thread ------------------------------------------------------------------

step("the user has scrolled away from the end of the thread", (ctx: ScrollWorld) =>
  scrollUp(ctx, 3),
);

step("the user opens another thread", async (ctx: ScrollWorld) => {
  const key = addThread(ctx, "t2", "Docs");
  await open(ctx, key);
  ctx.fake!.emitThread(detailOf("t2", "Docs", replies(LONG, "Docs")));
  await render(ctx);
});

step("the user opens another thread whose rows arrive in two turns", async (ctx: ScrollWorld) => {
  const key = addThread(ctx, "t2", "Docs");
  await open(ctx, key);
  const all = replies(LONG, "Docs");
  ctx.fake!.emitThread(detailOf("t2", "Docs", all.slice(0, 6)));
  await snapshot(ctx);
  await new Promise((resolve) => setTimeout(resolve, 0));
  ctx.fake!.emitThread(detailOf("t2", "Docs", all));
  await render(ctx);
});

step("the other thread shows its latest output", async (ctx: ScrollWorld) => {
  expect(await snapshot(ctx)).toContain(`Second paragraph of Docs ${LONG - 1}.`);
  expect(atEnd(ctx)).toBe(true);
});

step("the composer is not resting", (ctx: ScrollWorld) => {
  expect(hostState(ctx, "composer").target).toBe("thread:t2");
});

step("the user opens a thread whose agent is still working", async (ctx: ScrollWorld) => {
  const key = addThread(ctx, "t2", "Docs");
  await open(ctx, key);
  await render(ctx);
});

step("the thread's messages arrive", async (ctx: ScrollWorld) => {
  ctx.fake!.emitThread({
    ...detailOf("t2", "Docs", replies(LONG, "Docs")),
    latestTurn: latestTurn("turn-1", 0),
  });
  await render(ctx);
});

step(
  "the view shows the latest output at the end, not the start of the thread",
  async (ctx: ScrollWorld) => {
    const screen = await snapshot(ctx);
    expect(screen).toContain(`Docs ${LONG - 1}`);
    expect(screen).not.toContain("Docs 0\n");
    expect(atEnd(ctx)).toBe(true);
  },
);

step("the user is reading {string}", async (ctx: ScrollWorld, title: string) => {
  const current = ctx.fake!.latestShell();
  ctx.fake!.emitShell({
    ...current,
    threads: current.threads.map((row, i) => (i === 0 ? { ...row, title } : row)),
  });
  await updateThread(ctx, () => ({ title, messages: replies(LONG, "Tax") }));
  await render(ctx);
  expect(await snapshot(ctx)).toContain("Tax");
});

step(
  "the user switches to {string} while its messages are still loading",
  async (ctx: ScrollWorld, title: string) => {
    await open(ctx, addThread(ctx, "t2", title));
    await render(ctx);
  },
);

step(
  "no message of {string} is shown under {string}",
  async (ctx: ScrollWorld, _from: string, title: string) => {
    expect(hostState(ctx, "page")).toMatchObject({ title });
    expect(timelineText(ctx).filter((text) => text.includes("Tax"))).toEqual([]);
    expect(await snapshot(ctx)).not.toMatch(/Tax \d/);
  },
);

// --- earlier turns ---------------------------------------------------------------------

step("the thread has more turns than are loaded", async (ctx: ScrollWorld) => {
  ctx.page = { hasMore: true, loadingOlder: false };
  await updateThread(ctx, () => ({}));
  await render(ctx);
});

step("the user loads earlier turns", async (ctx: ScrollWorld) => {
  await scrollUp(ctx, 2);
  const screen = (await snapshot(ctx)).split("\n");
  const row = screen.findIndex((line) => /Reply \d+/.test(line));
  expect(row).toBeGreaterThanOrEqual(0);
  ctx.anchor = { text: /Reply \d+/.exec(screen[row]!)![0], row };
  ctx.host!.dispatch("timeline.showOlder");
  await settle();
  expect(recorded(ctx, "loadOlderThreadTurns")).toEqual([[ctx.thread!.id]]);
  ctx.page = { hasMore: true, loadingOlder: true };
  await updateThread(ctx, () => ({}));
});

step("the user sees that earlier turns are loading", async (ctx: ScrollWorld) => {
  expect(timelineText(ctx).join("\n")).toContain("Loading earlier turns");
});

step(
  "the earlier turns appear above without moving the message being read",
  async (ctx: ScrollWorld) => {
    ctx.page = { hasMore: false, loadingOlder: false };
    await updateThread(ctx, (detail) => ({
      messages: [...replies(6, "Older"), ...detail.messages],
    }));
    await render(ctx);
    expect(timelineText(ctx).join("\n")).toContain("Older 0");
    const screen = (await snapshot(ctx)).split("\n");
    expect(screen.findIndex((line) => line.includes(ctx.anchor!.text))).toBe(ctx.anchor!.row);
  },
);

step("what is loaded leaves room in the view", async (ctx: ScrollWorld) => {
  await updateThread(ctx, () => ({ messages: replies(2) }));
  await render(ctx);
});

step("the earlier turns are loaded without the user scrolling", (ctx: ScrollWorld) => {
  expect(recorded(ctx, "loadOlderThreadTurns")).toEqual([[ctx.thread!.id]]);
});

// --- links -----------------------------------------------------------------------------

step("the agent writes {string}", async (ctx: ScrollWorld, text: string) => {
  await updateThread(ctx, (detail) => ({
    messages: [
      ...detail.messages,
      message("m-link", "assistant", `${text}\n\nand \`code https://example.com/x\``, 95),
    ],
  }));
  await render(ctx);
});

const chunksOf = (ctx: ScrollWorld) =>
  hostState(ctx, "timeline").items.flatMap((item: any) =>
    item.lines.flatMap((entry: any) => entry.text.chunks),
  ) as Array<{ text: string; link?: { url: string } }>;

step("{string} can be opened as a link", (ctx: ScrollWorld, url: string) => {
  expect(chunksOf(ctx).filter((part) => part.link?.url === url)).not.toHaveLength(0);
});

step("web addresses inside code are left as text", (ctx: ScrollWorld) => {
  expect(chunksOf(ctx).some((part) => part.link?.url === "https://example.com/x")).toBe(false);
  expect(plain({ chunks: chunksOf(ctx) })).toContain("https://example.com/x");
});

// --- long threads ----------------------------------------------------------------------

const PLAIN_ROW = /Long (\d+)\b/;

step("the user is reading a row in a thread of more than 80 rows", async (ctx: ScrollWorld) => {
  await updateThread(ctx, () => ({ messages: replies(90, "Long") }));
  await render(ctx);
  expect(hostState(ctx, "timeline").windowEnd).toBeGreaterThan(80);
  await scrollUp(ctx, 3);
  const screen = (await snapshot(ctx)).split("\n");
  const row = screen.findIndex((line) => PLAIN_ROW.test(line));
  expect(row).toBeGreaterThanOrEqual(0);
  ctx.anchor = { text: PLAIN_ROW.exec(screen[row]!)![0], row };
});

step("the agent streams more rows into the thread", async (ctx: ScrollWorld) => {
  for (const batch of [2, 4, 6]) {
    await updateThread(ctx, (detail) => ({
      // Taller than the rows they push out of the window, so the content grows.
      messages: [
        ...detail.messages,
        ...replies(batch, `Streamed${batch}`, 1000 * batch).map((entry) => ({
          ...entry,
          text: `${entry.text}\n\nA third paragraph.\n\nA fourth paragraph.\n\nA fifth paragraph.\n\nA sixth paragraph.`,
        })),
      ],
    }));
    await render(ctx);
  }
});

step("the row being read stays where it was", async (ctx: ScrollWorld) => {
  const screen = (await snapshot(ctx)).split("\n");
  expect(screen.findIndex((line) => line.includes(ctx.anchor!.text))).toBe(ctx.anchor!.row);
});

step("the user has paged back to an older window of a long thread", async (ctx: ScrollWorld) => {
  await updateThread(ctx, () => ({ messages: replies(120, "Long") }));
  await render(ctx);
  ctx.host!.dispatch("timeline.showOlder");
  await settle();
  await render(ctx);
  const older = hostState(ctx, "timeline");
  expect(older.windowEnd).toBeLessThan(older.rowCount);
});

step("the agent has answered with {int} lines", async (ctx: ScrollWorld, count: number) => {
  ctx.reply = numberedLines(count);
  await updateThread(ctx, () => ({ messages: [message("m-long", "assistant", ctx.reply!, 1)] }));
});

step("the thread is shown", render);

step("the reply's {word} line is on screen", async (ctx: ScrollWorld, which: string) => {
  const line = ctx.reply!.split("  \n").at(which === "first" ? 0 : -1)!;
  expect(await snapshot(ctx)).toContain(line);
});

step("the user goes to the start of the thread", async (ctx: ScrollWorld) => {
  await pressKey(ctx, "Ctrl+Home");
  await render(ctx);
});

step(
  "the agent is writing a reply that has {int} lines so far",
  async (ctx: ScrollWorld, count: number) => {
    await writeReply(ctx, numberedLines(count));
    expect(await snapshot(ctx)).toContain(`Line ${count} of ${count}.`);
  },
);

step("the user presses Ctrl+End", async (ctx: ScrollWorld) => {
  await pressKey(ctx, "Ctrl+End");
  await render(ctx);
});

step("the newest rows are shown at the end", async (ctx: ScrollWorld) => {
  const latest = hostState(ctx, "timeline");
  expect(latest.windowEnd).toBe(latest.rowCount);
  expect(await snapshot(ctx)).toContain("Long 119");
  expect(atEnd(ctx)).toBe(true);
});

step('"Scroll to end" is no longer offered', async (ctx: ScrollWorld) => {
  expect(await snapshot(ctx)).not.toContain("Scroll to end");
});

// --- the newest turns ------------------------------------------------------------------

// A client's window holds the newest runs with about 150 turn items between them
// (client-runtime's THREAD_WINDOW_ITEMS): fifteen runs of fifteen commands are more.
const RUNS = 15;
const COMMANDS_PER_RUN = 15;
const WINDOW_ITEMS = 150;

step("the thread has more turns than a client loads at once", async (ctx: SyncWorld) => {
  for (let run = 0; run < RUNS; run += 1) {
    await startRun(ctx, (RUNS - run) * 60, "completed");
    for (let n = 0; n < COMMANDS_PER_RUN; n += 1) await addCommand(ctx, run * 100 + n);
  }
});

step("the user opens it again", async (ctx: SyncWorld) => {
  await synced(ctx);
});

step("the client asks its MC for the newest turns only", (ctx: SyncWorld) => {
  const asked = ctx.synced!.mc.subs.at(-1)!;
  expect(asked.window).toEqual({ items: WINDOW_ITEMS, partial: true });
});

step("only those turns are sent and shown", (ctx: SyncWorld) => {
  const asked = ctx.synced!.mc.subs.at(-1)!;
  // Ten runs of fifteen make the 150 items; the five before them stay with the MC.
  expect(asked.floor).toBe(RUNS - WINDOW_ITEMS / COMMANDS_PER_RUN + 1);
  const sent = asked.rows!.filter((row) => row.startsWith("turn-item:"));
  expect(sent).toHaveLength(WINDOW_ITEMS);
  expect(sent).toContain(`turn-item:call-${(RUNS - 1) * 100}`);
  expect(sent).not.toContain("turn-item:call-0");
  expect(asked.rows).not.toContain("message:message:run-1");
  expect(ctx.page?.hasMore).toBe(true);
});

// --- a tall reply that arrived while the user was away ---------------------------------

const TALL_PARAGRAPHS = 80;
const TALL_END = `The end of the tall reply.`;

step(
  "{string} got a long reply while the user was in another thread",
  async (ctx: ScrollWorld, title: string) => {
    // The thread the user is looking at is "Fix checkout"; they leave it for another.
    const current = ctx.fake!.latestShell();
    ctx.fake!.emitShell({
      ...current,
      threads: current.threads.map((row, i) => (i === 0 ? { ...row, title } : row)),
    });
    await updateThread(ctx, () => ({ title, messages: replies(LONG, "Tax") }));
    const held = ctx.thread as OrchestrationThread;
    ctx.fake!.emitThread(detailOf("t2", "Docs", replies(3, "Docs")));
    await open(ctx, addThread(ctx, "t2", "Docs"));
    await render(ctx);
    // The reply lands on the thread the user is not looking at.
    const tall = Array.from({ length: TALL_PARAGRAPHS }, (_, i) => `Paragraph ${i} of the reply.`);
    ctx.fake!.emitThread({
      ...held,
      messages: [
        ...held.messages,
        message("m-tall", "assistant", [...tall, TALL_END].join("\n\n"), 99),
      ],
    });
    await render(ctx);
  },
);

// A thread's title; a name with a slash is a branch (rest-source-control.steps.ts).
step(/^the user switches to "([^"/]*)"$/, async (ctx: ScrollWorld, _title: string) => {
  await open(ctx, threadKey("t1" as never));
  await render(ctx);
});

step("the user presses {string} in {string}", async (ctx: ScrollWorld, _label: string) => {
  await open(ctx, threadKey("t1" as never));
  await render(ctx);
  await scrollUp(ctx, 3);
  expect(await snapshot(ctx)).toContain("Scroll to end");
  ctx.host!.dispatch("timeline.showEnd");
  await settle();
  await render(ctx);
});

step(
  "the end of the reply is in view, with no {string} left to press",
  async (ctx: ScrollWorld, label: string) => {
    const screen = await snapshot(ctx);
    // The reply is taller than the view, so only its real end shows it.
    expect(Number(timelineView(ctx).get("contentHeight"))).toBeGreaterThan(
      Number(timelineView(ctx).get("layoutHeight")) * 2,
    );
    expect(screen).toContain(TALL_END);
    expect(screen).not.toContain(label);
    expect(atEnd(ctx)).toBe(true);
  },
);

// --- the keyboard ----------------------------------------------------------------------
// The terminal's keyboard is on the conversation while the prompt has it (Page Up and
// Page Down reach the timeline from there), so Home and End, which the prompt keeps for
// its cursor, are Ctrl+Home and Ctrl+End here.

interface KeyWorld extends ScrollWorld {
  /** The offset after each key of the walk. */
  walk?: { pageUp: number; pageDown: number; up: number; top: number; down: number };
  /** The rows a page was at the key press (the end button takes a row once away). */
  pageHeight?: number;
  typed?: string;
}

/** The rows a page moves: the view's height, less two rows of overlap. */
const pageRows = (ctx: ScrollWorld) => Number(timelineView(ctx).get("layoutHeight")) - 2;

/** The Background has the long thread open and read to its end. */
function openLong(ctx: ScrollWorld) {
  expect(atEnd(ctx)).toBe(true);
}

async function press(ctx: ScrollWorld, key: string) {
  await pressKey(ctx, key);
  await snapshot(ctx);
  return offset(ctx);
}

step("a long thread with the keyboard on it", async (ctx: KeyWorld) => {
  openLong(ctx);
  expect(KEYMAP_LAYERS.compose).not.toHaveProperty("home");
  expect(KEYMAP_LAYERS.compose).not.toHaveProperty("end");
});

step("the user presses Page Up, Home, Page Down and End", async (ctx: KeyWorld) => {
  const start = offset(ctx);
  const pageUp = pageRows(ctx);
  const up = await press(ctx, "PgUp");
  const top = await press(ctx, "Ctrl+Home");
  const pageDown = pageRows(ctx);
  const down = await press(ctx, "PgDn");
  await press(ctx, "Ctrl+End");
  ctx.walk = { pageUp, pageDown, up: up - start, top, down: down - top };
});

step("the view scrolls a page up, to the start, a page down and to the end", (ctx: KeyWorld) => {
  const { pageUp, pageDown, up, top, down } = ctx.walk!;
  expect(pageUp).toBeGreaterThan(3);
  expect(up).toBe(-pageUp);
  expect(top).toBe(0);
  expect(down).toBe(pageDown);
  expect(atEnd(ctx)).toBe(true);
});

step("the view follows new output again once it is at the end", async (ctx: KeyWorld) => {
  await writeReply(ctx, "Tax is computed per line.");
  expect(await snapshot(ctx)).toContain("Tax is computed per line.");
  expect(atEnd(ctx)).toBe(true);
});

// Ctrl+Home on a thread whose older turns the MC still holds: they are asked for, and the
// view lands on the first message once they are here.
step("a long thread with earlier turns not loaded yet", async (ctx: KeyWorld) => {
  openLong(ctx);
  ctx.page = { hasMore: true, loadingOlder: false };
  await updateThread(ctx, () => ({}));
  await render(ctx);
});

step("the user presses Home", async (ctx: KeyWorld) => {
  await press(ctx, "Ctrl+Home");
});

// Two pages: the first leaves more behind (and outgrows the window), so Home asks again
// before it lands.
step("the earlier turns are loaded", async (ctx: KeyWorld) => {
  expect(recorded(ctx, "loadOlderThreadTurns")).toEqual([[ctx.thread!.id]]);
  ctx.page = { hasMore: true, loadingOlder: true };
  await updateThread(ctx, () => ({}));
  ctx.page = { hasMore: true, loadingOlder: false };
  await updateThread(ctx, (detail) => ({
    messages: [...replies(45, "Middle"), ...detail.messages],
  }));
  await settle();
  expect(recorded(ctx, "loadOlderThreadTurns")).toEqual([[ctx.thread!.id], [ctx.thread!.id]]);
  ctx.page = { hasMore: true, loadingOlder: true };
  await updateThread(ctx, () => ({}));
  ctx.page = { hasMore: false, loadingOlder: false };
  await updateThread(ctx, (detail) => ({
    messages: [...replies(6, "Older"), ...detail.messages],
  }));
  await render(ctx);
});

step(
  "the user asks for earlier turns and presses Home before they arrive",
  async (ctx: KeyWorld) => {
    ctx.host!.dispatch("timeline.showOlder");
    await settle();
    expect(recorded(ctx, "loadOlderThreadTurns")).toEqual([[ctx.thread!.id]]);
    ctx.page = { hasMore: true, loadingOlder: true };
    await updateThread(ctx, () => ({}));
    await press(ctx, "Ctrl+Home");
    // That request is still out: Home waits on it rather than asking again.
    expect(recorded(ctx, "loadOlderThreadTurns")).toHaveLength(1);
  },
);

step("the thread's first message is in view", async (ctx: KeyWorld) => {
  await settle();
  const screen = await snapshot(ctx);
  expect(offset(ctx)).toBe(0);
  expect(screen).toContain("Older 0");
});

step("End still returns to the end", async (ctx: KeyWorld) => {
  await press(ctx, "Ctrl+End");
  expect(atEnd(ctx)).toBe(true);
  expect(offset(ctx)).toBeGreaterThan(0);
});

const REFUSED = "Environment is not connected.";

step("the user presses Home and the MC refuses the earlier turns", async (ctx: KeyWorld) => {
  ctx.offset = offset(ctx);
  await press(ctx, "Ctrl+Home");
  // The request ends at once with the history error and hasMore still set; every update
  // after it must leave the request alone.
  ctx.page = { hasMore: true, loadingOlder: true };
  await updateThread(ctx, () => ({}));
  for (let i = 0; i < 3; i += 1) {
    ctx.page = { hasMore: true, loadingOlder: false, error: REFUSED };
    await updateThread(ctx, () => ({}));
  }
  await render(ctx);
});

step("the earlier turns were asked for once", (ctx: KeyWorld) => {
  expect(recorded(ctx, "loadOlderThreadTurns")).toEqual([[ctx.thread!.id]]);
});

step("the user is told why they could not be loaded", (ctx: KeyWorld) => {
  expect(statusText(ctx)).toContain(REFUSED);
  expect(statusText(ctx)).toContain("earlier turns");
});

step("the view has not moved", (ctx: KeyWorld) => {
  expect(offset(ctx)).toBe(ctx.offset!);
  expect(atEnd(ctx)).toBe(true);
});

step(
  "the user presses Home and then End before the earlier turns arrive",
  async (ctx: KeyWorld) => {
    await press(ctx, "Ctrl+Home");
    expect(recorded(ctx, "loadOlderThreadTurns")).toHaveLength(1);
    ctx.page = { hasMore: true, loadingOlder: true };
    await updateThread(ctx, () => ({}));
    await press(ctx, "Ctrl+End");
  },
);

step("the view stays at the end once the earlier turns arrive", async (ctx: KeyWorld) => {
  ctx.page = { hasMore: false, loadingOlder: false };
  await updateThread(ctx, (detail) => ({
    messages: [...replies(6, "Older"), ...detail.messages],
  }));
  await render(ctx);
  await settle();
  await snapshot(ctx);
  expect(atEnd(ctx)).toBe(true);
  expect(offset(ctx)).toBeGreaterThan(0);
});

step("the user is typing a short message in the composer", async (ctx: KeyWorld) => {
  openLong(ctx);
  ctx.typed = "Please check the tax";
  await typeText(ctx, ctx.typed);
  await snapshot(ctx);
  expect(hostState(ctx, "composer").text).toBe(ctx.typed);
});

step("the user presses Page Up", async (ctx: KeyWorld) => {
  ctx.offset = offset(ctx);
  ctx.pageHeight = pageRows(ctx);
  await press(ctx, "PgUp");
});

step("the conversation scrolls a page up", (ctx: KeyWorld) => {
  expect(ctx.pageHeight).toBeGreaterThan(3);
  expect(offset(ctx)).toBe(ctx.offset! - ctx.pageHeight!);
});

step("the composer keeps the keyboard", async (ctx: KeyWorld) => {
  expect(hostState(ctx, "composer").text).toBe(ctx.typed!);
  await typeText(ctx, "!");
  await snapshot(ctx);
  expect(hostState(ctx, "composer").text).toBe(`${ctx.typed}!`);
});

step("the user has scrolled away from the end", async (ctx: KeyWorld) => {
  openLong(ctx);
  await scrollUp(ctx, 2);
});

step("{string} is a raised button the keyboard reaches", async (ctx: KeyWorld, label: string) => {
  const screen = await snapshot(ctx);
  const button = findObject(ctx, "scrollToEnd");
  const drawn = String(button.get("text"));
  // Drawn in brackets and the accent colour, like the terminal's other buttons,
  // and it names the key that presses it.
  expect(drawn).toMatch(new RegExp(`^\\[ .*${label}.* \\]$`));
  expect(screen).toContain(drawn);
  expect(drawn).toContain("^End");
  expect(KEYMAP_LAYERS.compose["ctrl+end"]).toBe("timeline.showEnd");
});

step("pressing it with the keyboard returns to the end", async (ctx: KeyWorld) => {
  await press(ctx, "Ctrl+End");
  expect(atEnd(ctx)).toBe(true);
  expect(await snapshot(ctx)).not.toContain("Scroll to end");
});
