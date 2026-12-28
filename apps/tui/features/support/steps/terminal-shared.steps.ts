// terminal/reconnect, sessions, io and errors.feature, for what only a real MC can prove:
// the size its shell sees, what a replay leaves out, and what it says of a missing folder.
import { expect } from "bun:test";
import type { TerminalAttachStreamEvent } from "@hal-c2/contracts";
import * as NodeFS from "node:fs";

import {
  startTerminals,
  TERMINAL_ID,
  THREAD_ID,
  type Room,
  type Terminals,
  type Viewer,
} from "../realTerminal.ts";
import { step, type StepContext } from "../../steps.ts";

interface SharedWorld extends StepContext {
  terminals: Terminals;
  viewer: Viewer;
  /** The second client on the same terminal. */
  other: Viewer;
  /** Events the viewer had when the scenario's When began. */
  seen: number;
  room: Room;
}

const snapshots = (events: ReadonlyArray<TerminalAttachStreamEvent>) =>
  events.flatMap((event) => (event.type === "snapshot" ? [event.snapshot] : []));

/** The size the MC last gave the terminal's program, as `viewer` heard it. */
const grid = (viewer: Viewer): Room | null => {
  for (const event of viewer.events.toReversed()) {
    const size =
      event.type === "snapshot" ? event.snapshot : event.type === "activity" ? event : {};
    const { cols, rows } = size as Partial<Room>;
    if (cols && rows) return { cols, rows };
  }
  return null;
};

/** The size the client draws, by the rows it paints. */
const drawnRows = (viewer: Viewer) => viewer.state().lines.length;

async function openTerminal(ctx: SharedWorld, room: Room) {
  ctx.terminals = await startTerminals(ctx);
  ctx.viewer = await ctx.terminals.viewer(room);
  ctx.viewer.controller.open();
  await ctx.viewer.until(() => snapshots(ctx.viewer.events).length > 0);
}

/** Asks the shell for the size it sees; `tag` tells this answer from an earlier one. */
async function shellSize(viewer: Viewer, tag: string) {
  viewer.controller.input(`echo ${tag}-$(stty size | tr ' ' x)-end\r`);
  const answer = new RegExp(`${tag}-(\\d+)x(\\d+)-end`);
  await viewer.until(() => answer.test(viewer.text()));
  const [, rows, cols] = answer.exec(viewer.text())!;
  return { cols: Number(cols), rows: Number(rows) };
}

// --- a pane made larger, then a dropped connection ---------------------------------------------

const OPENED = { cols: 80, rows: 12 };
const ENLARGED = { cols: 110, rows: 20 };

step(
  "a client attached to a running terminal and then made its pane larger",
  async (ctx: SharedWorld) => {
    await openTerminal(ctx, OPENED);
    expect(await shellSize(ctx.viewer, "opened")).toEqual(OPENED);
    ctx.viewer.setRoom(ENLARGED);
    await ctx.viewer.until(() => grid(ctx.viewer)?.cols === ENLARGED.cols);
  },
);

step("the client's connection drops and comes back", async (ctx: SharedWorld) => {
  ctx.seen = ctx.viewer.events.length;
  ctx.viewer.drop();
  await ctx.viewer.until(() => snapshots(ctx.viewer.events.slice(ctx.seen)).length > 0);
});

step("the terminal is sized to the pane as it is now", async (ctx: SharedWorld) => {
  expect(await shellSize(ctx.viewer, "returned")).toEqual(ENLARGED);
  await ctx.viewer.controller.settled();
  expect(drawnRows(ctx.viewer)).toBe(ENLARGED.rows);
});

step("not to the size it had when it was first opened", (ctx: SharedWorld) => {
  const sizes = ctx.viewer.events.slice(ctx.seen).flatMap((event) => {
    const size = event.type === "snapshot" ? event.snapshot : event;
    return "cols" in size && size.cols ? [size.cols] : [];
  });
  expect(new Set(sizes)).toEqual(new Set([ENLARGED.cols]));
});

// --- one terminal, two sizes -------------------------------------------------------------------

const PHONE = { cols: 50, rows: 15 };
const DESKTOP = { cols: 120, rows: 30 };

step(
  "a terminal is shared at {int} columns and {int} rows",
  async (ctx: SharedWorld, cols: number, rows: number) => {
    await openTerminal(ctx, { cols, rows });
    // A program that fills its screen to the last column and row.
    const line =
      "seq -f '%02g'$(printf %046d 0 | tr 0 =)'|>' 1 $(($(stty size | cut -d' ' -f1) - 1))";
    ctx.viewer.controller.input(`clear; ${line}; read hold\r`);
    await ctx.viewer.until(() => ctx.viewer.text().includes(`14${"=".repeat(46)}|>`));
    ctx.room = { cols, rows };
  },
);

