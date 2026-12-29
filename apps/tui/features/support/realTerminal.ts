// Clients sharing the terminals of a real MC (support/realMc.ts), each with a drawer model and
// a room of its own. Waits end on the next event that makes them true; the runner's timeout
// fails what never comes.
import type { TerminalAttachStreamEvent, ThreadId } from "@hal-c2/contracts";

import type { TuiClient } from "../../src/connection.ts";
import {
  createTerminalController,
  type TerminalController,
  type TuiTerminalState,
} from "../../src/host/terminalState.ts";
import { makeHttpSocketTicketMinter } from "../../src/socketTicket.ts";
import type { Store } from "../../src/store.ts";
import { connectRealMc, startRealMc, type RealMc } from "./realMc.ts";
import type { StepContext } from "../steps.ts";

export const THREAD_ID = "shared-thread" as ThreadId;
export const TERMINAL_ID = "term-1";

export interface Room {
  readonly cols: number;
  readonly rows: number;
}

/** One client looking at the thread's terminal. */
export interface Viewer {
  readonly client: TuiClient;
  readonly controller: TerminalController;
  /** What reached its terminal, oldest first. */
  readonly events: TerminalAttachStreamEvent[];
  /** What it wrote to the shell. */
  readonly writes: string[];
  /** The rooms it told the MC of while attached. */
  readonly resizes: Room[];
  /** What its status line said. */
  readonly statuses: string[];
  /** Attach streams it has open. */
  readonly attached: () => number;
  readonly state: () => TuiTerminalState;
  readonly text: () => string;
  /** Gives the terminal's screen this much room. */
  readonly setRoom: (room: Room) => void;
  /** Resolves on the first event after which `done` holds. */
  readonly until: (done: () => boolean) => Promise<void>;
  /** Drops its connection, which it opens again. */
  readonly drop: () => void;
}

export interface Terminals {
  readonly mc: RealMc;
  /** The project's folder, inside the MC's scratch home. */
  readonly folder: string;
  readonly viewer: (room: Room) => Promise<Viewer>;
}

const RealWebSocket = globalThis.WebSocket;

const onCleanup = (ctx: StepContext, cleanup: () => unknown) => {
  ctx.cleanups = [...((ctx.cleanups as Array<() => unknown>) ?? []), cleanup];
};

export async function startTerminals(ctx: StepContext): Promise<Terminals> {
  const mc = await startRealMc();
  onCleanup(ctx, () => mc.stop());
  // Every socket a client opens, by the ticket in its address, for a scenario that drops one.
  const sockets: Array<{ readonly url: string; readonly socket: WebSocket }> = [];
  globalThis.WebSocket = class extends RealWebSocket {
    constructor(url: string | URL, protocols?: string | string[]) {
      super(url, protocols);
      sockets.push({ url: String(url), socket: this });
    }
  } as typeof WebSocket;
  onCleanup(ctx, () => {
    globalThis.WebSocket = RealWebSocket;
  });
  const folder = `${mc.home}/project`;
  await Bun.write(`${folder}/README.md`, "");

  const viewer = async (first: Room): Promise<Viewer> => {
    const mint = makeHttpSocketTicketMinter({ origin: mc.origin, bearerToken: mc.accessToken });
    const tickets: string[] = [];
    const real = await connectRealMc(mc, async () => {
      const url = await mint();
      tickets.push(new URL(url).search.slice(1));
      return url;
    });
    onCleanup(ctx, () => real.dispose());

    let room = first;
    let focused = false;
    let state!: TuiTerminalState;
    let attached = 0;
    const events: TerminalAttachStreamEvent[] = [];
    const writes: string[] = [];
    const resizes: Room[] = [];
    const statuses: string[] = [];
    const waiting = new Set<() => void>();
    const happened = () => {
      for (const resolve of waiting) resolve();
      waiting.clear();
    };
    const client: TuiClient = {
      ...real,
      subscribeTerminal: (input, onEvent, onRefused) => {
        attached += 1;
        const stop = real.subscribeTerminal(
          input,
          (event, ack) => {
            events.push(event);
            onEvent(event, ack);
            happened();
          },
          onRefused,
        );
        return () => {
          attached -= 1;
          stop();
        };
      },
      terminalWrite: (thread, terminal, data) => {
        writes.push(data);
        return real.terminalWrite(thread, terminal, data);
      },
      terminalResize: (thread, terminal, cols, rows) => {
        resizes.push({ cols, rows });
        return real.terminalResize(thread, terminal, cols, rows);
      },
    };
    const controller = createTerminalController({
      client,
      store: {
        getState: () => ({ shell: null }),
        setStatus: (text: string) => {
          statuses.push(text);
          happened();
        },
      } as unknown as Store,
      thread: () => ({
        threadId: THREAD_ID,
        title: "Shared",
        cwd: folder,
        worktreePath: null,
      }),
      // The drawer's frame around the screen.
      width: () => room.cols + 4,
      rows: () => room.rows + 4,
      layoutChanged: () => {},
      isFocused: () => focused,
      setFocused: (next) => {
        focused = next;
      },
      copyToClipboard: () => false,
      publish: (next) => {
        state = next;
        happened();
      },
    });
    // The shell and what it runs end here, not with the MC.
    onCleanup(ctx, () => real.terminalClose(THREAD_ID, TERMINAL_ID).catch(() => {}));
    onCleanup(ctx, () => controller.dispose());
    return {
      client,
      controller,
      events,
      writes,
      resizes,
      statuses,
      attached: () => attached,
      state: () => state,
      text: () => controller.viewportText() ?? "",
      setRoom: (next) => {
        room = next;
        controller.sync();
      },
      until: async (done) => {
        while (!done()) await new Promise<void>((resolve) => waiting.add(resolve));
      },
      drop: () => {
        for (const { url, socket } of sockets) {
          if (tickets.some((ticket) => url.includes(ticket))) socket.close();
        }
      },
    };
  };
  return { mc, folder, viewer };
}
