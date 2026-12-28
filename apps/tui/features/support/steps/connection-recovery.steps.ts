// How the terminal's connection recovers (features/connections/connection-health.feature,
// and the branch list in source-control/refs-and-branches.feature): what is retried, how
// far apart, what the user sees meanwhile, and what does not end a connection at all. The
// client is the terminal's own against a fake MC (fakeClusterMc.ts), behind the real host
// where the row is about the screen. Waits that back off run on a clock the step moves.
import * as NodeCrypto from "node:crypto";
import * as NodeFS from "node:fs";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";

import { expect } from "bun:test";
import { EnvironmentHttpUnauthorizedError } from "@hal-c2/contracts";
import * as Effect from "effect/Effect";

import {
  PING_INTERVAL_MS,
  SILENT_PINGS,
} from "../../../../../packages/client-runtime/src/v3/clusterSocket.ts";
import { connectTui, makeClusterClient } from "../../../src/clusterClient.ts";
import {
  buildTuiRuntime,
  makeTuiClient,
  type TuiConnectionPhase,
  type TuiOptions,
  type TuiRuntime,
} from "../../../src/connection.ts";
import { describeMc, pairWithEnvironment } from "../../../src/mcDiscovery.ts";
import { makeHttpSocketTicketMinter } from "../../../src/socketTicket.ts";
import { step } from "../../steps.ts";
import { startFakeMc } from "../fakeMc.ts";
import { manualClock, type ManualClock } from "../manualClock.ts";
import { manualInterval, type ManualInterval } from "../manualInterval.ts";
import { presenceOverSession, type PresenceOverSession } from "../presenceOverSession.ts";
import { startConnection, type ConnectionHarness, type ReconnectWorld } from "../reconnectWorld.ts";
import { pageText } from "../settingsWorld.ts";
import { chooseCommand, listedTitles, palette, selectThread, statusText } from "../threadUi.ts";
import { pressKey, settle, typeText, type World } from "../world.ts";
import {
  follow,
  listsAll,
  member,
  open,
  streamSubs,
  type Following,
  type HealthWorld,
} from "./connection-health.steps.ts";
import { select } from "./controls.steps.ts";

interface RecoveryWorld extends HealthWorld, Omit<ReconnectWorld, "connection"> {
  clients?: RetryingClient[];
  clock?: ManualClock;
  presence?: PresenceOverSession;
  /** Every phase the client told the host, with why the MC turned it down. */
  told?: Array<{ phase: TuiConnectionPhase; refusal: string | null }>;
  /** The file the client logs to. */
  trace?: string;
  /** When the client of `connectedClient` pings. */
  keepalive?: ManualInterval;
  /** The MC the client is paired with, and what it kept of that. */
  server?: { protocol: number; saved: string; savedText: string };
  /** What the screen showed at every look since the scenario began to watch it. */
  seen?: string[];
}

const SECOND = 1_000;
const MOST = 30 * SECOND;
/** Waits from `first`, doubling up to 30 seconds. */
const doubling = (first: number, count: number) =>
  Array.from({ length: count }, (_, retry) => Math.min(first * 2 ** retry, MOST));

const HOME = [member("home", [{ id: "t1", title: "t1" }])];

/** The run loop goes round: whatever was about to happen has. */
const turn = () => new Promise<void>((resolve) => setImmediate(resolve));

const scratch = (ctx: World, name: string) => {
  const path = NodePath.join(
    process.env.TMPDIR ?? NodeOS.tmpdir(),
    `tui-recovery-${NodeCrypto.randomUUID()}-${name}`,
  );
  ctx.cleanups.push(() => NodeFS.rmSync(path, { force: true }));
  return path;
};

/** Notes every phase the client reports; the host is told the same. */
function listen(ctx: RecoveryWorld, client: Following["client"], wake = () => {}): void {
  const told: NonNullable<RecoveryWorld["told"]> = (ctx.told = []);
  ctx.cleanups.push(
    client.subscribeConnection((phase, refusal) => {
      told.push({ phase, refusal });
      wake();
    }),
  );
}
const phases = (ctx: RecoveryWorld) =>
  ctx.told!.map(({ phase }) => phase).filter((phase, at, all) => phase !== all[at - 1]);

// --- The terminal on that client ------------------------------------------------------

