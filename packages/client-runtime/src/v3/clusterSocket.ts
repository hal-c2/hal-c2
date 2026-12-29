// @effect-diagnostics globalTimers:off globalRandom:off - This transport runs without an Effect runtime.
/* oxlint-disable unicorn/prefer-add-event-listener -- The socket owns its handlers. */

/**
 * One WebSocket to a protocol-3 MC, shared by every environment of its cluster.
 *
 * Subscriptions are multiplexed by id. On reconnect every stream subscription is
 * sent again with the last offset it saw, so the MC replays only what was
 * missed; a shell subscribed with `subscribeShell` says which rows it holds
 * (`have`), so the MC sends only the rows changed since. A `resync` from
 * the MC (this client fell too far behind) is handled the same way. A stream the MC
 * refused with `error` because its MC is out of the cluster is asked again, from
 * its offset, once the MC says on the shell that that MC is back (`shell.mc`).
 */

import { retryDelayMs } from "../connection/backoff.ts";

/** The protocol this client speaks; the MC's `HalC2.Web.Protocol.version()` and Qt's `McClient::kProtocol`. */
export const CLUSTER_SOCKET_PROTOCOL = 3;

/**
 * The socket URL naming the protocol this client speaks: an MC refuses an upgrade
 * that names none, or another, with the side to update. It also says that this client
 * takes a large message in parts, so one crossing a slow link holds nothing else up.
 */
export function withProtocol(socketUrl: string): string {
  const url = new URL(socketUrl);
  url.searchParams.set("protocol", String(CLUSTER_SOCKET_PROTOCOL));
  url.searchParams.set("frameParts", "1");
  return url.toString();
}

