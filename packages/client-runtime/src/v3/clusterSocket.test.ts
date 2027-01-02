import { afterEach, describe, expect, it, vi } from "bun:test";

import {
  ClusterDisconnectedError,
  ClusterSocket,
  type ClusterSocketStatus,
  type ShapeFrame,
  withProtocol,
} from "./clusterSocket.ts";

class FakeSocket {
  readyState: WebSocket["readyState"] = 0;
  sent: Array<Record<string, unknown>> = [];
  onopen: ((event: Event) => void) | null = null;
  onmessage: ((event: MessageEvent) => void) | null = null;
  onclose: ((event: CloseEvent) => void) | null = null;
  onerror: ((event: Event) => void) | null = null;

  send(data: string) {
    this.sent.push(JSON.parse(data));
  }
  close() {
    this.readyState = 3;
    this.onclose?.({} as CloseEvent);
  }
  serve(frame: Record<string, unknown>) {
    this.readyState = 1;
    this.onmessage?.({ data: JSON.stringify(frame) } as MessageEvent);
  }
  /** Part `part` of a message for `id`, as `HalC2.Web.Protocol.part` writes it. */
  servePart(id: number, part: number, done: boolean, text: string) {
    const line = `{"t":"part","id":${id},"part":${part},"done":${done}}`;
    this.onmessage?.({ data: `${line}\n${text}` } as MessageEvent);
  }
}

function setup(onStatus?: (status: ClusterSocketStatus) => void) {
  const sockets: FakeSocket[] = [];
  const socket = new ClusterSocket({
    url: "ws://mc/ws",
    createSocket: () => {
      const fake = new FakeSocket();
      sockets.push(fake);
      return fake;
    },
    firstRetryMs: 10,
    pingIntervalMs: 60_000,
    ...(onStatus ? { onStatus } : {}),
  });
  return { socket, sockets };
}

afterEach(() => {
  vi.useRealTimers();
});

describe("withProtocol", () => {
  it("names protocol 3 and keeps the credential", () => {
    const url = new URL(withProtocol("ws://mc:5733/ws?wsTicket=abc"));
    expect(url.searchParams.get("protocol")).toBe("3");
    expect(url.searchParams.get("wsTicket")).toBe("abc");
    expect(url.searchParams.get("frameParts")).toBe("1");
  });
});