/** Looks at the screen until `check` holds of it. */
async function until(
  ctx: RecoveryWorld,
  check: (screen: string) => boolean,
  what: string,
): Promise<void> {
  const deadline = Date.now() + 10_000;
  for (let screen = await look(ctx); !check(screen); screen = await look(ctx))
    if (Date.now() > deadline) throw new Error(`timed out waiting for ${what}:\n${screen}`);
}

async function look(ctx: RecoveryWorld): Promise<string> {
  const screen = await settle(ctx);
  ctx.seen?.push(screen);
  await turn();
  return screen;
}

/** The terminal on the followed client, with "t1" open. */
async function reading(ctx: RecoveryWorld): Promise<void> {
  ctx.hostClient = ctx.following!.client;
  await until(ctx, () => listedTitles(ctx).includes("t1"), "the thread list");
  await selectThread(ctx, "t1");
  await ctx.following!.until(() => streamSubs(ctx.following!.mc, "t1").length > 0, "t1's stream");
  await look(ctx);
}

const composer = (ctx: World) => String(ctx.host!.state.get("composerText") ?? "");
const statusKind = (ctx: World) => (ctx.host!.state.get("status") as { kind: string }).kind;

// --- Reconnects back off --------------------------------------------------------------

interface RetryingClient {
  readonly clock: ManualClock;
  readonly connection: ConnectionHarness;
  readonly asked: { tickets: number; descriptors: number };
}

/** A connected client whose MC then answers a new ticket with `failure`, or says `protocol`. */
async function retrying(
  ctx: RecoveryWorld,
  random: () => number,
  then: { readonly failure?: unknown; readonly protocol?: number },
): Promise<RetryingClient> {
  const clock = manualClock(random);
  const asked = { tickets: 0, descriptors: 0 };
  let gone = false;
  const connection = await startConnection(ctx as ReconnectWorld, {
    services: clock.services,
    reconnectDelay: SECOND,
    describe: async () => {
      asked.descriptors++;
      return { orchestrationProtocolVersion: then.protocol ?? 3 } as never;
    },
    mintSocketUrl: async () => {
      asked.tickets++;
      if (gone && then.failure !== undefined) throw then.failure;
      return `ws://127.0.0.1:1/ws?wsTicket=${asked.tickets}`;
    },
  });
  gone = true;
  await connection.drop();
  return { clock, connection, asked };
}

const RETRIES = 8;

step("the connection to an environment drops", async (ctx: RecoveryWorld) => {
  // Two clients of one MC that went away, each with its own luck.
  const failure = new Error("connection refused");
  ctx.clients = [
    await retrying(ctx, () => 0.2, { failure }),
    await retrying(ctx, () => 0.9, { failure }),
  ];
  for (const { connection } of ctx.clients) expect(connection.connects).toHaveLength(1);
});

step("the client retries", async (ctx: RecoveryWorld) => {
  for (const { clock, asked } of ctx.clients!) {
    for (let retry = 1; retry <= RETRIES; retry++) {
      await clock.waited(retry);
      const { tickets } = asked;
      expect(tickets).toBe(retry);
      // Not a moment before the wait is over, and then at once.
      clock.advance(clock.waits.at(-1)! - 1);
      await turn();
      expect(asked.tickets).toBe(tickets);
      clock.advance(1);
      await clock.waited(retry + 1);
      expect(asked.tickets).toBe(tickets + 1);
    }
  }
});

step("waits grow with random jitter so clients do not retry in lockstep", (ctx: RecoveryWorld) => {
  const [one, other] = ctx.clients!.map(({ clock }) => clock.waits);
  const longest = doubling(SECOND, RETRIES + 1);
  expect(longest.at(-1)).toBe(MOST);
  for (const waits of [one!, other!]) {
    expect(waits).toHaveLength(longest.length);
    waits.forEach((wait, retry) => {
      expect(wait).toBeLessThanOrEqual(longest[retry]!);
      expect(wait).toBeGreaterThanOrEqual(longest[retry]! / 2);
    });
  }
  one!.forEach((wait, retry) => expect(wait).not.toBe(other![retry]));
});

