// The thread list's Working section (threads/sidebar-list.feature): what holds a finished
// thread there, and the order it keeps.
import { expect } from "bun:test";

import type { OrchestrationV2ThreadShell } from "@hal-c2/contracts";
import * as DateTime from "effect/DateTime";

import { presentTuiThreadShell } from "../../../src/orchestrationV2Adapter.ts";
import { step } from "../../steps.ts";
import { addThread, change, flush, threadNamed, ui, type EnvThread } from "../environment.ts";
import {
  chooseCommand,
  listedRow,
  openWorking,
  palette,
  sidebar,
  threadRows,
} from "../threadUi.ts";
import { pressKey, snapshot, typeText, type World } from "../world.ts";
import { rowFromMc } from "./threads-lifecycle.steps.ts";

const MINUTE_MS = 60_000;
/** Later than every thread's creation, so a run or a message "now" sorts after it. */
const BASE_MS = Date.UTC(2026, 7, 1);
const at = (minutes: number) => new Date(BASE_MS + minutes * MINUTE_MS).toISOString();

/** What the MC reports for a thread whose turn ended, by what it left running. */
const LEFT_RUNNING: Record<string, Pick<EnvThread, "backgroundLiveness">> = {
  "a background command the agent waits on": { backgroundLiveness: "working" },
  "a monitor the agent waits on": { backgroundLiveness: "working" },
  "a subagent": { backgroundLiveness: "working" },
  // Work the agent did not mark never reaches the thread: the MC reports nothing.
  "a background command the agent did not mark": { backgroundLiveness: null },
  "a monitor the agent did not mark": { backgroundLiveness: null },
};

const headers = (ctx: World) =>
  sidebar(ctx).rows.flatMap((row) => (row.kind === "section" ? [row] : []));

/** The titles the Working section lists, top to bottom. */
const workingTitles = (ctx: World) =>
  threadRows(ctx)
    .filter((row) => row.thread.section === "working")
    .map((row) => row.thread.title);

/** What the palette offers for the section: to hide it while it is on, to show it while off. */
async function workingCommands(ctx: World): Promise<string[]> {
  await pressKey(ctx, "Ctrl+K");
  await typeText(ctx, "Working section");
  const titles = palette(ctx).commands.map((item) => item.title);
  await pressKey(ctx, "Escape");
  await flush(ctx);
  return titles;
}

async function turnOn(ctx: World): Promise<void> {
  await ui(ctx);
  if ((await workingCommands(ctx)).includes("Show the Working section")) {
    await chooseCommand(ctx, "Show the Working section");
  }
  expect(await workingCommands(ctx)).toEqual(["Hide the Working section"]);
}

step("the Working section is on", turnOn);

// For scenarios about the order the user arranges, which the section's inbox does not keep.
step("the Working section is off", async (ctx: World) => {
  await ui(ctx);
  if ((await workingCommands(ctx)).includes("Hide the Working section")) {
    await chooseCommand(ctx, "Hide the Working section");
  }
  expect(await workingCommands(ctx)).toEqual(["Show the Working section"]);
});

step(
  /^"([^"]*)" ended its turn leaving (.+) running$/,
  async (ctx: World, title: string, work: string) => {
    const held = LEFT_RUNNING[work];
    if (!held) throw new Error(`no such background work: ${work}`);
    await ui(ctx);
    change(ctx, () => addThread(ctx, title, { session: { status: "ready" }, ...held }));
    await flush(ctx);
  },
);

step(/^"([^"]*)" stays in the Working section$/, async (ctx: World, title: string) => {
  await openWorking(ctx);
  expect(listedRow(ctx, title)?.thread.section).toBe("working");
  // On screen, under the Working header rather than among the inbox cards.
  const screen = await snapshot(ctx);
  expect(screen.indexOf("Working")).toBeGreaterThanOrEqual(0);
  expect(screen.indexOf("Working")).toBeLessThan(screen.indexOf(title));
});

