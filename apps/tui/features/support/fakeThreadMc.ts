// A fake protocol-3 MC serving one thread stream, for the streaming catch-up
// scenarios (timeline/streaming.feature): the real client (`makeTuiClient`)
// connects to it, so its resume, resync and apply-once logic is what runs.
//
// The thread is a list of entity rows plus an event log. A `sub` without an
// offset gets a snapshot of the rows with every event applied; one with an
// offset gets the events after it. Steps append events, drop the sockets, keep
// the MC unreachable (no socket URL is minted), hold events back, cut a
// catch-up after its first frame, send a `resync`, and take the thread's MC out
// of the cluster and back. It records each stream `sub` so steps can check what
// the client asked for and what it was sent, and each command it was given. A
// window can start inside its first run (`partial`) and grows by `more`, whose
// answer a slow connection can hold back (`holdPages`). The real MC is covered by
// `mix features` (mc/streams/*.feature).
import type { ServerWebSocket } from "bun";

import { ORCHESTRATION_V2_WS_METHODS } from "@hal-c2/contracts";

import type { WindowCut } from "../../../../packages/client-runtime/src/v3/clusterSocket.ts";
import { applyPatch, type Patch } from "../../../../packages/client-runtime/src/v3/patch.ts";

type Entity = Record<string, unknown>;
export type ThreadRow = readonly [kind: string, id: string, entity: Entity];
export type ThreadEvent = readonly [
  seq: number,
  kind: string,
  id: string,
  patch: Patch,
  at: number,
];

const HANDLE = "fake-log-1";

/** The smallest config a protocol-3 client decodes. */
const config = (environmentId: string) => ({
  auth: {
    policy: "loopback-browser",
    bootstrapMethods: ["one-time-token"],
    sessionMethods: ["bearer-access-token"],
    sessionCookieName: "hal_c2_session",
  },
  availableEditors: [],
  cwd: "/srv/fake-mc",
  environment: {
    environmentId,
    label: environmentId,
    platform: { os: "linux", arch: "x64" },
    serverVersion: "0.0.0",
    orchestrationProtocolVersion: 3,
    capabilities: {},
  },
  issues: [],
  keybindingRules: [],
  keybindings: [],
  keybindingsConfigPath: "/srv/fake-mc/keybindings.json",
  observability: {
    localTracingEnabled: false,
    logsDirectoryPath: "/srv/fake-mc/logs",
    otlpLogsEnabled: false,
    otlpMetricsEnabled: false,
    otlpTracesEnabled: false,
  },
  providers: [],
  settings: {},
});

/** A stream `sub` the client sent, and how the MC answered it. */
export interface StreamSub {
  readonly offset: number | null;
  readonly handle: string | undefined;
  /** The window the sub asked for (`{items}` or `{floor}`); absent: the whole thread. */
  readonly window:
    | {
        readonly items?: number;
        readonly floor?: number | null;
        readonly partial?: boolean;
        readonly cut?: WindowCut;
      }
    | undefined;
  /** The first run (ordinal) the snapshot held: null is the thread's start. */
  floor?: number | null;
  /** The turn items each `more` asked for, and the rows its page brought, as `kind:id`. */
  readonly pages: Array<{ readonly items: number; readonly rows: ReadonlyArray<string> }>;
  /** The snapshot's rows, as `kind:id`. */
  rows?: string[];
  /** "snapshot": the whole thread; "events": what came after the offset; "refused". */
  answer: "snapshot" | "events" | "refused";
  /** The events this sub was sent, by sequence. */
  readonly sent: number[];
}

interface Live {
  readonly ws: ServerWebSocket<SocketData>;
  readonly id: number;
  readonly sub: StreamSub;
  /** The newest sequence this subscription was sent. */
  at: number;
  /** What it holds of the thread; absent: all of it. */
  window?: Window;
}

/** Where a client's thread starts: a run, and with `cut` a place inside it. */
interface Window {
  readonly floor: number | null;
  readonly cut?: WindowCut | undefined;
}

interface SocketData {
  readonly shells: number[];
}

export interface FakeThreadMcOptions {
  readonly threadId: string;
  readonly rows: ReadonlyArray<ThreadRow>;
  /** The MC the thread lives on, as `config` names it for `environmentId`. */
  readonly environmentId: string;
  readonly mc: string;
}