step(
  "an authorization or unsupported-version failure does not retry on the same session",
  async (ctx: RecoveryWorld) => {
    // The MC revoked the client: nothing it holds will do, so it asks for nothing more...
    const revoked = await retrying(ctx, () => 0, {
      failure: new EnvironmentHttpUnauthorizedError({ message: "revoked" }),
    });
    await revoked.clock.waited(1);
    revoked.clock.advance(MOST);
    await turn();
    expect(revoked.connection.state().phase).toBe("blocked");
    const { tickets } = revoked.asked;
    expect(revoked.connection.state().retryAt).toBeNull();
    expect(revoked.clock.sleeping()).toBe(0);
    for (let hour = 0; hour < 24; hour++) {
      revoked.clock.advance(3_600 * SECOND);
      await turn();
    }
    expect(revoked.asked.tickets).toBe(tickets);
    expect(revoked.connection.connects).toHaveLength(1);

    // ...and an MC that came back on another protocol is looked at, never signed in to.
    const newer = await retrying(ctx, () => 0, { protocol: 4 });
    for (let retry = 1; retry <= RETRIES; retry++) {
      await newer.clock.waited(retry);
      newer.clock.advance(MOST);
    }
    await newer.clock.waited(RETRIES + 1);
    expect(newer.connection.state()).toMatchObject({
      phase: "blocked",
      lastFailure: { _tag: "ConnectionBlockedError", reason: "unsupported" },
    });
    expect(newer.asked).toEqual({ tickets: 1, descriptors: RETRIES });
    expect(newer.connection.connects).toHaveLength(1);
  },
);

// --- What does not end a connection ----------------------------------------------------

/** The client's answer to one ping: it asks the MC something, which is answered after it. */
async function roundTrip({ mc, client }: Following): Promise<string[]> {
  mc.answer("vcs.listRefs", () => refs(["main"]));
  return (await client.listRefs("/workspace/project")).refs.map((ref) => ref.name);
}

/** The next ping goes out and the MC has it. False when the client gave the socket up instead. */
async function ping(ctx: RecoveryWorld): Promise<boolean> {
  const { mc, until: when } = ctx.following!;
  const before = mc.pings();
  if (!ctx.keepalive!.tick()) return false;
  await when(() => mc.pings() > before, "a ping");
  return true;
}

const PINGS = 5;
/** The client pings on, and has heard the MC's answer to each. */
async function pinged(ctx: RecoveryWorld): Promise<void> {
  for (let sent = 0; sent < PINGS; sent++) {
    expect(await ping(ctx)).toBe(true);
    await roundTrip(ctx.following!);
  }
}

/** One socket all along, still open, still answering. */
async function sameConnection(ctx: RecoveryWorld): Promise<void> {
  const { mc } = ctx.following!;
  expect([mc.minted(), mc.sockets(), mc.open()]).toEqual([1, 1, 1]);
  expect(phases(ctx).at(-1)).toBe("connected");
  expect(phases(ctx)).not.toContain("reconnecting");
  expect(await roundTrip(ctx.following!)).toEqual(["main"]);
  expect(mc.sockets()).toBe(1);
}

/** A client on one MC with the terminal's own keepalive, pinging when the scenario says. */
async function connectedClient(ctx: RecoveryWorld, threads = HOME): Promise<Following> {
  ctx.trace = scratch(ctx, "trace.log");
  ctx.keepalive = manualInterval(PING_INTERVAL_MS);
  ctx.cleanups.push(ctx.keepalive.restore);
  const state = follow(ctx, threads, undefined, {
    logPath: ctx.trace,
    pingIntervalMs: undefined,
    silentPings: undefined,
  });
  listen(ctx, state.client, state.wake);
  await listsAll(state, threads);
  return state;
}

step("the connection is working", async (ctx: RecoveryWorld) => {
  await connectedClient(ctx);
  await pinged(ctx);
});

step("the device reports being offline then online", async (ctx: RecoveryWorld) => {
  globalThis.dispatchEvent(new Event("offline"));
  await turn();
  globalThis.dispatchEvent(new Event("online"));
  await pinged(ctx);
});

step("the existing connection is kept", sameConnection);

step("the client is connected to a busy MC", async (ctx: RecoveryWorld) => {
  await connectedClient(ctx);
});

// The terminal cannot tell the foreground from the background, so nothing is probed on the
// user's return: its keepalive is the only probe there is, and the one that comes back late.
step(
  "the user returns to the app and one foreground health probe takes longer than expected",
  async (ctx: RecoveryWorld) => {
    // Its answer is still out when the next one is due.
    ctx.following!.mc.ignorePings(1);
    expect(await ping(ctx)).toBe(true);
    await pinged(ctx);
  },
);