step(/^"([^"]*)" moves to the inbox$/, async (ctx: World, title: string) => {
  await ui(ctx);
  expect(listedRow(ctx, title)?.thread.section).toBe("active");
  // Nothing holds a Working section open for it, on screen or in the list.
  expect(headers(ctx).some((row) => row.section === "working")).toBe(false);
  expect(await snapshot(ctx)).not.toContain("Working");
});

// --- Order ---------------------------------------------------------------------

interface OrderWorld extends World {
  /** Each thread's last message from the user, by title: what the section sorts by. */
  sent?: Record<string, string>;
  /** The section as listed before the runs ended and the wakes came. */
  before?: string[];
}

const BUSY = { session: { status: "running" }, backgroundLiveness: "working" } as const;

step("several threads are in the Working section", async (ctx: OrderWorld) => {
  // Created in one order, last written to by the user in another, and the most recent
  // message of any kind (a wake, an agent's) in a third, so each order tells apart.
  await turnOn(ctx);
  const sent = { Alpha: at(30), Beta: at(50), Gamma: at(40) };
  const latest = { Alpha: at(60), Beta: at(20), Gamma: at(10) };
  change(ctx, () => {
    for (const title of ["Alpha", "Beta", "Gamma"] as const) {
      addThread(ctx, title, {
        ...BUSY,
        latestUserAuthoredMessageAt: sent[title],
        latestUserMessageAt: latest[title],
      });
    }
  });
  ctx.sent = sent;
  await openWorking(ctx);
  ctx.before = workingTitles(ctx);
  expect(ctx.before).toHaveLength(3);
});

step(
  "an agent run ends, or a subagent result or pull request watch wakes a thread",
  async (ctx: OrderWorld) => {
    // Each keeps what it waits on, so it stays in the section; none of it is a user message.
    change(ctx, () => {
      const beta = threadNamed(ctx, "Beta");
      beta.session = { status: "ready" };
      beta.updatedAt = at(90);
      const gamma = threadNamed(ctx, "Gamma");
      gamma.latestUserMessageAt = at(95);
      gamma.updatedAt = at(95);
      const alpha = threadNamed(ctx, "Alpha");
      alpha.latestUserMessageAt = at(100);
      alpha.updatedAt = at(100);
    });
    await flush(ctx);
  },
);

step(
  "the section is ordered by the last message the user sent, newest first, and no row moves",
  async (ctx: OrderWorld) => {
    const sent = ctx.sent!;
    const newestFirst = Object.keys(sent).toSorted(
      (a, b) => Date.parse(sent[b]!) - Date.parse(sent[a]!),
    );
    // The same rows, in that order, as listed and as drawn, after the run ended and the wakes came.
    expect(workingTitles(ctx)).toEqual(newestFirst);
    expect(workingTitles(ctx)).toEqual(ctx.before!);
    const screen = await snapshot(ctx);
    const drawn = newestFirst.map((title) => screen.indexOf(title));
    expect(drawn.every((index) => index >= 0)).toBe(true);
    expect(drawn).toEqual(drawn.toSorted((a, b) => a - b));
  },
);

// The Working section is the terminal's list in this order.
step("threads are ordered by the user's last message", async (ctx: OrderWorld) => {
  await turnOn(ctx);
  change(ctx, () => {
    for (const [title, sent] of [
      ["Older", at(30)],
      ["Newer", at(60)],
    ] as const) {
      addThread(ctx, title, { ...BUSY, ...messageTimes({ user: sent, any: sent }) });
    }
  });
  await openWorking(ctx);
  ctx.before = workingTitles(ctx);
  expect(ctx.before).toEqual(["Newer", "Older"]);
});

/**
 * A row's message times as the MC sends them (HalC2.Projection.Shell): a wake is stored
 * under the user role, so it moves the latest message but not the latest the user wrote.
 */