describe("ClusterSocket", () => {
  it("subscribes after hello and routes frames by subscription", () => {
    const { socket, sockets } = setup();
    const frames: ShapeFrame[] = [];
    socket.subscribe({ type: "shell" }, (frame) => frames.push(frame));
    const [first] = sockets;
    first!.serve({ t: "hello", mc: "hal_c2@a", protocol: 3 });
    expect(first!.sent).toEqual([{ t: "sub", id: 1, shape: { type: "shell" }, offset: null }]);

    first!.serve({ t: "shell", id: 1, rows: [] });
    first!.serve({ t: "shell", id: 99, rows: [] });
    expect(frames).toEqual([{ t: "shell", id: 1, rows: [] }]);
    socket.close();
  });

  it("says of each call it could not finish whether the MC may have had it", async () => {
    const { socket, sockets } = setup();
    const [first] = sockets;
    first!.serve({ t: "hello", mc: "hal_c2@a", protocol: 3 });
    const outcome = (call: Promise<unknown>) =>
      call.then(
        () => null,
        (error: unknown) => error,
      );
    const out = outcome(socket.call("env", "server.updateServer", {}));
    // The MC is closing the connection, and its close event is still to come.
    first!.readyState = 2;
    const kept = outcome(socket.call("env", "server.updateServer", {}));
    first!.close();

    expect(first!.sent.filter((frame) => frame.t === "rpc")).toHaveLength(1);
    expect(await out).toEqual(new ClusterDisconnectedError("disconnected", true));
    expect(await out).toHaveProperty("sent", true);
    expect(await kept).toBeInstanceOf(ClusterDisconnectedError);
    expect(await kept).toHaveProperty("sent", false);
    socket.close();
  });

  it("is busy while a call or a git action runs, and not for what it only follows", async () => {
    const { socket, sockets } = setup();
    const [first] = sockets;
    first!.serve({ t: "hello", mc: "hal_c2@a", protocol: 3 });
    socket.subscribe({ type: "shell" }, () => {});
    expect(socket.busy()).toBe(false);
    const call = socket.call("env", "vcs.pull", {});
    expect(socket.busy()).toBe(true);
    first!.serve({ t: "rpc.result", id: first!.sent.at(-1)!.id, result: null });
    await call;
    expect(socket.busy()).toBe(false);
    socket.subscribe({ type: "gitAction", mc: "hal_c2@a", input: {} }, () => {});
    expect(socket.busy()).toBe(true);
    first!.serve({ t: "end", id: first!.sent.at(-1)!.id });
    expect(socket.busy()).toBe(false);
    socket.close();
  });

  it("puts a message sent in parts together, and reads what passes it meanwhile", async () => {
    const { socket, sockets } = setup();
    const frames: ShapeFrame[] = [];
    socket.subscribe({ type: "shell" }, (frame) => frames.push(frame));
    const [first] = sockets;
    first!.serve({ t: "hello", mc: "hal_c2@a", protocol: 3 });
    const answer = socket.call("env", "server.read", {});

    first!.servePart(1, 0, false, '{"t":"shell","id":1,"rows":["þ');
    first!.serve({ t: "rpc.result", id: 2, result: "passed it" });
    expect(await answer).toBe("passed it");
    expect(frames).toEqual([]);
    first!.servePart(1, 1, false, 'æ"');
    first!.servePart(1, 2, true, "]}");
    expect(frames).toEqual([{ t: "shell", id: 1, rows: ["þæ"] }]);
    socket.close();
  });

  it("part 0 starts a message over, and an unsubscribed id's parts are dropped", () => {
    const { socket, sockets } = setup();
    const frames: ShapeFrame[] = [];
    const unsubscribe = socket.subscribe({ type: "shell" }, (frame) => frames.push(frame));
    const [first] = sockets;
    first!.serve({ t: "hello", mc: "hal_c2@a", protocol: 3 });

    first!.servePart(1, 0, false, '{"t":"shell","id":1,"rows":["old');
    first!.servePart(1, 0, false, '{"t":"shell","id":1,');
    first!.servePart(1, 1, true, '"rows":[]}');
    expect(frames).toEqual([{ t: "shell", id: 1, rows: [] }]);

    first!.servePart(1, 0, false, '{"t":"shell","id":1,');
    unsubscribe();
    first!.servePart(1, 1, true, '"rows":[]}');
    expect(frames).toHaveLength(1);
    socket.close();
  });

  it("the parts a dropped socket left behind do not reach the next one's messages", () => {
    vi.useFakeTimers();
    const { socket, sockets } = setup();
    const frames: ShapeFrame[] = [];
    socket.subscribe({ type: "shell" }, (frame) => frames.push(frame));
    sockets[0]!.serve({ t: "hello", mc: "hal_c2@a" });
    sockets[0]!.servePart(1, 0, false, '{"t":"shell","id":1,');
    sockets[0]!.close();
    vi.advanceTimersByTime(10);
    sockets[1]!.serve({ t: "hello", mc: "hal_c2@a" });
    sockets[1]!.servePart(1, 1, true, '"rows":[]}');
    expect(frames).toEqual([]);
    socket.close();
  });

  it("gives up a socket whose MC answers nothing, and keeps one it hears from", () => {
    vi.useFakeTimers();
    const statuses: ClusterSocketStatus[] = [];
    const { socket, sockets } = setup((status) => statuses.push(status));
    const [first] = sockets;
    first!.serve({ t: "hello", mc: "hal_c2@a", protocol: 3 });
    // Busy, not gone: any frame counts, and one ping missed is made up for by the next.
    for (let round = 0; round < 5; round++) {
      vi.advanceTimersByTime(2 * 60_000);
      first!.serve({ t: "pong" });
    }
    expect(statuses).toEqual([{ connected: true, mc: "hal_c2@a" }]);

    vi.advanceTimersByTime(3 * 60_000);
    expect(statuses.at(-1)).toEqual({ connected: false, mc: "hal_c2@a", silent: true });
    // Said once, though the socket's own close event follows.
    expect(statuses).toHaveLength(2);
    vi.advanceTimersByTime(10);
    expect(sockets).toHaveLength(2);
    socket.close();
  });

  it("a shell sub says the rows the client holds as they are when it is sent", () => {
    vi.useFakeTimers();
    const { socket, sockets } = setup();
    let have: Record<string, readonly [string, number]> = {};
    socket.subscribeShell(
      () => {},
      () => have,
    );
    sockets[0]!.serve({ t: "hello", mc: "hal_c2@a" });
    expect(sockets[0]!.sent).toEqual([
      { t: "sub", id: 1, shape: { type: "shell" }, offset: null, have: {} },
    ]);

    have = { "hal_c2@a": ["e1", 7] };
    sockets[0]!.close();
    vi.advanceTimersByTime(10);
    sockets[1]!.serve({ t: "hello", mc: "hal_c2@a" });
    expect(sockets[1]!.sent).toEqual([
      { t: "sub", id: 1, shape: { type: "shell" }, offset: null, have: { "hal_c2@a": ["e1", 7] } },
    ]);
    socket.close();
  });

  it("a shell sub names its settled limit on every socket", () => {
    vi.useFakeTimers();
    const { socket, sockets } = setup();
    socket.subscribeShell(
      () => {},
      () => ({}),
      25,
    );
    sockets[0]!.serve({ t: "hello", mc: "hal_c2@a" });
    sockets[0]!.close();
    vi.advanceTimersByTime(10);
    sockets[1]!.serve({ t: "hello", mc: "hal_c2@a" });
    const sub = {
      t: "sub",
      id: 1,
      shape: { type: "shell" },
      offset: null,
      have: {},
      settledLimit: 25,
    };
    expect(sockets.map(({ sent }) => sent)).toEqual([[sub], [sub]]);
    socket.close();
  });

  it("reconnects and resumes each stream from the last offset it saw", () => {
    vi.useFakeTimers();
    const { socket, sockets } = setup();
    const shape = { type: "stream", mc: "hal_c2@b", stream: "thread-1" } as const;
    socket.subscribe(shape, () => {});
    sockets[0]!.serve({ t: "hello", mc: "hal_c2@a" });
    sockets[0]!.serve({ t: "live", id: 1, offset: 40 });
    sockets[0]!.serve({ t: "events", id: 1, offset: 42, events: [] });

    sockets[0]!.close();
    vi.advanceTimersByTime(10);
    sockets[1]!.serve({ t: "hello", mc: "hal_c2@a" });
    expect(sockets[1]!.sent).toEqual([{ t: "sub", id: 1, shape, offset: 42 }]);
    socket.close();
  });

  it("a resync resubscribes from the offset the MC names", () => {
    const { socket, sockets } = setup();
    const frames: ShapeFrame[] = [];
    socket.subscribe({ type: "stream", mc: "hal_c2@b", stream: "thread-1" }, (frame) =>
      frames.push(frame),
    );
    sockets[0]!.serve({ t: "hello", mc: "hal_c2@a" });
    sockets[0]!.serve({ t: "resync", id: 1, offset: 7 });
    expect(sockets[0]!.sent.at(-1)).toMatchObject({ t: "sub", id: 1, offset: 7 });
    expect(frames).toEqual([]);
    socket.close();
  });

  describe("an acknowledged terminal", () => {
    const shape = { type: "terminal", mc: "hal_c2@b", input: { threadId: "t" } } as const;

    it("says so on every sub, a reconnect's too, and acks on its id", () => {
      vi.useFakeTimers();
      const { socket, sockets } = setup();
      const subscription = socket.subscribeAcknowledged(shape, () => {});
      sockets[0]!.serve({ t: "hello", mc: "hal_c2@a" });
      expect(sockets[0]!.sent).toEqual([{ t: "sub", id: 1, shape, offset: null, acks: true }]);
      subscription.ack(7);
      expect(sockets[0]!.sent.at(-1)).toEqual({ t: "ack", id: 1, sequence: 7 });

      sockets[0]!.close();
      vi.advanceTimersByTime(10);
      sockets[1]!.serve({ t: "hello", mc: "hal_c2@a" });
      expect(sockets[1]!.sent).toEqual([{ t: "sub", id: 1, shape, offset: null, acks: true }]);
      socket.close();
    });

    it("drops an ack it cannot deliver", () => {
      const { socket, sockets } = setup();
      const subscription = socket.subscribeAcknowledged(shape, () => {});
      // Before the MC's hello the sub has not gone out, so there is nothing to acknowledge.
      subscription.ack(1);
      expect(sockets[0]!.sent).toEqual([]);

      sockets[0]!.serve({ t: "hello", mc: "hal_c2@a" });
      subscription.unsubscribe();
      subscription.ack(2);
      expect(sockets[0]!.sent.at(-1)).toEqual({ t: "unsub", id: 1 });
      socket.close();
    });
  });

  it("a subscription that does not acknowledge never says it does", () => {
    const { socket, sockets } = setup();
    const shape = { type: "terminal", mc: "hal_c2@b", input: { threadId: "t" } } as const;
    socket.subscribe(shape, () => {});
    sockets[0]!.serve({ t: "hello", mc: "hal_c2@a" });
    expect(sockets[0]!.sent).toEqual([{ t: "sub", id: 1, shape, offset: null }]);
    socket.close();
  });

  describe("a windowed subscription", () => {
    const shape = { type: "stream", mc: "hal_c2@b", stream: "thread-1" } as const;

    it("asks for its first window, then grows it on request", () => {
      const { socket, sockets } = setup();
      const subscription = socket.subscribeWindow(shape, 200, () => {});
      expect(subscription.more(200)).toBe(false);
      sockets[0]!.serve({ t: "hello", mc: "hal_c2@a" });
      expect(sockets[0]!.sent).toEqual([
        { t: "sub", id: 1, shape, offset: null, window: { items: 200, partial: true } },
      ]);

      expect(subscription.more(200)).toBe(true);
      expect(sockets[0]!.sent.at(-1)).toEqual({ t: "more", id: 1, items: 200 });
      subscription.unsubscribe();
      expect(subscription.more(200)).toBe(false);
      socket.close();
    });

    it("resumes by the floor and handle the MC gave, and the offset a page reached", () => {
      vi.useFakeTimers();
      const { socket, sockets } = setup();
      const frames: ShapeFrame[] = [];
      socket.subscribeWindow(shape, 200, (frame) => frames.push(frame));
      sockets[0]!.serve({ t: "hello", mc: "hal_c2@a" });
      sockets[0]!.serve({
        t: "snapshot",
        id: 1,
        rows: [],
        part: 0,
        done: true,
        offset: 40,
        floor: 12,
        handle: "h1",
      });
      sockets[0]!.serve({ t: "live", id: 1, offset: 40 });
      // A page that is not finished yet moves nothing.
      sockets[0]!.serve({ t: "page", id: 1, rows: [], done: false, offset: 44, floor: 5 });
      sockets[0]!.serve({ t: "events", id: 1, offset: 42, events: [] });
      sockets[0]!.serve({ t: "page", id: 1, rows: [], done: true, offset: 41, floor: 5 });

      sockets[0]!.close();
      vi.advanceTimersByTime(10);
      sockets[1]!.serve({ t: "hello", mc: "hal_c2@a" });
      // The events after the page are not asked for again: the offset only ever moves forward.
      expect(sockets[1]!.sent).toEqual([
        { t: "sub", id: 1, shape, offset: 42, window: { floor: 5, partial: true }, handle: "h1" },
      ]);
      expect(frames.map((frame) => frame.t)).toEqual([
        "snapshot",
        "live",
        "page",
        "events",
        "page",
      ]);
      socket.close();
    });

    it("asks for a page again when a resync or a reconnect dropped it", () => {
      vi.useFakeTimers();
      const { socket, sockets } = setup();
      const subscription = socket.subscribeWindow(shape, 200, () => {});
      sockets[0]!.serve({ t: "hello", mc: "hal_c2@a" });
      sockets[0]!.serve({
        t: "snapshot",
        id: 1,
        rows: [],
        part: 0,
        done: true,
        offset: 40,
        floor: 12,
        handle: "h1",
      });
      subscription.more(150);

      sockets[0]!.serve({ t: "resync", id: 1, offset: 41 });
      expect(sockets[0]!.sent.slice(-2)).toMatchObject([
        { t: "sub", id: 1, window: { floor: 12 } },
        { t: "more", id: 1, items: 150 },
      ]);

      sockets[0]!.close();
      vi.advanceTimersByTime(10);
      sockets[1]!.serve({ t: "hello", mc: "hal_c2@a" });
      expect(sockets[1]!.sent).toMatchObject([
        { t: "sub", id: 1, window: { floor: 12 } },
        { t: "more", id: 1, items: 150 },
      ]);

      // Once the page is whole it is not asked for again.
      sockets[1]!.serve({ t: "page", id: 1, rows: [], done: true, offset: 41, floor: 5 });
      sockets[1]!.serve({ t: "resync", id: 1, offset: 42 });
      expect(sockets[1]!.sent.at(-1)).toMatchObject({ t: "sub", id: 1, window: { floor: 5 } });
      socket.close();
    });

    it("carries on from where another socket's subscription stopped", () => {
      const first = setup();
      const resumed = first.socket.subscribeWindow(shape, 200, () => {});
      expect(resumed.resumePoint()).toBeNull();
      first.sockets[0]!.serve({ t: "hello", mc: "hal_c2@a" });
      first.sockets[0]!.serve({ t: "snapshot", id: 1, offset: 9, floor: 3, handle: "log-1" });
      first.sockets[0]!.serve({ t: "events", id: 1, offset: 12, events: [] });
      const point = resumed.resumePoint();
      expect(point).toEqual({ offset: 12, floor: 3, handle: "log-1" });
      first.socket.close();

      const second = setup();
      second.socket.subscribeWindow(shape, 200, () => {}, undefined, point!);
      second.sockets[0]!.serve({ t: "hello", mc: "hal_c2@a" });
      expect(second.sockets[0]!.sent).toEqual([
        {
          t: "sub",
          id: 1,
          shape,
          offset: 12,
          window: { floor: 3, partial: true },
          handle: "log-1",
        },
      ]);
      second.socket.close();
    });

    it("resumes a run held in part by the MC's cut, until a page brings the rest of it", () => {
      const { socket, sockets } = setup();
      const cut = { run: "run-3", from: 20, keep: ["item-1"], items: 450 };
      const subscription = socket.subscribeWindow(shape, 150, () => {});
      const mc = sockets[0]!;
      mc.serve({ t: "hello", mc: "hal_c2@a" });
      mc.serve({ t: "snapshot", id: 1, done: true, offset: 40, floor: 3, cut, handle: "log-1" });
      mc.serve({ t: "live", id: 1, offset: 40 });
      expect(subscription.resumePoint()).toEqual({ offset: 40, floor: 3, cut, handle: "log-1" });
      mc.serve({ t: "resync", id: 1, offset: 40 });
      // The cut counts events of one log, so it goes out with that log's handle.
      expect(mc.sent.at(-1)).toEqual({
        t: "sub",
        id: 1,
        shape,
        offset: 40,
        window: { floor: 3, cut, partial: true },
        handle: "log-1",
      });

      // An unfinished page leaves it be; the last part says the run is whole.
      mc.serve({ t: "page", id: 1, rows: [], done: false, offset: 41, floor: 3 });
      expect(subscription.resumePoint()).toMatchObject({ cut });
      mc.serve({ t: "page", id: 1, rows: [], done: true, offset: 41, floor: 3 });
      expect(subscription.resumePoint()).toEqual({ offset: 41, floor: 3, handle: "log-1" });
      mc.serve({ t: "resync", id: 1, offset: 42 });
      expect(mc.sent.at(-1)).toMatchObject({ offset: 42, window: { floor: 3, partial: true } });
      expect(mc.sent.at(-1)).not.toHaveProperty("window.cut");
      socket.close();
    });

    it("asks again for a stream refused while its MC was out of the cluster", () => {
      const { socket, sockets } = setup();
      const frames: ShapeFrame[] = [];
      socket.subscribe({ type: "shell" }, () => {});
      socket.subscribeWindow(shape, 200, (frame) => frames.push(frame));
      sockets[0]!.serve({ t: "hello", mc: "hal_c2@a" });
      sockets[0]!.serve({ t: "snapshot", id: 2, offset: 9, floor: null, handle: "log-1" });
      sockets[0]!.serve({ t: "live", id: 2, offset: 9 });
      sockets[0]!.serve({ t: "error", id: 2, reason: "unknown MC" });
      sockets[0]!.sent = [];

      sockets[0]!.serve({ t: "shell.mc", id: 1, mc: "hal_c2@other", online: true });
      sockets[0]!.serve({ t: "shell.mc", id: 1, mc: shape.mc, online: false });
      expect(sockets[0]!.sent).toEqual([]);
      sockets[0]!.serve({ t: "shell.mc", id: 1, mc: shape.mc, online: true });
      expect(sockets[0]!.sent).toEqual([
        {
          t: "sub",
          id: 2,
          shape,
          offset: 9,
          window: { floor: null, partial: true },
          handle: "log-1",
        },
      ]);
      sockets[0]!.serve({ t: "shell.mc", id: 1, mc: shape.mc, online: true });
      expect(sockets[0]!.sent).toHaveLength(1);
      expect(frames.map((frame) => frame.t)).toEqual(["snapshot", "live", "error"]);
      socket.close();
    });

    it("opens at the floor a replaced session held", () => {
      const { socket, sockets } = setup();
      socket.subscribeWindow(shape, 200, () => {}, 5);
      socket.subscribeWindow(shape, 200, () => {}, null);
      sockets[0]!.serve({ t: "hello", mc: "hal_c2@a" });
      expect(sockets[0]!.sent).toEqual([
        { t: "sub", id: 1, shape, offset: null, window: { floor: 5, partial: true } },
        { t: "sub", id: 2, shape, offset: null, window: { floor: null, partial: true } },
      ]);
      socket.close();
    });
  });
});