step("the live session stays connected without tearing down or reconnecting", sameConnection);

const OTHERS = Array.from({ length: 8 }, (_, at) => ({ id: `t${at + 2}`, title: `t${at + 2}` }));
const NINE = [member("home", [{ id: "t1", title: "t1" }, ...OTHERS])];

step("the client is receiving a fast stream", async (ctx: RecoveryWorld) => {
  const state = await connectedClient(ctx, NINE);
  await open(state, "t1", ctx);
  await state.until(() => state.threads.has("t1"), "t1");
  state.mc.floodThread("t1");
  await state.until(() => state.mc.flooded.sent > 100, "the stream to run fast");
});

step("the user switches away and the stream is closed", async (ctx: RecoveryWorld) => {
  const state = ctx.following!;
  // The client keeps the last few threads warm: the ninth closes the first one's stream.
  for (const { id } of OTHERS) await open(state, id, ctx);
  await state.until(() => state.mc.left.includes("t1"), "t1's stream to be closed");
  // What the MC had already sent of it came after all the same.
  expect(state.mc.flooded.late).toBeGreaterThan(0);
});

step(
  "the connection keeps reading replies and heartbeats and does not reconnect",
  async (ctx: RecoveryWorld) => {
    const state = ctx.following!;
    await pinged(ctx);
    await sameConnection(ctx);
    await state.until(
      () => OTHERS.every(({ id }) => state.threads.has(id)),
      "the other threads' streams",
    );
  },
);

// --- Failed subscriptions --------------------------------------------------------------

const VIEWER = { viewerId: "viewer-1", name: "Ada" };

step("a subscription keeps failing for an expected reason", async (ctx: RecoveryWorld) => {
  ctx.clock = manualClock();
  const settings: Parameters<typeof presenceOverSession>[0] = {
    presence: (_pageId, onViewers) => {
      onViewers([VIEWER as never]);
      return () => {};
    },
  };
  ctx.presence = presenceOverSession(settings, ctx.clock.services);
  ctx.presence.refuse();
  const seen: number[] = [];
  ctx.viewers = seen;
  ctx.cleanups.push(settings.presence!("page", (viewers) => seen.push(viewers.length)));
});

interface RecoveryWorld {
  /** How many viewers each presence message named. */
  viewers?: number[];
}

step("its retries double up to 30 seconds", async (ctx: RecoveryWorld) => {
  const expected = doubling(SECOND, 7);
  expect(expected.slice(-2)).toEqual([MOST, MOST]);
  for (const [retry, wait] of expected.entries()) {
    await ctx.clock!.waited(retry + 1);
    if (retry < expected.length - 1) ctx.clock!.advance(wait);
  }
  expect(ctx.clock!.waits).toEqual(expected);
});

step("the first value after a retry resets the delay", async (ctx: RecoveryWorld) => {
  const clock = ctx.clock!;
  const { length } = clock.waits;
  ctx.presence!.answer();
  clock.advance(MOST);
  await ctx.presence!.until(() => ctx.viewers!.at(-1) === 1);
  ctx.presence!.refuse();
  await clock.waited(length + 1);
  expect(clock.waits.at(-1)).toBe(SECOND);
});

// --- A thread whose subscription breaks ------------------------------------------------

const LUCK = 0.2;
const CACHE_WAITS = [500, 10 * SECOND];

/** Runs what the client starts on `clock`; its connection keeps the real one. */
const onClock = (runtime: TuiRuntime, clock: ManualClock): TuiRuntime =>
  new Proxy(runtime, {
    get: (target, key) => {
      const value = Reflect.get(target, key) as unknown;
      if (key !== "runFork" && key !== "runPromise") return value;
      return (effect: Effect.Effect<unknown>, ...rest: unknown[]) =>
        (value as (...args: unknown[]) => unknown).call(
          target,
          Effect.provideContext(effect, clock.services),
          ...rest,
        );
    },
  });

step("the user is reading thread {string}", async (ctx: RecoveryWorld, id: string) => {
  expect(id).toBe("t1");
  // A luck that keeps the retries' waits apart from the cache's own, which it saves after.
  const clock = (ctx.clock = manualClock(() => LUCK, CACHE_WAITS));
  const connect = (options: TuiOptions) =>
    makeClusterClient(
      makeTuiClient(onClock(buildTuiRuntime(options), clock), options.origin),
      () => {
        throw new Error("the MC has no cluster");
      },
    );
  const state = follow(ctx, NINE, undefined, {}, connect);
  listen(ctx, state.client, state.wake);
  await reading(ctx);
  expect(clock.waits).toEqual([]);
});