function messageTimes(times: { user: string | null; any: string }) {
  const { latestUserMessageAt, latestUserAuthoredMessageAt } = presentTuiThreadShell({
    status: "idle",
    latestRunId: null,
    activeProviderThreadId: null,
    pendingRuntimeRequest: null,
    createdAt: DateTime.makeUnsafe(times.any),
    updatedAt: DateTime.makeUnsafe(times.any),
    archivedAt: null,
    settledAt: null,
    latestUserMessageAt: DateTime.makeUnsafe(times.any),
    latestUserAuthoredMessageAt: times.user && DateTime.makeUnsafe(times.user),
  } as unknown as OrchestrationV2ThreadShell);
  return { latestUserMessageAt, latestUserAuthoredMessageAt };
}

step("an agent posts a wake in an older thread under the user role", async (ctx: OrderWorld) => {
  change(ctx, () => {
    Object.assign(threadNamed(ctx, "Older"), {
      ...messageTimes({ user: at(30), any: at(90) }),
      updatedAt: at(90),
    });
  });
  await flush(ctx);
});

step("the older thread keeps its place", async (ctx: OrderWorld) => {
  expect(workingTitles(ctx)).toEqual(ctx.before!);
  const screen = await snapshot(ctx);
  expect(screen.indexOf("Newer")).toBeGreaterThanOrEqual(0);
  expect(screen.indexOf("Older")).toBeGreaterThan(screen.indexOf("Newer"));
});

step(
  "the user has never written in a thread that received agent notices",
  async (ctx: OrderWorld) => {
    await ui(ctx);
    change(ctx, () => {
      // Made between the two messages the user wrote, and told of something after both.
      addThread(ctx, "Written before", {
        ...BUSY,
        ...messageTimes({ user: at(10), any: at(10) }),
      });
      addThread(ctx, "Only notices", {
        ...BUSY,
        createdAt: at(20),
        updatedAt: at(90),
        ...messageTimes({ user: null, any: at(90) }),
      });
      addThread(ctx, "Written after", {
        ...BUSY,
        ...messageTimes({ user: at(30), any: at(30) }),
      });
    });
  },
);

step("the user orders threads by last user message", async (ctx: OrderWorld) => {
  await turnOn(ctx);
  await openWorking(ctx);
});

step("that thread sorts by when it was created", async (ctx: OrderWorld) => {
  const order = ["Written after", "Only notices", "Written before"];
  expect(workingTitles(ctx)).toEqual(order);
  const screen = await snapshot(ctx);
  const drawn = order.map((title) => screen.indexOf(title));
  expect(drawn[0]).toBeGreaterThanOrEqual(0);
  expect(drawn).toEqual(drawn.toSorted((a, b) => a - b));
});

// --- Imported threads ------------------------------------------------------------

step(
  "a thread was imported from an external session and has never run a turn in HAL-C2",
  async (ctx: World) => {
    await ui(ctx);
    change(ctx, () => {
      addThread(ctx, "Imported");
      // It holds the provider's session and no run of HAL-C2's.
      const row = rowFromMc(ctx, "Imported", {
        status: "idle",
        latestRunId: null,
        activeRunId: null,
        activityRunStatus: null,
        latestRunRequestedAt: null,
        latestRunStartedAt: null,
      });
      expect(row.latestTurn).toBeNull();
      expect(row.session).not.toBeNull();
      Object.assign(threadNamed(ctx, "Imported"), row);
    });
  },
);

step("the user views the sidebar thread list", turnOn);

step("the imported thread does not appear in the Working shelf as Waiting", async (ctx: World) => {
  const row = listedRow(ctx, "Imported");
  expect(row?.thread.section).toBe("active");
  expect(row?.thread.statusLabel).toBeNull();
  expect(headers(ctx).some((header) => header.section === "working")).toBe(false);
  const screen = await snapshot(ctx);
  expect(screen).toContain("Imported");
  expect(screen).not.toMatch(/Working|Waiting/);
});