step("the user opens it on a client with room for more", async (ctx: SharedWorld) => {
  ctx.other = await ctx.terminals.viewer(DESKTOP);
  ctx.other.controller.open();
  await ctx.other.until(() => ctx.other.text().includes("14="));
  await ctx.other.controller.settled();
});

step(
  "the client draws {int} columns and {int} rows, with nothing of the program cut off",
  (ctx: SharedWorld, cols: number, rows: number) => {
    expect(grid(ctx.other)).toEqual({ cols, rows });
    expect(ctx.other.state()).toMatchObject(DESKTOP);
    expect(drawnRows(ctx.other)).toBe(rows);
    expect(ctx.other.text()).toBe(ctx.viewer.text());
    const full = ctx.other
      .text()
      .split("\n")
      .slice(0, rows - 1);
    expect(full).toEqual(
      Array.from(
        { length: rows - 1 },
        (_, index) => `${String(index + 1).padStart(2, "0")}${"=".repeat(cols - 4)}|>`,
      ),
    );
  },
);

step(
  "opening the phone's keyboard tells the MC the room the phone has left",
  async (ctx: SharedWorld) => {
    const left = { cols: ctx.room.cols, rows: 8 };
    ctx.viewer.setRoom(left);
    await ctx.other.until(() => grid(ctx.other)?.rows === left.rows);
    expect(ctx.viewer.resizes.at(-1)).toEqual(left);
    await ctx.other.controller.settled();
    expect(drawnRows(ctx.other)).toBe(left.rows);
  },
);

step(
  "a desktop client and a narrow mobile client are attached to the same thread terminal",
  async (ctx: SharedWorld) => {
    await openTerminal(ctx, DESKTOP);
    ctx.other = await ctx.terminals.viewer(PHONE);
    ctx.other.controller.open();
    await ctx.viewer.until(() => grid(ctx.viewer)?.cols === PHONE.cols);
    expect(await shellSize(ctx.viewer, "shared")).toEqual(PHONE);
    expect(ctx.other.attached()).toBe(1);
  },
);

step("the user leaves the mobile terminal view", (ctx: SharedWorld) => {
  ctx.other.controller.toggle();
});

step(
  "the mobile attach stream closes and the desktop viewer reclaims its full column width",
  async (ctx: SharedWorld) => {
    expect(ctx.other.attached()).toBe(0);
    await ctx.viewer.until(() => grid(ctx.viewer)?.cols === DESKTOP.cols);
    expect(await shellSize(ctx.viewer, "alone")).toEqual(DESKTOP);
    await ctx.viewer.controller.settled();
    expect(drawnRows(ctx.viewer)).toBe(DESKTOP.rows);
  },
);

// --- what a replay holds -----------------------------------------------------------------------

const LIMIT = 512 * 1024;

interface HistoryWorld extends SharedWorld {
  replay: TerminalAttachStreamEvent[];
}

step("a terminal has several megabytes of retained output on the MC", async (ctx: HistoryWorld) => {
  await openTerminal(ctx, DESKTOP);
  ctx.viewer.controller.input("seq -f %01000g 1 4000; echo all-$((40 + 2))\r");
  await ctx.viewer.until(() => ctx.viewer.text().includes("all-42"));
});

/** Attaches once more, taking events into `into`; resolves on its snapshot. */
const attach = (ctx: SharedWorld, into: TerminalAttachStreamEvent[], maxHistoryBytes?: number) =>
  new Promise<void>((resolve) => {
    const stop = ctx.viewer.client.subscribeTerminal(
      {
        threadId: THREAD_ID,
        terminalId: TERMINAL_ID,
        cwd: ctx.terminals.folder,
        worktreePath: null,
        size: () => DESKTOP,
        ...(maxHistoryBytes === undefined ? {} : { maxHistoryBytes }),
      },
      (event) => {
        into.push(event);
        if (event.type === "snapshot") resolve();
      },
    );
    ctx.cleanups = [...(ctx.cleanups as Array<() => unknown>), stop];
  });

step("a client attaches with a 512 KiB history limit", async (ctx: HistoryWorld) => {
  ctx.replay = [];
  await attach(ctx, ctx.replay, LIMIT);
});

step("the MC sends only the trailing history within that byte limit", async (ctx: HistoryWorld) => {
  const all: TerminalAttachStreamEvent[] = [];
  await attach(ctx, all);
  const whole = snapshots(all)[0]!.history;
  const trimmed = snapshots(ctx.replay)[0]!.history;
  expect(whole.length).toBeGreaterThan(3 * 1024 * 1024);
  expect(Buffer.byteLength(trimmed)).toBeLessThanOrEqual(LIMIT);
  // All of the limit is used, to the line or so.
  expect(Buffer.byteLength(trimmed)).toBeGreaterThan(LIMIT - 4 * 1024);
  expect(whole.endsWith(trimmed)).toBe(true);
});