step(
  "the subscription to {string} breaks on something it cannot read",
  (ctx: RecoveryWorld, id: string) => ctx.following!.mc.breakThread(id, true),
);

const FIRST_WAIT = 250;
/** What `LUCK` leaves of a wait. */
const jittered = (wait: number) => wait * (1 - LUCK / 2);

step(
  "{string} resubscribes with a growing delay up to 30 seconds until a snapshot succeeds",
  async (ctx: RecoveryWorld, id: string) => {
    const { mc } = ctx.following!;
    const clock = ctx.clock!;
    const expected = doubling(FIRST_WAIT, 9).map(jittered);
    expect(expected.slice(-2)).toEqual([jittered(MOST), jittered(MOST)]);
    for (const [retry, wait] of expected.entries()) {
      await clock.waited(retry + 1);
      // Each try asked the MC once, and only after its wait.
      expect(streamSubs(mc, id)).toHaveLength(retry + 1);
      if (retry < expected.length - 1) clock.advance(wait);
    }
    expect(clock.waits).toEqual(expected);
    // The thread it had stays on screen, on the connection it had.
    expect(ctx.host!.state.get("page")).toMatchObject({ kind: "thread" });

    mc.breakThread(id, false);
    clock.advance(MOST);
    await ctx.following!.until(
      () => streamSubs(mc, id).length === expected.length + 1,
      "the stream asked for again",
    );
    mc.append(id, "It reads again");
    await until(ctx, (screen) => screen.includes("It reads again"), "the thread to go on");
    expect(mc.sockets()).toBe(1);
  },
);

step("once a batch is applied, the retry delay resets", async (ctx: RecoveryWorld) => {
  const clock = ctx.clock!;
  const { length } = clock.waits;
  ctx.following!.mc.breakThread("t1", true);
  await clock.waited(length + 1);
  expect(clock.waits.at(-1)).toBe(jittered(FIRST_WAIT));
});

step("leaving {string} stops those retries", async (ctx: RecoveryWorld, id: string) => {
  const { mc } = ctx.following!;
  const clock = ctx.clock!;
  const asked = streamSubs(mc, id).length;
  expect(clock.sleeping()).toBe(1);
  await selectThread(ctx, "t2");
  await until(ctx, () => clock.sleeping() === 0, "the retry to be given up");
  clock.advance(MOST);
  await ctx.following!.until(() => streamSubs(mc, "t2").length > 0, "t2's stream");
  await look(ctx);
  expect(streamSubs(mc, id)).toHaveLength(asked);
});

// --- A connection lost to silence -------------------------------------------------------

step("the client's ping to an MC went unanswered", async (ctx: RecoveryWorld) => {
  const state = await connectedClient(ctx);
  await roundTrip(state);
  state.mc.ignorePings(Infinity);
  expect(await ping(ctx)).toBe(true);
});

step("the connection is dropped", async (ctx: RecoveryWorld) => {
  let more = 0;
  while (await ping(ctx)) expect(++more).toBeLessThan(SILENT_PINGS);
  await ctx.following!.until(() => phases(ctx).includes("reconnecting"), "the drop");
  ctx.following!.mc.ignorePings(0);
});

step("the trace says the MC stopped responding, not that it disconnected", (ctx: RecoveryWorld) => {
  const trace = NodeFS.readFileSync(ctx.trace!, "utf8");
  expect(trace).toContain("stopped responding.");
  expect(trace).not.toContain("disconnected.");
});

step("the interface still treats it as a transient drop", async (ctx: RecoveryWorld) => {
  const state = ctx.following!;
  await state.until(() => phases(ctx).at(-1) === "connected", "the client back");
  expect(phases(ctx).slice(-3)).toEqual(["connected", "reconnecting", "connected"]);
  // Nothing turned the client down, which is what would need the user.
  expect(ctx.told!.map(({ refusal }) => refusal).filter((refusal) => refusal !== null)).toEqual([]);
  expect(state.mc.open()).toBe(1);
});

// --- A message sent as the socket drops --------------------------------------------------

const MESSAGE = "Ship the invoice";