export type ShellShape = { readonly type: "shell" };
export type StreamShape = {
  readonly type: "stream";
  readonly mc: string;
  readonly stream: string;
};
// `usageLimitsCommand`: the client answers `/usage-limits` itself, so providers with
// limits offer it.
export type ConfigShape = (
  | { readonly type: "config"; readonly mc: string }
  | { readonly type: "config"; readonly environment: string }
) & { readonly usageLimitsCommand?: true };
export type TerminalShape = {
  readonly type: "terminal";
  readonly mc: string;
  readonly input: Readonly<Record<string, unknown>>;
};
export type TerminalsShape = { readonly type: "terminals"; readonly mc: string };
export type VcsShape = { readonly type: "vcs"; readonly mc: string; readonly cwd: string };
export type ProviderAuthShape = {
  readonly type: "providerAuth";
  readonly mc: string;
  readonly instanceId: string;
};
export type ProviderInstallShape = {
  readonly type: "providerInstall";
  readonly mc: string;
  readonly instanceId: string;
};
export type WorktreeSetupShape = {
  readonly type: "worktreeSetup";
  readonly mc: string;
  readonly threadId: string;
};
export type ScheduledTasksShape = { readonly type: "scheduledTasks"; readonly mc: string };
/** Pairing links and clients of the MC the socket is connected to. */
export type AuthAccessShape = { readonly type: "authAccess" };
export type ProjectClonesShape = { readonly type: "projectClones"; readonly mc: string };
/** The OpenShell operation Settings runs (`HalC2.OpenShell.Operations`), at once and on every step. */
export type OpenShellShape = { readonly type: "openShell"; readonly mc: string };
/** An MC's store size and the space it could reclaim, again whenever it changes. */
export type StoreSpaceShape = { readonly type: "storeSpace"; readonly mc: string };
/** An MC's plugins (`PluginEntry[]`), whole at once and on every change. */
export type PluginsShape = { readonly type: "plugins"; readonly mc: string };
/** What a plugin last published on a topic (null before it has), then each new value. */
export type PluginTopicShape = {
  readonly type: "plugin";
  readonly mc: string;
  readonly id: string;
  readonly topic: string;
};
export type PreviewShape = { readonly type: "preview"; readonly mc: string };
export type ResourceTelemetryShape = { readonly type: "resourceTelemetry"; readonly mc: string };
export type LocalServersShape = { readonly type: "localServers"; readonly mc: string };
/** An MC's simulators, emulators and open device sessions, whole on every change. */
export type DevicesShape = { readonly type: "devices"; readonly mc: string };
/** An MC's Slack connection (`SlackStatus`), at once and on every change. */
export type SlackShape = { readonly type: "slack"; readonly mc: string };
/** An MC's AWS connections (`AwsStatus`), at once and on every change. */
export type AwsShape = { readonly type: "aws"; readonly mc: string };
/** Who else is on an open page of a Space: being subscribed is being on the page. */
export type SpacePresenceShape = {
  readonly type: "spacePresence";
  readonly mc: string;
  readonly spaceId: string;
  readonly pageId: string;
};
/** This client as an MC's browser automation host; the MC ends it when it drops the host. */
export type PreviewAutomationShape = {
  readonly type: "previewAutomation";
  readonly mc: string;
  readonly host: Readonly<Record<string, unknown>>;
};
export type PullRequestRefreshesShape = {
  readonly type: "pullRequestRefreshes";
  readonly mc: string;
};
export type GitActionShape = {
  readonly type: "gitAction";
  readonly mc: string;
  readonly input: Readonly<Record<string, unknown>>;
};
/** Moves the MC to another version (`HalC2.Upgrade`), streaming progress, then ends. */
export type ServerUpdateShape = {
  readonly type: "serverUpdate";
  readonly mc: string;
  readonly input: Readonly<Record<string, unknown>>;
};
export type Shape =
  | ShellShape
  | StreamShape
  | ConfigShape
  | TerminalShape
  | TerminalsShape
  | VcsShape
  | ScheduledTasksShape
  | AuthAccessShape
  | ProjectClonesShape
  | OpenShellShape
  | StoreSpaceShape
  | PluginsShape
  | PluginTopicShape
  | PreviewShape
  | ResourceTelemetryShape
  | LocalServersShape
  | DevicesShape
  | SlackShape
  | AwsShape
  | SpacePresenceShape
  | PreviewAutomationShape
  | PullRequestRefreshesShape
  | GitActionShape
  | ServerUpdateShape
  | ProviderAuthShape
  | ProviderInstallShape
  | WorktreeSetupShape;

/** A failed RPC or subscription; `detail` is the contract error as `{_tag, ...fields}`. */
export class ClusterRpcError extends Error {
  readonly detail: unknown;
  constructor(message: string, detail: unknown, options?: ErrorOptions) {
    super(message, options);
    this.detail = detail;
  }
}

/** The socket was not connected, or dropped before the MC answered. */
export class ClusterDisconnectedError extends Error {
  /** The call had gone out, so the MC may have run it, or be running it still. */
  readonly sent: boolean;
  constructor(message: string, sent = false) {
    super(message);
    this.sent = sent;
  }
}

/** A server frame addressed to one subscription (`id` already stripped of meaning). */
export type ShapeFrame = Record<string, unknown> & { readonly t: string };

export interface ClusterSocketStatus {
  readonly connected: boolean;
  readonly mc: string | null;
  /** The socket was given up because the MC left its pings unanswered. */
  readonly silent?: boolean;
}

/**
 * How the MC says a window starts inside a run (`HalC2.Streams.View`): the rows of `run`
 * created `from` that event on are held, with the few older ones to `keep`; `items` of
 * its turn items are not. A client names it again to resume, and reads only `run` and
 * `items` of it.
 */
export interface WindowCut {
  readonly run: string;
  readonly from: number;
  readonly keep: ReadonlyArray<string>;
  readonly items: number;
}