export interface FakeThreadMc {
  readonly origin: string;
  readonly environmentId: string;
  readonly subs: StreamSub[];
  /** The commands the client sent (`orchestration.dispatchCommand`), all accepted. */
  readonly commands: Entity[];
  /** The newest sequence in the log. */
  readonly head: number;
  /** How many subscriptions follow the thread now. */
  readonly live: number;
  /** A socket URL, or a failure while the MC cannot be reached. */
  mintSocketUrl(): Promise<string>;
  /**
   * Log events (`[kind, id, patch]`) and send them to the subscriptions that are
   * live, unless `withhold`: then they are only logged, as a client too slow to read them.
   */
  append(events: ReadonlyArray<readonly [string, string, Patch]>, withhold?: boolean): void;
  /** Close every socket; `unreachable` keeps the client from connecting again. */
  drop(unreachable?: boolean): void;
  reachable(): void;
  /** The next resumed sub is sent its first event, and nothing more until the sockets drop. */
  cutNextCatchUp(): void;
  /** Sends the rest of the catch-up that was cut, if its socket is still there. */
  endCatchUp(): void;
  /** Pages asked for from now on are on their way until they are let through. */
  holdPages(): void;
  /** How many pages are on their way. */
  readonly held: number;
  /** Lets the pages on their way arrive; the ones asked for after them are held again. */
  releaseHeld(): void;
  /** Lets every page through from now on. */
  releasePages(): void;
  /** Tell each live stream subscription to resync from what it was sent. */
  resync(): void;
  /** The thread's MC leaves the cluster (false) or rejoins it (true). */
  setOnline(online: boolean): void;
  until(check: () => boolean, what: string): Promise<void>;
  stop(): void;
}

const UNTIL_TIMEOUT_MS = 10_000;