step(
  "the user sends a message in {string} just as the socket closes",
  async (ctx: RecoveryWorld, id: string) => {
    expect(id).toBe("t1");
    const state = follow(ctx, HOME);
    listen(ctx, state.client, state.wake);
    await reading(ctx);
    state.mc.dropOnMessage();
    await typeText(ctx, MESSAGE);
    ctx.held = 1;
    ctx.seen = [];
    await pressKey(ctx, "Enter");
  },
);

const sends = (ctx: RecoveryWorld) =>
  ctx
    .following!.mc.asked.filter(({ payload }) => payload.type === "message.dispatch")
    .map(({ payload }) => payload);

step("the client reconnects and retries the send", async (ctx: RecoveryWorld) => {
  const { mc } = ctx.following!;
  await until(ctx, () => sends(ctx).length === 2, "the message to be sent again");
  expect(mc.sockets()).toBe(2);
  ctx.held = 0;
  await look(ctx);
});

step(
  "it reuses the same command identity so the MC accepts the message at most once",
  (ctx: RecoveryWorld) => {
    const [first, again] = sends(ctx);
    expect(first!.commandId).toBeString();
    // The same command word for word, its message id too.
    expect(again).toEqual(first!);
    expect(first).toMatchObject({ threadId: "t1", text: MESSAGE });
    // The MC took it before it went away; the repeat got that answer, and no other send came.
    expect(ctx.following!.mc.taken()).toEqual([String(first!.commandId)]);
    expect(sends(ctx)).toHaveLength(2);
  },
);

step("the thread does not lose the message or send a duplicate", async (ctx: RecoveryWorld) => {
  const shown = (screen: string) => screen.split(MESSAGE).length - 1;
  await until(ctx, (screen) => shown(screen) === 1, "the message");
  expect(shown(await look(ctx))).toBe(1);
  // It never showed twice, and the resend was no error to the user.
  expect(Math.max(...ctx.seen!.map(shown))).toBe(1);
  expect(composer(ctx)).toBe("");
  expect(statusKind(ctx)).not.toBe("error");
  expect(ctx.seen!.join("\n")).not.toMatch(/disconnected|could not send/i);
});

// --- Retry now -----------------------------------------------------------------------------

const RETRY = "Retry now";
/** Long enough that a try within the scenario is the user's, not the client's own. */
const LONG_WAIT = { reconnectDelay: "10 minutes" } as const;

const offersInPalette = async (ctx: RecoveryWorld) => {
  await pressKey(ctx, "Ctrl+K");
  const offered = palette(ctx).commands.some(({ title }) => title === RETRY);
  await pressKey(ctx, "Esc");
  await look(ctx);
  return offered;
};

step(
  "the environment of the open thread lost its connection and is reconnecting",
  async (ctx: RecoveryWorld) => {
    ctx.columns = 140;
    const state = follow(ctx, HOME, undefined, LONG_WAIT);
    listen(ctx, state.client, state.wake);
    await reading(ctx);
    expect(await look(ctx)).not.toContain("retry now");
    state.mc.drop();
    await state.until(() => phases(ctx).at(-1) === "reconnecting", "the drop");
  },
);

step('the chat offers "Retry now"', async (ctx: RecoveryWorld) => {
  await until(ctx, (screen) => screen.includes("retry now"), "the offer beside the chat");
  expect(await offersInPalette(ctx)).toBe(true);
  // It is an offer: the client is still waiting by itself.
  expect(ctx.following!.mc.minted()).toBe(1);
});

step('the user chooses "Retry now"', async (ctx: RecoveryWorld) => {
  await chooseCommand(ctx, RETRY);
});

step("the environment tries to connect at once", async (ctx: RecoveryWorld) => {
  const state = ctx.following!;
  await state.until(() => phases(ctx).at(-1) === "connected", "the client back");
  expect([state.mc.minted(), state.mc.sockets()]).toEqual([2, 2]);
  await until(ctx, (screen) => !screen.includes("retry now"), "the offer to go");
  expect(await offersInPalette(ctx)).toBe(false);

  // Its key does the same from the chat.
  state.mc.drop();
  await state.until(() => phases(ctx).at(-1) === "reconnecting", "a second drop");
  await look(ctx);
  await pressKey(ctx, "Ctrl+X");
  await pressKey(ctx, "c");
  await state.until(() => phases(ctx).at(-1) === "connected", "the client back again");
  expect(state.mc.minted()).toBe(3);
});

