import { describe, expect, it } from "bun:test";
import type { TerminalAttachStreamEvent, ThreadId } from "@hal-c2/contracts";

import type { TuiClient } from "../connection.ts";
import type { Store } from "../store.ts";
import { createTerminalController } from "./terminalState.ts";

// What comes late belongs to the terminal it was for: sizes, replies to a program's queries
// and output, over reconnects, clears and other terminals.

const BACKGROUND = "\x1b]11;rgb:fafa/fafa/f5f5\x1b\\";
const QUERY = "\x1b]11;?\x07";

interface Attach {
  readonly terminalId: string;
  readonly input: Parameters<TuiClient["subscribeTerminal"]>[0];
  readonly emit: (event: Record<string, unknown>) => void;
  readonly refuse: (error: unknown) => void;
}

/** A drawer whose MC does nothing until told to. */
function drawer() {
  const attaches = new Map<string, Attach>();
  const stopped: string[] = [];
  const writes: Array<readonly [terminalId: string, data: string]> = [];
  /** Sizes the MC was told, by attach or resize, and the resizes it has not answered. */
  const sizes: Array<readonly [terminalId: string, cols: number, rows: number]> = [];
  const resizing: Array<() => void> = [];
  let room = { cols: 80, rows: 10 };
  let holding = true;
  let focused = false;
  const client = {
    subscribeTerminal: (input, onEvent, onRefused) => {
      const { terminalId } = input;
      attaches.set(terminalId, {
        terminalId,
        input,
        emit: (event) => onEvent(event as unknown as TerminalAttachStreamEvent),
        refuse: (error) => onRefused?.(error),
      });
      return () => {
        attaches.delete(terminalId);
        stopped.push(terminalId);
      };
    },
    subscribeTerminalMetadata: () => () => {},
    listTerminalIds: async () => [],
    terminalWrite: async (_thread, terminalId, data) => {
      writes.push([terminalId, data]);
    },
    terminalResize: (_thread, terminalId, cols, rows) => {
      sizes.push([terminalId, cols, rows]);
      return holding ? new Promise<void>((resolve) => resizing.push(resolve)) : Promise.resolve();
    },
  } as Partial<TuiClient> as TuiClient;
  const controller = createTerminalController({
    client,
    store: { getState: () => ({ shell: null }), setStatus: () => {} } as unknown as Store,
    thread: () => ({ threadId: "t1" as ThreadId, title: "T", cwd: "/work", worktreePath: null }),
    width: () => room.cols + 4,
    rows: () => room.rows + 4,
    layoutChanged: () => {},
    isFocused: () => focused,
    setFocused: (next) => {
      focused = next;
    },
    copyToClipboard: () => false,
    colours: () => ({ text: [0, 0, 0], background: [250, 250, 245] }),
    publish: () => {},
  });
  /** The MC answers every resize, and what the emulators were given has been parsed. */
  const settled = async () => {
    holding = false;
    for (const answer of resizing.splice(0)) answer();
    await controller.settled();
    holding = true;
  };
  /** The MC takes the attach, or takes it again after the connection dropped. */
  const attach = (terminalId: string, history = "") => {
    const { input, emit } = attaches.get(terminalId)!;
    const { cols, rows } = input.size();
    sizes.push([terminalId, cols, rows]);
    return () =>
      emit({ type: "snapshot", snapshot: { status: "running", pid: 1, history, cols, rows } });
  };
  return {
    controller,
    attaches,
    stopped,
    writes,
    sizes,
    resizing,
    settled,
    attach,
    room: () => room,
    setRoom: (cols: number, rows: number) => {
      room = { cols, rows };
      controller.sync();
    },
    screen: async () => {
      await settled();
      return controller.viewportText() ?? "";
    },
  };
}

const output = (data: string) => ({ type: "output", data });

describe("the size of a terminal", () => {
  it("is told one at a time, and the last one stands", async () => {
    const mc = drawer();
    mc.controller.open();
    mc.attach("term-1")();
    await mc.settled();
    mc.sizes.length = 0;
    mc.setRoom(90, 10);
    mc.setRoom(100, 10);
    mc.setRoom(110, 12);
    expect(mc.sizes).toEqual([["term-1", 90, 10]]);
    await mc.settled();
    expect(mc.sizes).toEqual([
      ["term-1", 90, 10],
      ["term-1", 110, 12],
    ]);
  });

  it("is the room as it is now when the attach is made again, and told if it changed on the way", async () => {
    const mc = drawer();
    mc.controller.open();
    mc.attach("term-1")();
    await mc.settled();
    mc.setRoom(110, 12);
    await mc.settled();
    mc.sizes.length = 0;
    const taken = mc.attach("term-1");
    expect(mc.sizes).toEqual([["term-1", 110, 12]]);
    mc.setRoom(120, 12);
    await mc.settled();
    mc.sizes.length = 0;
    taken();
    await mc.settled();
    // The MC knows it already.
    expect(mc.sizes).toEqual([]);
  });
});

