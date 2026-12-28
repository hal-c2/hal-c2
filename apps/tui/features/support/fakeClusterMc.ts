// A fake protocol-3 MC fronting a cluster, for connections/connection-health.feature:
// the real client (`makeTuiClient`, joined by `makeClusterClient` as the terminal
// does) connects to it, so its one-socket cluster, its stream resumes and its shell
// `have` are what run. Each member is an MC with one project and its threads; the
// shell answers a `have` as the MC does (`HalC2.Shell.subscribe`): only what the
// client lacks, every row of an MC it marks `reset`. The fake records every socket
// and every `sub`, and can hold the shell or a thread's snapshot back to play a slow
// MC. The real MC is covered by `mix features`.
import type { ServerWebSocket } from "bun";

import {
  OrchestrationProjectShell,
  OrchestrationV2AppThread,
  OrchestrationV2ConversationMessage,
  OrchestrationV2ThreadShell,
} from "@hal-c2/contracts";
import * as Schema from "effect/Schema";

import {
  v2Project,
  v2Projection,
  v2ThreadShell,
} from "../../../../packages/client-runtime/src/state/orchestrationV2TestFixtures.ts";

type Entity = Record<string, unknown>;

const encodeProject = Schema.encodeSync(Schema.toCodecJson(OrchestrationProjectShell));
const encodeThreadShell = Schema.encodeSync(Schema.toCodecJson(OrchestrationV2ThreadShell));
const encodeMessage = Schema.encodeSync(Schema.toCodecJson(OrchestrationV2ConversationMessage));
const encodeThread = Schema.encodeSync(Schema.toCodecJson(OrchestrationV2AppThread));

const HANDLE = "fake-cluster-log";
/** Where every thread's log stands; a real one is long past its start. */
const HEAD = 100;

export interface FakeMember {
  readonly environmentId: string;
  readonly mc: string;
  readonly label: string;
  /** Thread ids and titles, all in the member's one project. */
  readonly threads: ReadonlyArray<{ readonly id: string; readonly title: string }>;
}

/** A `sub` the client sent: on which socket (1-based), for what, from where. */
export interface ClusterSub {
  readonly socket: number;
  readonly shape: Entity;
  readonly offset: number | null;
  readonly handle: string | undefined;
  readonly have: Entity | undefined;
  /** For the shell: the rows its answer carried. */
  answeredRows?: number;
}

/** How one `config` went out: the bytes of each frame, and the pings for parts answered. */
export interface ConfigSent {
  readonly socket: number;
  readonly inParts: boolean;
  readonly frames: number[];
  answered: number;
}

export interface FakeClusterOptions {
  /** Settings of every member's config. */
  readonly settings?: Entity;
  /** False plays an MC from before `frameParts`: every message goes out whole. */
  readonly parts?: boolean;
}

/** The most bytes of a message one part carries (`HalC2.Web.Parts`). */
export const PART_BYTES = 16 * 1024;

export interface FakeClusterMc {
  readonly origin: string;
  /** The first member is the MC the client connects to. */
  readonly members: ReadonlyArray<FakeMember>;
  readonly subs: ClusterSub[];
  /** Sockets opened, and socket URLs minted. */
  readonly sockets: () => number;
  readonly minted: () => number;
  mintSocketUrl(): Promise<string>;
  /** The sockets open now, and the pings the client sent. */
  readonly open: () => number;
  readonly pings: () => number;
  /** Hold every shell answer, or a thread's snapshot, back until `release()`. */
  holdShell(): void;
  holdThread(threadId: string): void;
  release(): void;
  /** Every config sent, whole or in parts: its size, and how many of its parts were heard. */
  readonly configs: ConfigSent[];
  /** The writes (RPCs other than `cluster.status`) the client sent, by method. */
  readonly writes: string[];
  /**
   * Hold every write's answer until `release()`, as an MC whose database write is slow:
   * it still answers pings, which it does beside the write (event-store.feature).
   */
  holdWrites(): void;
  /** The commands of the messages the MC took, by command id; a repeat is not taken again. */
  taken(): string[];
  /** An agent says `text` in `threadId`. */
  append(threadId: string, text: string): void;
  /** Every write the client sent with what it said, each repeat of it too. */
  readonly asked: ReadonlyArray<{ readonly method: string; readonly payload: Entity }>;
  /** Answer `method` with what `reply` returns, or with the error it throws, from now on. */
  answer(method: string, reply: (payload: Entity) => unknown): void;
  /** Take the next message sent and close the sockets before saying so. */
  dropOnMessage(): void;
  /** Leave the next `count` pings unanswered; `Infinity` until told 0. */
  ignorePings(count: number): void;
  /** Hold every new socket URL back until `releaseSocketUrls()`. */
  holdSocketUrls(): void;
  releaseSocketUrls(): void;
  /**
   * Answer `threadId`'s stream with something the client cannot read for as long as this is
   * on; a client reading it now gets that at once.
   */
  breakThread(threadId: string, broken: boolean): void;
  /** An agent writing in `threadId`: a patch each turn of the event loop while it is followed. */
  floodThread(threadId: string): void;
  /** Patches sent of floods, and those that went out after the client had left the stream. */
  readonly flooded: { sent: number; late: number };
  /** Streams the client left, by thread id. */
  readonly left: string[];
  /** Close every socket; the client may connect again. */
  drop(): void;
  until(check: () => boolean, what: string): Promise<void>;
  stop(): void;
}