step(
  "{string} is not offered while the environment connects for the first time",
  async (ctx: RecoveryWorld, name: string) => {
    expect(name).toBe(RETRY);
    // The same terminal, starting on an MC that has not answered yet.
    ctx.app!.destroy();
    ctx.host!.destroy();
    delete ctx.app;
    delete ctx.host;
    const mints: Array<() => void> = [];
    const state = follow(ctx, HOME, undefined, LONG_WAIT, (options) =>
      connectTui({
        ...options,
        mintSocketUrl: async () => {
          await new Promise<void>((resolve) => mints.push(resolve));
          return options.mintSocketUrl();
        },
      }),
    );
    listen(ctx, state.client, state.wake);
    ctx.hostClient = state.client;
    expect(await look(ctx)).not.toContain("retry now");
    expect(await offersInPalette(ctx)).toBe(false);
    expect(phases(ctx)).toEqual(["connecting"]);
    for (const go of mints) go();
    await state.until(() => phases(ctx).at(-1) === "connected", "the first connection");
  },
);

// --- Blocked until compatible -----------------------------------------------------------------

step(
  "the connection to {string} was blocked because its MC speaks an older protocol",
  async (ctx: RecoveryWorld, label: string) => {
    // Paired with and connected to the way the app does it, against an MC on HTTP.
    const options = { label, environmentId: `env-${label}`, protocol: 3, pairingToken: "pair" };
    const mc = startFakeMc(options);
    ctx.cleanups.push(() => mc.stop());
    const saved = scratch(ctx, "credentials.json");
    const { origin, bearerToken, environmentId, orchestrationProtocolVersion } =
      await pairWithEnvironment({
        pair: { pairingUrl: `${mc.origin}/pair#token=pair` },
        credentialsPath: saved,
      });
    const client = connectTui({
      origin,
      bearerToken,
      environmentId,
      orchestrationProtocolVersion,
      mintSocketUrl: makeHttpSocketTicketMinter({ origin, bearerToken }),
      describe: () => describeMc(origin),
      logPath: scratch(ctx, "trace.log"),
      reconnectDelay: "20 millis",
    });
    ctx.cleanups.push(() => client.dispose());
    ctx.blocked = { mc, change: Promise.withResolvers<void>() };
    listen(ctx, client, () => ctx.blocked!.change.resolve());
    await told(ctx, () => phases(ctx).at(-1) === "connected");
    options.protocol = 1;
    ctx.server = Object.assign(options, {
      saved,
      savedText: NodeFS.readFileSync(saved, "utf8"),
    });
    mc.dropConnections();
    await told(ctx, () => ctx.told!.at(-1)!.refusal !== null);
    expect(ctx.told!.at(-1)).toMatchObject({
      phase: "reconnecting",
      refusal: expect.stringMatching(/update HAL-C2 on that environment/i),
    });
    expect(mc.sockets).toHaveLength(1);
  },
);

interface RecoveryWorld {
  blocked?: { mc: ReturnType<typeof startFakeMc>; change: PromiseWithResolvers<void> };
}

/** Waits until what the client told the host makes `check` hold. */
async function told(ctx: RecoveryWorld, check: () => boolean): Promise<void> {
  const late = setTimeout(
    () => ctx.blocked!.change.reject(new Error(`the client only told ${JSON.stringify(ctx.told)}`)),
    10_000,
  );
  try {
    while (ctx.told!.length === 0 || !check()) {
      await ctx.blocked!.change.promise;
      ctx.blocked!.change = Promise.withResolvers<void>();
    }
  } finally {
    clearTimeout(late);
  }
}

step(
  "{string} is updated to a protocol the client speaks",
  (ctx: RecoveryWorld, _label: string) => {
    ctx.server!.protocol = 3;
  },
);

step(
  "the client connects to {string} without the user switching it back on",
  async (ctx: RecoveryWorld, _label: string) => {
    await told(ctx, () => phases(ctx).at(-1) === "connected");
    expect(ctx.told!.at(-1)!.refusal).toBeNull();
    expect(ctx.blocked!.mc.sockets).toHaveLength(2);
  },
);

step("{string} was never saved as switched off", (ctx: RecoveryWorld, _label: string) => {
  // What the client keeps of an environment is as it was when they paired.
  expect(NodeFS.readFileSync(ctx.server!.saved, "utf8")).toBe(ctx.server!.savedText);
});