step("live output continues from where the trimmed snapshot ended", async (ctx: HistoryWorld) => {
  const { sequence } = snapshots(ctx.replay)[0]!;
  ctx.viewer.controller.input("echo more-$((40 + 2))\r");
  const live = () => ctx.replay.flatMap((event) => (event.type === "output" ? [event] : []));
  await ctx.viewer.until(() =>
    live()
      .map((event) => event.data)
      .join("")
      .includes("more-42"),
  );
  expect(live()[0]!.sequence).toBe(sequence! + 1);
});

// --- a query in the history ----------------------------------------------------------------------

step(
  "a terminal's recorded history contains a tertiary device-attribute query",
  async (ctx: SharedWorld) => {
    await openTerminal(ctx, DESKTOP);
    ctx.viewer.controller.input(`printf 'before\\033[=cafter\\033[=0c%s\\n' done\r`);
    await ctx.viewer.until(() => ctx.viewer.text().includes("beforeafterdone"));
    // The program did send it.
    const printed = ctx.viewer.events
      .map((event) => (event.type === "output" ? event.data : ""))
      .join("");
    expect(printed).toContain("before\x1b[=cafter\x1b[=0cdone");
  },
);

step("a client attaches to that terminal", async (ctx: SharedWorld) => {
  ctx.other = await ctx.terminals.viewer(DESKTOP);
  ctx.other.controller.open();
  await ctx.other.until(() => ctx.other.text().includes("beforeafterdone"));
  await ctx.other.controller.settled();
});

step("the replayed history omits the tertiary device-attribute query", (ctx: SharedWorld) => {
  const { history } = snapshots(ctx.other.events)[0]!;
  expect(history).toContain("beforeafterdone");
  expect(history).not.toContain("\x1b[=");
});

step(
  "the client does not emit an unsolicited device-attribute reply into the shell",
  (ctx: SharedWorld) => {
    expect(ctx.other.writes).toEqual([]);
  },
);

// --- clearing while output comes -----------------------------------------------------------------

step("a command prints continuously", async (ctx: SharedWorld) => {
  await openTerminal(ctx, OPENED);
  ctx.viewer.controller.input(
    "n=0; while :; do echo tick-$((n+=1))-$(stty size | tr ' ' x); sleep 0.02; done\r",
  );
  await ctx.viewer.until(() => ctx.viewer.text().includes(`tick-1-${OPENED.rows}x${OPENED.cols}`));
});

step("the user clears the terminal", async (ctx: SharedWorld) => {
  ctx.seen = ctx.viewer.events.length;
  ctx.viewer.controller.clear();
});

step(
  "the clear finishes and the user can resize the terminal while the command still prints",
  async (ctx: SharedWorld) => {
    const { viewer } = ctx;
    await viewer.until(() => viewer.statuses.at(-1) === "Terminal cleared.");
    await viewer.until(() => viewer.events.slice(ctx.seen).some(({ type }) => type === "cleared"));
    // What was printed before it is gone, from the scrollback too.
    await viewer.controller.settled();
    await viewer.until(() => viewer.text().includes("tick-"));
    for (let page = 0; page < 20; page += 1) viewer.controller.scroll("page-up");
    expect(viewer.text()).not.toContain("tick-1-");
    viewer.controller.scroll("bottom");
    viewer.setRoom(ENLARGED);
    // The loop itself says the size it now has.
    await viewer.until(() =>
      new RegExp(`tick-\\d+-${ENLARGED.rows}x${ENLARGED.cols}`).test(viewer.text()),
    );
  },
);

// --- a folder that is gone -----------------------------------------------------------------------

step("the user opens a terminal after the project folder was moved", async (ctx: SharedWorld) => {
  ctx.terminals = await startTerminals(ctx);
  ctx.viewer = await ctx.terminals.viewer(DESKTOP);
  NodeFS.renameSync(ctx.terminals.folder, `${ctx.terminals.folder}-moved`);
  ctx.viewer.controller.open();
  await ctx.viewer.until(() => ctx.viewer.text().includes("terminal error"));
});

step(
  "the error names the missing path and suggests restoring the folder there before retrying",
  async (ctx: SharedWorld) => {
    const { viewer, terminals } = ctx;
    // As read, whatever the width it wraps at.
    const said = viewer.text().replaceAll("\n", "");
    expect(said).toContain(terminals.folder);
    expect(said).toContain("Restore the folder there, then restart the terminal.");
    // And doing so works.
    NodeFS.renameSync(`${terminals.folder}-moved`, terminals.folder);
    viewer.controller.restart();
    await viewer.until(() => snapshots(viewer.events).length > 0);
    viewer.controller.input("echo in-$(pwd)\r");
    await viewer.until(() => viewer.text().replaceAll("\n", "").includes(`in-${terminals.folder}`));
  },
);