const UNTIL_TIMEOUT_MS = 10_000;

/** The smallest config a protocol-3 client decodes. */
const config = (environmentId: string, label: string, settings: Entity) => ({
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
    label,
    platform: { os: "linux", arch: "x64" },
    serverVersion: "0.0.0",
    orchestrationProtocolVersion: 3,
    capabilities: { serverResolvedCommandContext: true },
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
  settings,
});

/** The checkout of every project: a repository on `main` with nothing changed. */
const CLEAN_CHECKOUT = {
  _tag: "snapshot",
  local: {
    isRepo: true,
    hasPrimaryRemote: true,
    isDefaultRef: true,
    refName: "main",
    hasWorkingTreeChanges: false,
    workingTree: { files: [], insertions: 0, deletions: 0 },
  },
  remote: null,
};

const projectId = (member: FakeMember) => `project-${member.environmentId}`;

function shellRows(member: FakeMember): Array<readonly [string, string, string, Entity]> {
  const project = encodeProject({ ...v2Project, id: projectId(member) as never }) as Entity;
  return [
    [member.mc, String(project.id), "project", project],
    ...member.threads.map(({ id, title }): readonly [string, string, string, Entity] => [
      member.mc,
      id,
      "thread",
      encodeThreadShell({
        ...v2ThreadShell,
        id: id as never,
        projectId: projectId(member) as never,
        title,
      }) as Entity,
    ]),
  ];
}

function threadRow(
  member: FakeMember,
  id: string,
  title: string,
): readonly [string, string, Entity] {
  const thread = encodeThread({
    ...v2Projection.thread,
    id: id as never,
    projectId: projectId(member) as never,
    title,
  }) as Entity;
  return ["thread", id, thread];
}

/** A message as a thread's log carries it. */
const messageRow = (threadId: string, id: string, role: "user" | "assistant", text: string) =>
  encodeMessage({
    createdBy: role === "user" ? "user" : "agent",
    creationSource: role === "user" ? "web" : "provider",
    id,
    threadId,
    runId: null,
    nodeId: null,
    role,
    text,
    attachments: [],
    streaming: false,
    createdAt: v2Projection.updatedAt,
    updatedAt: v2Projection.updatedAt,
  } as unknown as OrchestrationV2ConversationMessage) as Entity;

/** Patches already on their way when the MC hears that a stream was left. */
const LATE_PATCHES = 50;

interface SocketData {
  readonly number: number;
  /** The client asked for large messages in parts (`frameParts=1`). */
  readonly parts: boolean;
  /** Sends the next part: the MC does by the pong of the one before. */
  next?: () => void;
}

/** `text` cut between characters into pieces of at most `PART_BYTES`, as the MC cuts it. */
function pieces(text: string): string[] {
  const bytes = Buffer.from(text);
  const cut: string[] = [];
  for (let from = 0; from < bytes.length;) {
    let to = Math.min(from + PART_BYTES, bytes.length);
    while (to < bytes.length && (bytes[to]! & 0xc0) === 0x80) to--;
    cut.push(bytes.toString("utf8", from, to));
    from = to;
  }
  return cut;
}