// --- Usage while the connection is handed over ------------------------------------------------

const LOADING = "Reading usage…";

step("the user opens Usage while an environment is connecting", async (ctx: RecoveryWorld) => {
  const state = follow(ctx, HOME);
  listen(ctx, state.client, state.wake);
  // The environment took the question and has not answered it.
  state.mc.answer("server.getUsageSummary", () => undefined);
  await reading(ctx);
  ctx.held = 1;
  ctx.host!.dispatch("section.open", { id: "usage" });
  ctx.seen = [];
  await until(ctx, () => usageAsked(ctx) === 1, "the environment to be asked");
});

const usageAsked = (ctx: RecoveryWorld) =>
  ctx.following!.mc.asked.filter(({ method }) => method === "server.getUsageSummary").length;

step("the connection is handed over to a new session", async (ctx: RecoveryWorld) => {
  const { mc } = ctx.following!;
  mc.holdSocketUrls();
  mc.drop();
  await until(ctx, () => mc.minted() === 2, "a new session to be asked for");
  await look(ctx);
  mc.releaseSocketUrls();
  await until(ctx, () => usageAsked(ctx) === 2, "the new session to be asked");
});

step("the environment's usage shows as loading", async (ctx: RecoveryWorld) => {
  await look(ctx);
  expect(pageText(ctx)).toContain(LOADING);
});

step("it is never shown as unable to report", async (ctx: RecoveryWorld) => {
  for (const screen of ctx.seen!) {
    expect(screen).toContain(LOADING);
    expect(screen).not.toMatch(/could not report|disconnected|offline|failed/i);
  }
  // It was looked at all through the handover, not only at its end.
  expect(ctx.seen!.length).toBeGreaterThan(1);
});

// --- The branch list ---------------------------------------------------------------------------

const refs = (names: ReadonlyArray<string>) => ({
  refs: names.map((name) => ({
    name,
    current: name === "main",
    isDefault: name === "main",
    worktreePath: null,
  })),
  isRepo: true,
  hasPrimaryRemote: true,
  nextCursor: null,
  totalCount: names.length,
});

const branches = (ctx: World) => select(ctx).options.map(({ label }) => label);

step("the user has the branch list of {string} open", async (ctx: RecoveryWorld, _repo: string) => {
  const state = follow(ctx, HOME);
  listen(ctx, state.client, state.wake);
  state.mc.answer("vcs.listRefs", () => refs(["main", "feature/tax"]));
  await reading(ctx);
  await chooseCommand(ctx, "Switch or create a branch…");
  await until(ctx, () => branches(ctx).includes("feature/tax"), "the branch list");
  expect(branches(ctx)).not.toContain("round-1");
});

step(
  "a branch was created on the machine while the client was disconnected",
  async (ctx: RecoveryWorld) => {
    const state = ctx.following!;
    state.mc.holdSocketUrls();
    state.mc.drop();
    await state.until(() => phases(ctx).at(-1) === "reconnecting", "the drop");
    // The first read on the new connection comes too early for the MC.
    let early = true;
    ctx.failedReads = 0;
    state.mc.answer("vcs.listRefs", () => {
      if (!early) return refs(["main", "feature/tax", "round-1"]);
      early = false;
      ctx.failedReads!++;
      throw new Error("the repository is not ready");
    });
  },
);

interface RecoveryWorld {
  failedReads?: number;
}

step("the client reconnects", (ctx: RecoveryWorld) => {
  ctx.seen = [];
  ctx.following!.mc.releaseSocketUrls();
});

step("the new branch is listed without the user asking", async (ctx: RecoveryWorld) => {
  await until(ctx, () => branches(ctx).includes("round-1"), "the new branch");
  expect(select(ctx).open).toBe(true);
  expect(await look(ctx)).toContain("round-1");
});

step(
  "a read that fails while the connection is coming back is retried quietly",
  (ctx: RecoveryWorld) => {
    expect(ctx.failedReads).toBe(1);
    expect(ctx.seen!.length).toBeGreaterThan(0);
    for (const screen of ctx.seen!) {
      expect(screen).not.toContain("not ready");
      expect(screen).toContain("feature/tax");
    }
    expect(statusText(ctx)).not.toContain("not ready");
  },
);