interface Subscription {
  readonly shape: Shape;
  readonly onFrame: (frame: ShapeFrame) => void;
  offset: number | null;
  /**
   * A thread stream held as its newest runs: the turn items the first sub asks for,
   * `floor` the first run it holds (null: all of the thread; undefined: not told
   * yet) and `handle` the log its offset came from. A reconnect keeps the window it
   * has, the turns the user paged in included.
   */
  readonly windowItems?: number;
  floor?: number | null;
  /** The run at `floor`, when it is held in part. */
  cut?: WindowCut | undefined;
  handle?: string;
  /** Items of a `more` the MC has not finished answering; asked again after a resubscription. */
  pendingMore?: number;
  /** A terminal whose client acknowledges what it has handled; every sub says so. */
  readonly acks?: true;
  /** The MC refused the stream (its MC left the cluster) and forgot it. */
  refused?: boolean;
  /** The shell's rows as the client holds them, read on every sub: the MC sends only what came after. */
  readonly have?: () => Readonly<Record<string, readonly [string, number]>>;
  /** The shell: an MC's rows sent whole hold only this many settled threads of each project. */
  readonly settledLimit?: number;
}

/** Where a windowed thread stream is: what a subscription on another socket resumes from. */
export interface StreamResumePoint {
  readonly offset: number;
  readonly floor: number | null | undefined;
  readonly cut?: WindowCut | undefined;
  readonly handle: string | undefined;
}

/** A thread stream that holds its newest turns; `more` adds the ones before. */
export interface WindowedSubscription {
  readonly unsubscribe: () => void;
  /** Asks for about `items` more turn items; false when the socket is not connected. */
  readonly more: (items: number) => boolean;
  /** Where the stream is now; null before it has an offset. */
  readonly resumePoint: () => StreamResumePoint | null;
}

/** A terminal that acknowledges; `ack` says everything up to `sequence` was handled. */
export interface AcknowledgedSubscription {
  readonly unsubscribe: () => void;
  /** Dropped when the socket is not connected: the next sub starts over from a snapshot. */
  readonly ack: (sequence: number) => void;
}

type SocketLike = Pick<WebSocket, "send" | "close" | "readyState"> & {
  onopen: ((event: Event) => void) | null;
  onmessage: ((event: MessageEvent) => void) | null;
  onclose: ((event: CloseEvent) => void) | null;
  onerror: ((event: Event) => void) | null;
};

export interface ClusterSocketOptions {
  /** `ws(s)://host/ws?token=...` of any MC in the cluster. */
  readonly url: string;
  readonly createSocket?: (url: string) => SocketLike;
  readonly onStatus?: (status: ClusterSocketStatus) => void;
  /** The first wait before reconnecting (500 ms); later ones back off (`retryDelayMs`). */
  readonly firstRetryMs?: number;
  /**
   * Reconnect after a drop (default). Off when the URL carries a single-use ticket:
   * the owner then reconnects with a fresh URL instead.
   */
  readonly reconnect?: boolean;
  readonly pingIntervalMs?: number;
  /** Pings in a row the MC may leave unanswered before the socket is given up. */
  readonly silentPings?: number;
}

const OPEN = 1;

/** How often a socket pings its MC. */
export const PING_INTERVAL_MS = 25_000;

/**
 * Pings in a row an MC may leave unanswered. It answers them beside slow work, and anything
 * it sends counts, so a slow MC is waited for; one that sends nothing this long is gone.
 */
export const SILENT_PINGS = 2;

export class ClusterSocket {
  private socket: SocketLike | null = null;
  private readonly subscriptions = new Map<number, Subscription>();
  private readonly calls = new Map<
    number,
    { readonly resolve: (value: unknown) => void; readonly reject: (error: Error) => void }
  >();
  // The texts so far of each message arriving in parts, by the id it is for.
  private readonly parts = new Map<number, string[]>();
  private nextId = 1;
  private attempt = 0;
  private mc: string | null = null;
  private retryTimer: ReturnType<typeof setTimeout> | null = null;
  private pingTimer: ReturnType<typeof setInterval> | null = null;
  // Pings sent since the MC was last heard.
  private unanswered = 0;
  private closed = false;
  // Subscriptions go out only after the MC's hello; until then they are queued.
  private ready = false;
  private readonly options: ClusterSocketOptions;