export function startFakeThreadMc(options: FakeThreadMcOptions): FakeThreadMc {
  const log: ThreadEvent[] = [];
  const subs: StreamSub[] = [];
  const commands: Entity[] = [];
  const live = new Set<Live>();
  const sockets = new Set<ServerWebSocket<SocketData>>();
  let unreachable = false;
  let online = true;
  let cutNext = false;
  let restOfCut: (() => void) | null = null;
  /** The pages held back; null while they go out at once. */
  let heldPages: Array<() => void> | null = null;
  let ticket = 0;
  const waiters = new Set<() => void>();
  const changed = () => {
    for (const waiter of waiters) waiter();
  };
  // A real MC's log is long past its start by the time a client opens the thread.
  const head = () => log.at(-1)?.[0] ?? 100;
  const send = (ws: ServerWebSocket<SocketData>, frame: unknown) => ws.send(JSON.stringify(frame));

  // What the MC's `Streams.View` does for a window (view.ex `take` and `in_window?`): the
  // floor is the ordinal of the oldest of the newest runs before `held` that together hold
  // `items` turn items (null: every run), and a turn item, message or node is held when its
  // run is at or above the floor, a queued run whatever its ordinal, a rolled-back one never.
  // For a client that understands it, a run with more than `items` of its own is cut to its
  // newest, and one already cut grows by the next ones. A row's place stands for the event
  // that created it.
  const take = (
    rows: ReadonlyArray<ThreadRow>,
    items: number,
    partial: boolean,
    held?: Window,
  ): Window => {
    const counts = new Map<unknown, number>();
    for (const [kind, , entity] of rows) {
      if (kind === "turn-item") counts.set(entity.runId, (counts.get(entity.runId) ?? 0) + 1);
    }
    const runs = rows
      .filter(([kind, , run]) => kind === "run" && run.status !== "rolled_back")
      .map(([, id, run]) => ({ id, ordinal: Number(run.ordinal ?? 0) }))
      .filter((run) => typeof held?.floor !== "number" || run.ordinal < held.floor)
      .sort((a, b) => b.ordinal - a.ordinal);
    if (held?.cut) {
      const cut = cutRun(rows, held.cut.run, items, held.cut);
      return cut ? { ...held, cut } : { floor: runs.length === 0 ? null : held.floor };
    }
    let count = 0;
    for (const [at, run] of runs.entries()) {
      const own = counts.get(run.id) ?? 0;
      const cut = partial && own > items ? cutRun(rows, run.id, items - count) : undefined;
      if (cut) return { floor: run.ordinal, cut };
      count += own;
      if (count >= items) return { floor: at === runs.length - 1 ? null : run.ordinal };
    }
    return { floor: null };
  };

  const isUsers = ([, , entity]: ThreadRow) =>
    entity.role === "user" || entity.type === "user_message";
  const leftOut = (cut: WindowCut, row: ThreadRow, at: number) =>
    row[2].runId === cut.run && at < cut.from && !isUsers(row) && !cut.keep.includes(row[1]);

  const cutRun = (
    rows: ReadonlyArray<ThreadRow>,
    run: string,
    items: number,
    held?: WindowCut,
  ): WindowCut | undefined => {
    const own = (row: ThreadRow) => row[0] === "turn-item" && row[2].runId === run;
    const before = rows.flatMap((row, at) =>
      own(row) && !isUsers(row) && (held === undefined || leftOut(held, row, at)) ? [at] : [],
    );
    if (before.length <= items) return undefined;
    const from = before[before.length - items]!;
    const keep = rows.flatMap((row, at) =>
      own(row) && at >= from && row[2].messageId ? [String(row[2].messageId)] : [],
    );
    return { run, from, keep, items: before.length - items };
  };

  const inWindow = (rows: ReadonlyArray<ThreadRow>, { floor, cut }: Window, row: ThreadRow) => {
    if (!["turn-item", "message", "node"].includes(row[0])) return true;
    const run = rows.find(([kind, id]) => kind === "run" && id === row[2].runId)?.[2];
    if (run === undefined) return true;
    if (run.status === "rolled_back") return false;
    if (cut && leftOut(cut, row, rows.indexOf(row))) return false;
    return run.status === "queued" || floor === null || Number(run.ordinal ?? 0) >= floor;
  };

  const snapshotRows = (): ThreadRow[] => {
    const entities = new Map<string, ThreadRow>();
    for (const row of options.rows) entities.set(`${row[0]}\u0000${row[1]}`, row);
    for (const [, kind, id, patch] of log) {
      const key = `${kind}\u0000${id}`;
      const next = applyPatch(entities.get(key)?.[2], patch);
      if (next === null) entities.delete(key);
      else entities.set(key, [kind, id, next]);
    }
    return [...entities.values()];
  };

  const sendEvents = (entry: Live, events: ReadonlyArray<ThreadEvent>) => {
    if (events.length === 0) return;
    entry.at = events.at(-1)![0];
    entry.sub.sent.push(...events.map(([seq]) => seq));
    send(entry.ws, { t: "events", id: entry.id, offset: entry.at, events });
  };

  const subscribeStream = (ws: ServerWebSocket<SocketData>, id: number, frame: Entity) => {
    const offset = typeof frame.offset === "number" ? frame.offset : null;
    const handle = typeof frame.handle === "string" ? frame.handle : undefined;
    const resumes = offset !== null && handle === HANDLE && offset <= head();
    const window = frame.window as StreamSub["window"];
    const sub: StreamSub = {
      offset,
      handle,
      window,
      answer: resumes ? "events" : "snapshot",
      sent: [],
      pages: [],
    };
    subs.push(sub);
    for (const entry of live) if (entry.ws === ws && entry.id === id) live.delete(entry);
    if (!online) {
      sub.answer = "refused";
      send(ws, { t: "error", id, reason: "unknown MC" });
      return;
    }
    const entry: Live = { ws, id, sub, at: resumes ? offset : head() };
    if (window) entry.window = { floor: window.floor ?? null, cut: window.cut };
    if (!resumes) {
      const all = snapshotRows();
      if (window?.items !== undefined) {
        entry.window = take(all, window.items, window.partial === true);
      }
      const holds = entry.window;
      const rows = holds ? all.filter((row) => inWindow(all, holds, row)) : all;
      if (holds) sub.floor = holds.floor;
      sub.rows = rows.map(([kind, rowId]) => `${kind}:${rowId}`);
      send(ws, {
        t: "snapshot",
        id,
        rows,
        part: 0,
        done: true,
        offset: head(),
        at: Date.now(),
        floor: null,
        ...holds,
        handle: HANDLE,
      });
    }
    const sendMissing = () => {
      sendEvents(
        entry,
        log.filter(([seq]) => seq > entry.at),
      );
      send(ws, { t: "live", id, offset: entry.at });
      live.add(entry);
    };
    if (resumes && cutNext) {
      // Part of the catch-up reaches the client, then nothing until the sockets drop.
      cutNext = false;
      sendEvents(entry, log.filter(([seq]) => seq > entry.at).slice(0, 1));
      restOfCut = sendMissing;
      return;
    }
    sendMissing();
  };

  /** The next `items` before what a subscription holds: the rest of its first run, or runs. */
  const sendPage = (entry: Live, items: number) => {
    const held = entry.window;
    if (!held || !live.has(entry)) return;
    const all = snapshotRows();
    const next = take(all, items, entry.sub.window?.partial === true, held);
    const rows = all.filter((row, at) => {
      if (!["turn-item", "message", "node"].includes(row[0])) return false;
      const before = held.cut
        ? row[2].runId === held.cut.run && at < held.cut.from
        : !inWindow(all, held, row);
      return before && inWindow(all, next, row);
    });
    entry.window = next;
    entry.sub.pages.push({ items, rows: rows.map(([kind, rowId]) => `${kind}:${rowId}`) });
    send(entry.ws, { t: "page", id: entry.id, rows, done: true, offset: entry.at, ...next });
  };

  const server = Bun.serve<SocketData>({
    hostname: "127.0.0.1",
    port: 0,
    idleTimeout: 0,
    fetch: (request, bun) => {
      const url = new URL(request.url);
      if (url.pathname === "/ws" && bun.upgrade(request, { data: { shells: [] } })) {
        return undefined;
      }
      return new Response("not found", { status: 404 });
    },
    websocket: {
      open: (ws) => {
        sockets.add(ws);
        send(ws, { t: "hello", mc: "home@fake", protocol: 3 });
        changed();
      },
      close: (ws) => {
        sockets.delete(ws);
        for (const entry of live) if (entry.ws === ws) live.delete(entry);
        changed();
      },
      message: (ws, raw) => {
        const frame = JSON.parse(String(raw)) as Entity & { t: string; id?: number };
        if (frame.t === "ping") send(ws, { t: "pong" });
        if (frame.t === "rpc") {
          const { id } = frame;
          const payload = frame.payload as Entity;
          if (frame.method === "hal-c2.threadRows" && payload.threadId === options.threadId) {
            const result = { rows: snapshotRows(), next: null, offset: head(), at: Date.now() };
            send(ws, { t: "rpc.result", id, result });
          } else if (frame.method === ORCHESTRATION_V2_WS_METHODS.dispatchCommand) {
            commands.push(payload);
            send(ws, { t: "rpc.result", id, result: { sequence: head() } });
            changed();
          } else {
            send(ws, { t: "rpc.error", id, error: "unsupported" });
          }
        }
        if (frame.t === "more") {
          const entry = [...live].find((one) => one.ws === ws && one.id === frame.id);
          const answer = () => entry && sendPage(entry, Number(frame.items));
          if (heldPages) heldPages.push(answer);
          else answer();
        }
        if (frame.t === "unsub") {
          for (const entry of live)
            if (entry.ws === ws && entry.id === frame.id) live.delete(entry);
        }
        if (frame.t !== "sub" || typeof frame.id !== "number") return changed();
        const shape = frame.shape as Entity;
        if (shape.type === "config") {
          const environment = String(shape.environment ?? options.environmentId);
          const mc = environment === options.environmentId ? options.mc : "home@fake";
          send(ws, { t: "config", id: frame.id, mc, config: config(environment) });
        } else if (shape.type === "shell") {
          ws.data.shells.push(frame.id);
          send(ws, { t: "shell", id: frame.id, rows: [], mcs: [] });
        } else if (shape.type === "stream" && shape.stream === options.threadId) {
          subscribeStream(ws, frame.id, frame);
        }
        changed();
      },
    },
  });
  const origin = `http://127.0.0.1:${server.port}`;

  return {
    origin,
    environmentId: options.environmentId,
    subs,
    commands,
    get head() {
      return head();
    },
    get live() {
      return live.size;
    },
    mintSocketUrl: async () => {
      if (unreachable) throw new Error("the MC cannot be reached");
      return `ws://127.0.0.1:${server.port}/ws?wsTicket=fake-${++ticket}`;
    },
    append: (events, withhold = false) => {
      const at = Date.now();
      const logged = events.map(([kind, id, patch], index): ThreadEvent => {
        return [head() + index + 1, kind, id, patch, at];
      });
      log.push(...logged);
      if (withhold) return;
      for (const entry of live) sendEvents(entry, logged);
    },
    drop: (keepAway = false) => {
      unreachable = keepAway;
      restOfCut = null;
      for (const ws of sockets) ws.close(1012, "MC restarting");
    },
    reachable: () => {
      unreachable = false;
    },
    holdPages: () => {
      heldPages ??= [];
    },
    releaseHeld: () => {
      for (const answer of heldPages?.splice(0) ?? []) answer();
      changed();
    },
    releasePages: () => {
      const held = heldPages ?? [];
      heldPages = null;
      for (const answer of held) answer();
      changed();
    },
    get held() {
      return heldPages?.length ?? 0;
    },
    cutNextCatchUp: () => {
      cutNext = true;
    },
    endCatchUp: () => {
      restOfCut?.();
      restOfCut = null;
    },
    resync: () => {
      for (const entry of [...live]) {
        live.delete(entry);
        send(entry.ws, { t: "resync", id: entry.id, offset: entry.at });
      }
    },
    setOnline: (next) => {
      online = next;
      if (!next) {
        for (const entry of [...live]) {
          live.delete(entry);
          send(entry.ws, { t: "error", id: entry.id, reason: "unknown MC" });
        }
      }
      for (const ws of sockets) {
        for (const id of ws.data.shells) {
          send(ws, { t: "shell.mc", id, mc: options.mc, online: next });
        }
      }
    },
    until: (check, what) =>
      new Promise<void>((resolve, reject) => {
        const timer = setTimeout(() => {
          waiters.delete(waiter);
          reject(new Error(`the fake MC timed out waiting for ${what}`));
        }, UNTIL_TIMEOUT_MS);
        const waiter = () => {
          if (!check()) return;
          clearTimeout(timer);
          waiters.delete(waiter);
          resolve();
        };
        waiters.add(waiter);
        waiter();
      }),
    stop: () => server.stop(true),
  };
}