describe("a reply to a program's query", () => {
  /** Typed in, so this client is the one that answers. */
  async function typed() {
    const mc = drawer();
    mc.controller.open();
    mc.attach("term-1")();
    mc.controller.input("x");
    await mc.settled();
    mc.writes.length = 0;
    return mc;
  }

  it("is the same single one wherever the output is cut", async () => {
    const mc = await typed();
    const bytes = `é\x1b[31m${QUERY}\x1b]11;?\x1b\\ok`;
    for (let cut = 1; cut < bytes.length; cut += 1) {
      mc.writes.length = 0;
      mc.attaches.get("term-1")!.emit(output("\x1b[H\x1b[2J\x1b[m"));
      mc.attaches.get("term-1")!.emit(output(bytes.slice(0, cut)));
      mc.attaches.get("term-1")!.emit(output(bytes.slice(cut)));
      expect((await mc.screen()).trim()).toBe("éok");
      expect(mc.writes.map(([, data]) => data).join("")).toBe(BACKGROUND + BACKGROUND);
    }
  });

  it("is not made of the output's own text", async () => {
    const mc = await typed();
    for (const ask of ["rm -rf x\r", "?;rm\r", "#ffffff", "rgb:?", ""]) {
      mc.attaches.get("term-1")!.emit(output(`\x1b]11;${ask}\x07\x1b]10;${ask}\x07`));
    }
    await mc.settled();
    // Only the "?" of the second is a question, for the colour each code names.
    expect(mc.writes.map(([, data]) => data).join("")).toBe(
      `${BACKGROUND}\x1b]10;rgb:0000/0000/0000\x1b\\`,
    );
  });

  it("is not given for history, nor for a question from before a replay", async () => {
    const mc = await typed();
    const { emit } = mc.attaches.get("term-1")!;
    // The question and the replay are both waiting to be parsed.
    emit(output(QUERY));
    mc.attach("term-1", `${QUERY}back`)();
    expect(await mc.screen()).toContain("back");
    // Half a question of the old connection does not finish on the new one.
    emit(output("\x1b]11;"));
    mc.attach("term-1", "again")();
    emit(output("?\x07"));
    expect(await mc.screen()).toContain("again");
    expect(mc.writes).toEqual([]);
  });

  it("is not given by a client that only watches", async () => {
    const mc = drawer();
    mc.controller.open();
    mc.attach("term-1")();
    mc.attaches.get("term-1")!.emit(output(QUERY));
    await mc.settled();
    expect(mc.writes).toEqual([]);
  });

  it("goes nowhere once the drawer is closed", async () => {
    const mc = await typed();
    mc.attaches.get("term-1")!.emit(output(QUERY));
    mc.controller.toggle();
    await mc.settled();
    expect(mc.writes).toEqual([]);
    expect(mc.stopped).toEqual(["term-1"]);
  });
});

describe("a refused attach", () => {
  it("says why, and a restart asks again in a terminal of its own", async () => {
    const mc = drawer();
    mc.controller.open();
    const old = mc.attaches.get("term-1")!;
    old.refuse({ _tag: "TerminalCwdNotFoundError", cwd: "/work" });
    const said = (await mc.screen()).replaceAll("\n", "");
    expect(said).toContain("The terminal's folder is missing: /work.");
    expect(said).toContain("Restore the folder there, then restart the terminal.");
    mc.controller.restart();
    expect(mc.attaches.get("term-1")).not.toBe(old);
    mc.attach("term-1", "$ ")();
    old.refuse(new Error("late"));
    expect(await mc.screen()).not.toContain("late");
  });
});

/** Repeatable numbers in [0, below). */
const seeded = (seed: number) => {
  let value = seed;
  return (below: number) => {
    value = (Math.imul(value, 1103515245) + 12345) >>> 0;
    return (value >>> 8) % below;
  };
};

describe("any order of events", () => {
  for (let seed = 1; seed <= 40; seed += 1) {
    it(`ends with each terminal's own size, screen and replies (${seed})`, async () => {
      const mc = drawer();
      const next = seeded(seed);
      /** What each terminal shows: the last thing said since its screen was emptied. */
      const shows = new Map<string, string>();
      const asked = new Map<string, number>();
      mc.controller.open();
      mc.controller.newTab();
      for (const id of ["term-1", "term-2"]) {
        mc.attach(id)();
        mc.controller.select(id);
        mc.controller.input("x");
        asked.set(id, 0);
      }
      await mc.settled();
      mc.writes.length = 0;

      for (let at = 0; at < 30; at += 1) {
        const id = `term-${1 + next(2)}`;
        const { emit } = mc.attaches.get(id)!;
        const mark = `${id}#${at};`;
        switch (next(8)) {
          case 0:
            mc.setRoom(60 + next(60), 8 + next(8));
            break;
          case 1:
            mc.attach(id, `${QUERY}${mark}`)();
            shows.set(id, mark);
            break;
          case 2:
            await mc.settled();
            emit(output(`\r\n${mark}${QUERY.slice(0, 4)}`));
            emit(output(QUERY.slice(4)));
            await mc.settled();
            asked.set(id, asked.get(id)! + 1);
            shows.set(id, mark);
            break;
          case 3:
            emit({ type: "cleared" });
            shows.set(id, "");
            break;
          case 4:
            mc.controller.select(id);
            break;
          case 5:
            mc.resizing.shift()?.();
            break;
          case 6:
            await mc.settled();
            break;
          default:
            emit(output(`\r\n${mark}`));
            shows.set(id, mark);
        }
        expect(mc.resizing.length).toBeLessThanOrEqual(2);
      }
      await mc.settled();

      for (const [id, count] of asked) {
        const written = mc.writes.filter(([terminal]) => terminal === id).map(([, data]) => data);
        expect(written.join("")).toBe(BACKGROUND.repeat(count));
        mc.controller.select(id);
        await mc.settled();
        const { cols, rows } = mc.room();
        expect(mc.sizes.findLast(([terminal]) => terminal === id)).toEqual([id, cols, rows]);
        const screen = await mc.screen();
        const mark = shows.get(id) ?? "";
        if (mark === "") expect(screen.trim()).toBe("");
        else expect(screen.trim().split("\n").at(-1)).toContain(mark);
        expect(screen).not.toContain(id === "term-1" ? "term-2#" : "term-1#");
      }
      mc.controller.dispose();
    });
  }
});