  constructor(options: ClusterSocketOptions) {
    this.options = options;
    this.connect();
  }

  /**
   * Runs an RPC on the MC that serves `environment`. Rejects with a
   * `ClusterRpcError` from the MC, or when the socket is not connected or drops
   * before the reply.
   */
  call(environment: string, method: string, payload: unknown): Promise<unknown> {
    // A socket that is closing sends nothing more, though its close event is still to come.
    if (!this.ready || this.socket?.readyState !== OPEN) {
      return Promise.reject(new ClusterDisconnectedError("not connected"));
    }
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      this.calls.set(id, { resolve, reject });
      this.send({ t: "rpc", id, environment, method, payload });
    });
  }

  /**
   * Whether something asked over this socket is still running: a call that was not answered,
   * or a git action or an update of the MC, whose outcome only this socket hears.
   */
  busy(): boolean {
    return (
      this.calls.size > 0 ||
      [...this.subscriptions.values()].some(
        ({ shape }) => shape.type === "gitAction" || shape.type === "serverUpdate",
      )
    );
  }

  /** The MC this socket is connected to, once it said hello. */
  connectedMc(): string | null {
    return this.mc;
  }

  /** Subscribes to a shape; returns the unsubscribe function. */
  subscribe(
    shape: Shape,
    onFrame: (frame: ShapeFrame) => void,
    offset: number | null = null,
  ): () => void {
    return this.add({ shape, onFrame, offset }).unsubscribe;
  }

  /**
   * Subscribes to the cluster shell, saying on every sub (each socket's first, and a
   * resubscription) which rows the client holds, so the MC answers with what it lacks.
   * With a `settledLimit`, rows sent whole leave out each project's older settled threads.
   */
  subscribeShell(
    onFrame: (frame: ShapeFrame) => void,
    have: () => Readonly<Record<string, readonly [string, number]>>,
    settledLimit?: number,
  ): () => void {
    return this.add({
      shape: { type: "shell" },
      onFrame,
      offset: null,
      have,
      ...(settledLimit === undefined ? {} : { settledLimit }),
    }).unsubscribe;
  }

  /**
   * Subscribes to a thread stream as its newest `items` turn items (`page` frames
   * answer `more`). The folded thread can be shorter than the thread; `snapshot`
   * and `page` frames say where it starts, which can be inside a run (`cut`). `floor`
   * opens the window a client already held (a replaced session's) at that run instead,
   * whole (null: all of the thread); `resume` carries on from where another socket's
   * subscription was.
   */
  subscribeWindow(
    shape: StreamShape,
    items: number,
    onFrame: (frame: ShapeFrame) => void,
    floor?: number | null,
    resume?: StreamResumePoint,
  ): WindowedSubscription {
    const window = resume?.floor ?? floor;
    return this.add({
      shape,
      onFrame,
      offset: resume?.offset ?? null,
      windowItems: items,
      ...(window === undefined ? {} : { floor: window, cut: resume?.cut }),
      ...(resume?.handle === undefined ? {} : { handle: resume.handle }),
    });
  }

  /**
   * Subscribes to a terminal whose output the MC holds back once too much of it waits
   * unacknowledged (`HalC2.Terminal.OutputWindow`); a reconnect starts over the same way.
   */
  subscribeAcknowledged(
    shape: TerminalShape,
    onFrame: (frame: ShapeFrame) => void,
  ): AcknowledgedSubscription {
    return this.add({ shape, onFrame, offset: null, acks: true });
  }

  private add(subscription: Subscription): WindowedSubscription & AcknowledgedSubscription {
    const id = this.nextId++;
    this.subscriptions.set(id, subscription);
    this.sendSub(id);
    return {
      unsubscribe: () => {
        this.parts.delete(id);
        if (this.subscriptions.delete(id)) this.send({ t: "unsub", id });
      },
      more: (items) => {
        const subscription = this.subscriptions.get(id);
        if (!this.ready || subscription === undefined) return false;
        subscription.pendingMore = items;
        this.send({ t: "more", id, items });
        return true;
      },
      ack: (sequence) => {
        if (this.ready && this.subscriptions.has(id)) this.send({ t: "ack", id, sequence });
      },
      resumePoint: () =>
        subscription.offset === null
          ? null
          : {
              offset: subscription.offset,
              floor: subscription.floor,
              cut: subscription.cut,
              handle: subscription.handle,
            },
    };
  }

  close(): void {
    this.closed = true;
    if (this.retryTimer !== null) clearTimeout(this.retryTimer);
    this.stopPing();
    this.socket?.close();
    this.socket = null;
  }

  private connect(): void {
    const create = this.options.createSocket ?? ((url: string) => new WebSocket(url) as SocketLike);
    const socket = create(withProtocol(this.options.url));
    this.socket = socket;
    this.parts.clear();
    socket.onmessage = (event) => {
      this.unanswered = 0;
      const message = this.whole(String(event.data));
      if (message !== null) this.onMessage(message);
    };
    socket.onclose = () => this.onClose(socket);
    socket.onerror = () => socket.close();
  }

  /**
   * The message `data` is, or completes; null while more of its parts are to come. A part
   * is a line of JSON, then a piece of the message's text (`HalC2.Web.Protocol`); no
   * other message holds a newline.
   */
  private whole(data: string): string | null {
    const line = data.indexOf("\n");
    if (line === -1) return data;
    const { id, part, done } = JSON.parse(data.slice(0, line)) as {
      readonly id: number;
      readonly part: number;
      readonly done: boolean;
    };
    // Still on its way when this client stopped asking for it.
    if (!this.subscriptions.has(id) && !this.calls.has(id)) return null;
    const texts = part === 0 ? [] : this.parts.get(id);
    if (texts === undefined) return null;
    texts.push(data.slice(line + 1));
    if (!done) {
      this.parts.set(id, texts);
      return null;
    }
    this.parts.delete(id);
    return texts.join("");
  }

  private onMessage(data: string): void {
    const frame = JSON.parse(data) as ShapeFrame;
    if (frame.t === "hello") {
      this.ready = true;
      this.attempt = 0;
      this.mc = typeof frame.mc === "string" ? frame.mc : null;
      this.startPing();
      for (const id of this.subscriptions.keys()) this.sendSub(id);
      this.options.onStatus?.({ connected: true, mc: this.mc });
      return;
    }
    if (frame.t === "pong") return;
    if (frame.t === "shell.mc" && frame.online === true) this.resubscribeRefused(frame.mc);
    const id = typeof frame.id === "number" ? frame.id : null;
    if ((frame.t === "rpc.result" || frame.t === "rpc.error") && id !== null) {
      const call = this.calls.get(id);
      this.calls.delete(id);
      if (frame.t === "rpc.result") call?.resolve(frame.result);
      else call?.reject(new ClusterRpcError(String(frame.error), frame.detail));
      return;
    }
    const subscription = id === null ? undefined : this.subscriptions.get(id);
    if (subscription === undefined || id === null) return;
    if (frame.t === "resync") {
      subscription.offset = typeof frame.offset === "number" ? frame.offset : null;
      this.sendSub(id);
      return;
    }
    // The MC ended the shape and already forgot it.
    if (frame.t === "end") this.subscriptions.delete(id);
    // The MC forgot a stream it refused; it is asked again when its MC is back.
    if (frame.t === "error" && subscription.shape.type === "stream") subscription.refused = true;
    if ((frame.t === "events" || frame.t === "live") && typeof frame.offset === "number") {
      subscription.offset = frame.offset;
    }
    if (subscription.windowItems !== undefined) this.followWindow(subscription, frame);
    subscription.onFrame(frame);
  }

  // What a reconnect needs to keep a window: where it starts and the log it is of. A
  // page is the stream as of its offset, whose events came before it.
  private followWindow(subscription: Subscription, frame: ShapeFrame): void {
    if (typeof frame.handle === "string") subscription.handle = frame.handle;
    const floor = frame.floor;
    const holdsFloor = frame.t === "snapshot" || (frame.t === "page" && frame.done === true);
    if (holdsFloor && (typeof floor === "number" || floor === null)) {
      subscription.floor = floor;
      subscription.cut = frame.cut as WindowCut | undefined;
    }
    if (frame.t === "page" && frame.done === true) delete subscription.pendingMore;
    if (frame.t === "page" && frame.done === true && typeof frame.offset === "number") {
      subscription.offset = Math.max(subscription.offset ?? 0, frame.offset);
    }
  }

  private onClose(socket: SocketLike, silent = false): void {
    if (socket !== this.socket) return;
    this.socket = null;
    this.ready = false;
    for (const call of this.calls.values()) {
      call.reject(new ClusterDisconnectedError("disconnected", true));
    }
    this.calls.clear();
    this.stopPing();
    this.options.onStatus?.({ connected: false, mc: this.mc, ...(silent ? { silent } : {}) });
    if (this.closed || this.options.reconnect === false) return;
    const delay = retryDelayMs(this.options.firstRetryMs ?? 500, this.attempt++, Math.random());
    this.retryTimer = setTimeout(() => {
      this.retryTimer = null;
      this.connect();
    }, delay);
  }

  private resubscribeRefused(mc: unknown): void {
    for (const [id, subscription] of this.subscriptions) {
      if (subscription.refused !== true || subscription.shape.type !== "stream") continue;
      if (subscription.shape.mc === mc) this.sendSub(id);
    }
  }

  private sendSub(id: number): void {
    const subscription = this.subscriptions.get(id);
    if (subscription === undefined || !this.ready) return;
    delete subscription.refused;
    const offset = subscription.shape.type === "stream" ? subscription.offset : null;
    if (subscription.windowItems === undefined) {
      this.send({
        t: "sub",
        id,
        shape: subscription.shape,
        offset,
        ...(subscription.acks ? { acks: true } : {}),
        ...(subscription.have ? { have: subscription.have() } : {}),
        ...(subscription.settledLimit === undefined
          ? {}
          : { settledLimit: subscription.settledLimit }),
      });
      return;
    }
    this.send({
      t: "sub",
      id,
      shape: subscription.shape,
      offset,
      window: {
        ...(subscription.floor === undefined
          ? { items: subscription.windowItems }
          : { floor: subscription.floor, cut: subscription.cut }),
        // An MC that does not know it answers with whole runs.
        partial: true,
      },
      // A cut counts events of one log, so it is never named without that log.
      ...((offset !== null || subscription.cut !== undefined) && subscription.handle !== undefined
        ? { handle: subscription.handle }
        : {}),
    });
    // The MC drops a page owed to the subscription this one replaces.
    if (subscription.pendingMore !== undefined) {
      this.send({ t: "more", id, items: subscription.pendingMore });
    }
  }

  private send(message: unknown): void {
    if (this.socket?.readyState === OPEN) this.socket.send(JSON.stringify(message));
  }

  private startPing(): void {
    this.stopPing();
    this.unanswered = 0;
    this.pingTimer = setInterval(() => {
      const { socket } = this;
      if (socket !== null && this.unanswered >= (this.options.silentPings ?? SILENT_PINGS)) {
        // Its own close event can take as long again, or never come.
        this.onClose(socket, true);
        socket.close();
        return;
      }
      this.unanswered++;
      this.send({ t: "ping" });
    }, this.options.pingIntervalMs ?? PING_INTERVAL_MS);
  }

  private stopPing(): void {
    if (this.pingTimer !== null) clearInterval(this.pingTimer);
    this.pingTimer = null;
  }
}