export function startFakeClusterMc(
  members: ReadonlyArray<FakeMember>,
  options: FakeClusterOptions = {},
): FakeClusterMc {
  const home = members[0]!;
  const configs: ConfigSent[] = [];
  const subs: ClusterSub[] = [];
  const sockets = new Set<ServerWebSocket<SocketData>>();
  let opened = 0;
  let minted = 0;
  let pings = 0;
  let holdShell = false;
  let holdWrites = false;
  const writes: string[] = [];
  const heldThreads = new Set<string>();
  const held: Array<() => void> = [];
  const waiters = new Set<() => void>();
  const changed = () => {
    for (const waiter of waiters) waiter();
  };
  const asked: Array<{ method: string; payload: Entity }> = [];
  const answers = new Map<string, (payload: Entity) => unknown>();
  /** Each thread's log past `HEAD`. */
  const logs = new Map<string, unknown[][]>();
  const log = (threadId: string) => logs.getOrInsertComputed(threadId, () => []);
  /** What each command answered, by command id. */
  const outcomes = new Map<string, { readonly sequence: number }>();
  /** The streams followed now, by socket and sub id. */
  const following = new Map<
    string,
    { ws: ServerWebSocket<SocketData>; id: number; threadId: string }
  >();
  const flooded = { sent: 0, late: 0 };
  const left: string[] = [];
  const broken = new Set<string>();
  let dropOnMessage = false;
  let ignoredPings = 0;
  let heldUrls: Array<() => void> | null = null;
  const send = (ws: ServerWebSocket<SocketData>, frame: unknown) => ws.send(JSON.stringify(frame));
  // Every MC's rows stand at one revision of one epoch: nothing changes while the client is away.
  const at = (member: FakeMember) => [`epoch-${member.mc}`, 1] as const;

  // A frame larger than a part goes to a client that takes parts as parts, each followed
  // by a ping; the next goes out by its pong.
  const sendConfig = (ws: ServerWebSocket<SocketData>, id: number, frame: Entity) => {
    const text = JSON.stringify(frame);
    const size = Buffer.byteLength(text);
    const inParts = options.parts !== false && ws.data.parts && size > PART_BYTES;
    const sent: ConfigSent = { socket: ws.data.number, inParts, frames: [], answered: 0 };
    configs.push(sent);
    const texts = inParts ? pieces(text) : [text];
    const sendPart = (part: number) => {
      const done = part === texts.length - 1;
      const line = inParts ? `{"t":"part","id":${id},"part":${part},"done":${done}}\n` : "";
      const whole = line + texts[part]!;
      sent.frames.push(Buffer.byteLength(whole));
      ws.data.next = () => {
        sent.answered++;
        if (!done) sendPart(part + 1);
        changed();
      };
      ws.send(whole);
      if (inParts) ws.ping(String(part));
    };
    sendPart(0);
  };

  const answerShell = (ws: ServerWebSocket<SocketData>, id: number, sub: ClusterSub) => {
    const have = (sub.have ?? {}) as Record<string, unknown>;
    const mcs = members.map((member) => {
      const [epoch, rev] = at(member);
      const held = have[member.mc];
      const current = Array.isArray(held) && held[0] === epoch && held[1] === rev;
      return {
        member,
        entry: {
          mc: member.mc,
          online: true,
          environment: member.environmentId,
          epoch,
          rev,
          reset: !current,
        },
      };
    });
    const rows = mcs.flatMap(({ member, entry }) => (entry.reset ? shellRows(member) : []));
    sub.answeredRows = rows.length;
    send(ws, { t: "shell", id, mcs: mcs.map(({ entry }) => entry), rows });
  };

  const append = (threadId: string, id: string, patch: Entity) => {
    const events = log(threadId);
    const event = [HEAD + events.length + 1, "message", id, patch, Date.now()];
    events.push(event);
    for (const at of following.values()) {
      if (at.threadId === threadId)
        send(at.ws, { t: "events", id: at.id, events: [event], offset: event[0] });
    }
    return HEAD + events.length;
  };

  /** Takes a message once, as the MC does: a repeat of its command is answered the same. */
  const takeMessage = (payload: Entity) => {
    const commandId = String(payload.commandId);
    const before = outcomes.get(commandId);
    if (before !== undefined) return before;
    const threadId = String(payload.threadId);
    const id = String(payload.messageId);
    const message = messageRow(threadId, id, "user", String(payload.text));
    const outcome = { sequence: append(threadId, id, { s: message }) };
    outcomes.set(commandId, outcome);
    return outcome;
  };

  /** The thread as no client can read it. */
  const unreadable = (id: number, threadId: string) => ({
    t: "snapshot",
    id,
    rows: [["thread", threadId, { id: 7 }]],
    part: 0,
    done: true,
    offset: HEAD,
    at: Date.now(),
    floor: null,
    handle: HANDLE,
  });

  const answerStream = (ws: ServerWebSocket<SocketData>, id: number, sub: ClusterSub) => {
    const member = members.find((entry) => entry.mc === sub.shape.mc);
    const thread = member?.threads.find((entry) => entry.id === sub.shape.stream);
    if (member === undefined || thread === undefined) {
      send(ws, { t: "error", id, reason: "unknown stream" });
      return;
    }
    if (broken.has(thread.id)) {
      send(ws, unreadable(id, thread.id));
      return;
    }
    following.set(`${ws.data.number}:${id}`, { ws, id, threadId: thread.id });
    const events = log(thread.id);
    const head = HEAD + events.length;
    if (sub.offset !== null && sub.handle === HANDLE) {
      const missed = events.slice(sub.offset - HEAD);
      if (missed.length > 0) send(ws, { t: "events", id, events: missed, offset: head });
      send(ws, { t: "live", id, offset: head, handle: HANDLE });
      return;
    }
    send(ws, {
      t: "snapshot",
      id,
      rows: [threadRow(member, thread.id, thread.title)],
      part: 0,
      done: true,
      offset: HEAD,
      at: Date.now(),
      floor: null,
      handle: HANDLE,
    });
    if (events.length > 0) send(ws, { t: "events", id, events, offset: head });
    send(ws, { t: "live", id, offset: head, handle: HANDLE });
  };

  const clusterStatus = () => ({
    clustered: true,
    id: home.environmentId,
    label: home.label,
    mc: home.mc,
    addresses: [],
    members: members.slice(1).map(({ environmentId, label }) => ({
      id: environmentId,
      label,
      addresses: [],
      connected: true,
    })),
  });

  const server = Bun.serve<SocketData>({
    hostname: "127.0.0.1",
    port: 0,
    idleTimeout: 0,
    fetch: (request, bun) => {
      const url = new URL(request.url);
      const parts = url.searchParams.get("frameParts") === "1";
      if (url.pathname === "/ws" && bun.upgrade(request, { data: { number: ++opened, parts } })) {
        return undefined;
      }
      return new Response("not found", { status: 404 });
    },
    websocket: {
      open: (ws) => {
        sockets.add(ws);
        send(ws, { t: "hello", mc: home.mc, protocol: 3, environment: home.environmentId });
        changed();
      },
      close: (ws) => {
        sockets.delete(ws);
        for (const [key, at] of following) if (at.ws === ws) following.delete(key);
        changed();
      },
      pong: (ws) => ws.data.next?.(),
      message: (ws, raw) => {
        const frame = JSON.parse(String(raw)) as Entity & { t: string; id?: number };
        if (frame.t === "ping") {
          pings++;
          if (ignoredPings > 0) ignoredPings--;
          else send(ws, { t: "pong" });
          changed();
        }
        if (frame.t === "unsub") {
          const key = `${ws.data.number}:${frame.id}`;
          const at = following.get(key);
          following.delete(key);
          if (at !== undefined) {
            left.push(at.threadId);
            for (let late = 0; flooded.sent > 0 && late < LATE_PATCHES; late++) {
              flooded.late++;
              const patch = { a: { text: "." } };
              const event = [
                HEAD + log(at.threadId).length + 1 + late,
                "message",
                "flood",
                patch,
                1,
              ];
              send(ws, { t: "events", id: at.id, events: [event], offset: event[0] });
            }
          }
          changed();
        }
        if (frame.t === "rpc") {
          const method = String(frame.method);
          const payload = (frame.payload ?? {}) as Entity;
          const reply = answers.get(method);
          if (method !== "cluster.status") asked.push({ method, payload });
          if (method === "cluster.status") {
            send(ws, { t: "rpc.result", id: frame.id, result: clusterStatus() });
          } else if (payload.type === "message.dispatch" && !holdWrites) {
            const result = takeMessage(payload);
            if (dropOnMessage) {
              dropOnMessage = false;
              ws.close(1012, "MC restarting");
            } else send(ws, { t: "rpc.result", id: frame.id, result });
            changed();
          } else if (reply !== undefined) {
            try {
              const result = reply(payload);
              if (result !== undefined) send(ws, { t: "rpc.result", id: frame.id, result });
            } catch (error) {
              send(ws, { t: "rpc.error", id: frame.id, error: (error as Error).message });
            }
            changed();
          } else if (holdWrites) {
            writes.push(String(frame.method));
            held.push(() => send(ws, { t: "rpc.result", id: frame.id, result: { sequence: 101 } }));
            changed();
          } else {
            send(ws, { t: "rpc.error", id: frame.id, error: "unsupported" });
          }
        }
        if (frame.t !== "sub" || typeof frame.id !== "number") return;
        const id = frame.id;
        const shape = frame.shape as Entity;
        const sub: ClusterSub = {
          socket: ws.data.number,
          shape,
          offset: typeof frame.offset === "number" ? frame.offset : null,
          handle: typeof frame.handle === "string" ? frame.handle : undefined,
          have: frame.have as Entity | undefined,
        };
        subs.push(sub);
        if (shape.type === "config") {
          const member = members.find((entry) => entry.environmentId === shape.environment);
          if (member === undefined) send(ws, { t: "error", id, reason: "unknown environment" });
          else
            sendConfig(ws, id, {
              t: "config",
              id,
              mc: member.mc,
              config: config(member.environmentId, member.label, options.settings ?? {}),
            });
        } else if (shape.type === "shell") {
          const answer = () => answerShell(ws, id, sub);
          if (holdShell) held.push(answer);
          else answer();
        } else if (shape.type === "vcs") {
          send(ws, { t: "vcs", id, event: CLEAN_CHECKOUT });
        } else if (shape.type === "stream") {
          const answer = () => answerStream(ws, id, sub);
          if (heldThreads.has(String(shape.stream))) held.push(answer);
          else answer();
        }
        changed();
      },
    },
  });

  return {
    origin: `http://127.0.0.1:${server.port}`,
    members,
    subs,
    sockets: () => opened,
    minted: () => minted,
    open: () => sockets.size,
    pings: () => pings,
    mintSocketUrl: async () => {
      minted++;
      changed();
      if (heldUrls !== null) await new Promise<void>((resolve) => heldUrls!.push(resolve));
      return `ws://127.0.0.1:${server.port}/ws?wsTicket=fake-${minted}`;
    },
    holdShell: () => {
      holdShell = true;
    },
    holdThread: (threadId) => {
      heldThreads.add(threadId);
    },
    configs,
    writes,
    asked,
    flooded,
    left,
    taken: () => [...outcomes.keys()],
    append: (threadId, text) => {
      const id = `said-${log(threadId).length + 1}`;
      append(threadId, id, { s: messageRow(threadId, id, "assistant", text) });
    },
    answer: (method, reply) => {
      answers.set(method, reply);
    },
    dropOnMessage: () => {
      dropOnMessage = true;
    },
    ignorePings: (count) => {
      ignoredPings = count;
    },
    holdSocketUrls: () => {
      heldUrls ??= [];
    },
    releaseSocketUrls: () => {
      const waiting = heldUrls ?? [];
      heldUrls = null;
      for (const go of waiting) go();
    },
    breakThread: (threadId, on) => {
      if (!on) broken.delete(threadId);
      else broken.add(threadId);
      if (!on) return;
      for (const [key, at] of following) {
        if (at.threadId !== threadId) continue;
        following.delete(key);
        send(at.ws, unreadable(at.id, threadId));
      }
    },
    floodThread: (threadId) => {
      append(threadId, "flood", { s: messageRow(threadId, "flood", "assistant", "") });
      const write = () => {
        if (![...following.values()].some((at) => at.threadId === threadId)) return;
        append(threadId, "flood", { a: { text: "." } });
        flooded.sent++;
        changed();
        setImmediate(write);
      };
      write();
    },
    holdWrites: () => {
      holdWrites = true;
    },
    release: () => {
      holdWrites = false;
      holdShell = false;
      heldThreads.clear();
      for (const answer of held.splice(0)) answer();
    },
    drop: () => {
      for (const ws of sockets) ws.close(1012, "MC restarting");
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
