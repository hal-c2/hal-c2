// @effect-diagnostics nodeBuiltinImport:off - waits for the file a real client writes.
// The addresses of one environment (features/connections/connection-modes.feature): which the
// client learns, which a session is lent to, and which one a connection uses.
import { expect } from "bun:test";
import * as NodeFS from "node:fs";
import * as NodePath from "node:path";

import type { ServerDirectEndpoint } from "@hal-c2/contracts";

import { HEAD_START_MS } from "../../../src/routes.ts";
import { step } from "../../steps.ts";
import {
  baseDir,
  fakeMc,
  type LaunchWorld,
  leaveDirect,
  savedSessions,
  startDirect,
} from "../launchWorld.ts";
import { connectedOver, type Routes, turns } from "../routesWorld.ts";

interface RoutesWorld extends LaunchWorld {
  routes?: Routes;
  /** What the MC of the scenario reports. */
  reports?: ServerDirectEndpoint[];
  paired?: string;
  learned?: string;
}

const LAN = "http://192.168.1.20:3780";
const MOVED = "http://192.168.1.30:3780";
const TAILNET = "http://100.101.102.103:3780";
const SESSION = "the session";
const MINUTE = 60_000;

const lan = (origin: string) => ({ kind: "lan", httpBaseUrl: `${origin}/` }) as const;
const tailnet = (origin: string) => ({ kind: "tailnet", httpBaseUrl: `${origin}/` }) as const;
const learned = (routes: Routes, paired: string) => routes.saved()[paired]?.learned;
/** What the client itself, run as a process and paired by link, saves of these reports. */
async function savedByTheProcess(ctx: LaunchWorld, reports: ServerDirectEndpoint[]) {
  const mc = fakeMc(ctx, { pairingToken: "token", directEndpoints: reports });
  const folder = NodePath.join(baseDir(ctx), "data/tui");
  const session = () => savedSessions(ctx)[mc.origin] as { learned?: unknown } | undefined;
  NodeFS.mkdirSync(folder, { recursive: true });
  const { promise: saved, resolve, reject } = Promise.withResolvers<void>();
  const late = setTimeout(() => reject(new Error("the client saved no address")), 10_000);
  const watcher = NodeFS.watch(folder, () => session()?.learned && resolve());
  try {
    await startDirect(ctx, ["--url", `${mc.origin}/?token=token`, "--base-dir", baseDir(ctx)]);
    await saved;
  } finally {
    clearTimeout(late);
    watcher.close();
    // Before its MC stops: it would look for it at the reported addresses.
    if (ctx.direct) await leaveDirect(ctx);
  }
  return session()?.learned;
}

/** The environment lets go of the client, which comes back and hears what is reported now. */
async function reconnected({ connection, pass }: Routes): Promise<void> {
  const before = connection.connects.length;
  await connection.drop();
  await pass(30_000, () => connection.connects.length > before);
  expect(connection.connects).toHaveLength(before + 1);
}

// --- Learning them ------------------------------------------------------------------

step("an MC bound to a LAN address and a tailnet address", (ctx: RoutesWorld) => {
  ctx.reports = [tailnet(TAILNET), lan(LAN)];
});

step("a client paired over only one of them", (ctx: RoutesWorld) => {
  ctx.paired = LAN;
});

step("the client's session is ready", async (ctx: RoutesWorld) => {
  ctx.routes = await connectedOver(ctx, { [ctx.paired!]: SESSION }, { endpoints: ctx.reports! });
  expect(ctx.routes.connection.state().phase).toBe("connected");
});

// The MC's own half is its scenario; the client's is that it asks for no more than that.
step("the MC reports the addresses it is bound to", (ctx: RoutesWorld) => {
  expect(ctx.routes!.connection.connects).toHaveLength(1);
  expect(ctx.routes!.asked).toEqual([]);
});

step(
  "the client saves the new ones as routes marked as found automatically, ranked by kind",
  async (ctx: RoutesWorld) => {
    const routes = ctx.routes!;
    // The one it was paired over is not saved a second time.
    expect(learned(routes, LAN)).toEqual([{ origin: TAILNET, kind: "tailnet" }]);
    // With both answering, the local network comes before the tailnet.
    routes.places.set(TAILNET, { answer: "answers" });
    routes.places.set(LAN, { answer: "answers", afterMs: 300 });
    await reconnected(routes);
    expect(routes.at()).toBe(LAN);
    // Paired over loopback, the client is lent the tailnet's address and not the network's.
    expect(await savedByTheProcess(ctx, ctx.reports!)).toEqual([
      { origin: TAILNET, kind: "tailnet" },
    ]);
  },
);

step("a loopback-only MC reports none", async (ctx: RoutesWorld) => {
  ctx.routes!.endpoints = [];
  await reconnected(ctx.routes!);
  expect(learned(ctx.routes!, LAN) ?? []).toEqual([]);
});

// --- Following the host ---------------------------------------------------------------

step("a client holds a route it learned from the MC", async (ctx: RoutesWorld) => {
  ctx.routes = await connectedOver(ctx, { [LAN]: SESSION }, { endpoints: [lan(MOVED)] });
  expect(learned(ctx.routes, LAN)).toEqual([{ origin: MOVED, kind: "lan" }]);
});

step(
  "the MC stops reporting that address and reports a new one",
  async ({ routes }: RoutesWorld) => {
    routes!.endpoints = [tailnet(TAILNET)];
    routes!.connection.report();
    await turns();
  },
);

step("the old learned route is dropped and the new one saved", ({ routes }: RoutesWorld) => {
  expect(learned(routes!, LAN)).toEqual([{ origin: TAILNET, kind: "tailnet" }]);
});

step("a route the user paired is never rewritten", ({ routes }: RoutesWorld) => {
  expect(Object.keys(routes!.saved())).toEqual([LAN]);
  expect(routes!.saved()[LAN]).toMatchObject({ bearerToken: SESSION });
});

step(
  "the live session is not replaced by the change, only by the better-route check",
  async ({ routes }: RoutesWorld) => {
    const { connection, places, pass, at } = routes!;
    // The report above came over the connection there was.
    expect(connection.connects).toHaveLength(1);
    // Over the tailnet, an address nearer by is reported: nothing moves for that alone.
    places.set(LAN, { answer: "refuses" });
    places.set(TAILNET, { answer: "answers" });
    places.set(MOVED, { answer: "answers" });
    await reconnected(routes!);
    routes!.endpoints = [tailnet(TAILNET), lan(MOVED)];
    connection.report();
    await turns();
    expect(learned(routes!, LAN)).toHaveLength(2);
    const [connects, phases] = [connection.connects.length, connection.phases.length];
    await pass(30_000);
    expect(at()).toBe(TAILNET);
    expect(connection.connects).toHaveLength(connects);
    await pass(2 * MINUTE, () => connection.connects.length > connects);
    expect(at()).toBe(MOVED);
    expect(connection.phases).toHaveLength(phases);
  },
);

// --- Addresses that keep silent -------------------------------------------------------

step(
  "a client holds a learned LAN route that never answers and a tailnet route",
  async (ctx: RoutesWorld) => {
    ctx.routes = await connectedOver(
      ctx,
      { [TAILNET]: SESSION, [LAN]: "the session of the LAN" },
      { endpoints: [lan(MOVED), tailnet(TAILNET)] },
    );
    // Only a session paired in the clear on the LAN is lent to an address there.
    ctx.routes.places.set(LAN, { answer: "answers" });
    ctx.routes.places.set(TAILNET, { answer: "refuses" });
    await reconnected(ctx.routes);
    expect(learned(ctx.routes, LAN)).toContainEqual({ origin: MOVED, kind: "lan" });
    ctx.routes.places.set(LAN, { answer: "refuses" });
    ctx.routes.places.set(TAILNET, { answer: "answers" });
  },
);

step("the client checks its routes", async (ctx: RoutesWorld) => {
  ctx.routes!.asked.length = 0;
  await reconnected(ctx.routes!);
});

step(
  "the tailnet route is tried after a head start of half a second, not after the LAN check gives up",
  ({ routes }: RoutesWorld) => {
    const silentSince = routes!.asked.find(({ origin }) => origin === MOVED)!.at;
    expect(routes!.at()).toBe(TAILNET);
    expect(routes!.now() - silentSince).toBe(500);
  },
);

step(
  "a route that answered late is tried before routes that are still silent",
  async ({ routes }: RoutesWorld) => {
    routes!.places.set(LAN, { answer: "silent" });
    routes!.places.set(TAILNET, { answer: "answers", afterMs: 2_000 });
    routes!.asked.length = 0;
    await reconnected(routes!);
    expect(routes!.at()).toBe(TAILNET);
    expect(routes!.now() - routes!.asked[0]!.at).toBe(2_000);
  },
);

step(
  "a client connected over its tailnet route holds a LAN route that never answers",
  async (ctx: RoutesWorld) => {
    ctx.routes = await connectedOver(ctx, { [TAILNET]: SESSION, [LAN]: "the session of the LAN" });
    expect(ctx.routes.at()).toBe(TAILNET);
  },
);

step("the client keeps checking for a better route", async ({ routes }: RoutesWorld) => {
  await routes!.pass(95 * MINUTE);
});

step(
  "the LAN route is checked again after 2, 4, 8, 16 and then every 30 minutes",
  ({ routes }: RoutesWorld) => {
    const at = routes!.asked.map((asked) => asked.at);
    const waits = at.slice(1).map((time, index) => Math.round((time - at[index]!) / MINUTE));
    expect(waits).toEqual([2, 4, 8, 16, 30, 30]);
    expect(new Set(routes!.asked.map(({ origin }) => origin))).toEqual(new Set([LAN]));
  },
);

step(
  "a route that answers is checked on the usual schedule again",
  async ({ routes }: RoutesWorld) => {
    // It answers, so the client moves there. Once it is silent again, it starts over.
    const { connection, places, pass, at, asked } = routes!;
    places.set(LAN, { answer: "answers" });
    await pass(31 * MINUTE, () => connection.connects.length > 1);
    expect(at()).toBe(LAN);
    places.set(LAN, { answer: "silent" });
    await reconnected(routes!);
    expect(at()).toBe(TAILNET);
    asked.length = 0;
    await pass(4 * MINUTE);
    expect(asked.map((one) => Math.round((one.at - asked[0]!.at) / MINUTE))).toEqual([0, 2]);
  },
);

// --- What a session is lent to --------------------------------------------------------

const PAIRED: Record<string, string> = {
  HTTPS: "https://mc.example.com",
  loopback: "http://127.0.0.1:3780",
  "the tailnet": "http://100.99.1.2:3780",
  "plain HTTP on the local network": LAN,
};
const REPORTED: Record<string, ServerDirectEndpoint> = {
  "the local network": lan(MOVED),
  "the internet": lan("http://203.0.113.7:3780"),
  "the tailnet": tailnet(TAILNET),
};

step(/^a client paired with the environment over (.+)$/, (ctx: RoutesWorld, over: string) => {
  ctx.paired = PAIRED[over]!;
});

step(/^the client learns a plain HTTP address on (.+)$/, async (ctx: RoutesWorld, on: string) => {
  const reported = REPORTED[on]!;
  ctx.learned = new URL(reported.httpBaseUrl).origin;
  ctx.routes = await connectedOver(
    ctx,
    { [ctx.paired!]: SESSION },
    { endpoints: [reported], places: { [ctx.learned]: { answer: "answers" } } },
  );
});

step(
  /^the learned address (is|is not) saved with that credential$/,
  async (ctx: RoutesWorld, is: string) => {
    const routes = ctx.routes!;
    const lent = is === "is";
    const saved = learned(routes, ctx.paired!) ?? [];
    expect(saved.map(({ origin }) => origin)).toEqual(lent ? [ctx.learned!] : []);
    // What is saved is what happens: with the paired address gone, the session goes there or nowhere.
    routes.places.set(ctx.paired!, { answer: "refuses" });
    routes.sent.length = 0;
    await routes.connection.drop();
    await routes.pass(5 * MINUTE, () => routes.sent.length > 0);
    expect(routes.sent.map(({ origin, bearerToken }) => [origin, bearerToken])).toEqual(
      lent ? [[ctx.learned!, SESSION]] : [],
    );
    expect(routes.asked.some(({ origin }) => origin === ctx.learned)).toBe(lent);
  },
);

// --- A silent address beside one that fails -------------------------------------------------

const DIRECT = "https://mc.example.com";
/** The client's waits before its first and second try. */
const WAITS = [1_000, 2_000] as const;

step(
  "an environment has a direct route and a second route that stayed silent for its reachability check",
  async (ctx: RoutesWorld) => {
    ctx.routes = await connectedOver(ctx, { [DIRECT]: SESSION, [LAN]: SESSION });
    expect(ctx.routes.at()).toBe(DIRECT);
  },
);

step(
  "the direct route fails with a retryable error during reconnect",
  async ({ routes }: RoutesWorld) => {
    const { places, connection, asked, sent } = routes!;
    // It says who it is, and then cannot give the client a connection.
    places.set(DIRECT, { answer: "answers", failsOnce: true });
    asked.length = 0;
    sent.length = 0;
    await connection.drop();
  },
);

step(
  "the client skips the silent route instead of waiting out its full descriptor timeout",
  async ({ routes }: RoutesWorld) => {
    const { connection, pass, now, asked, sent, at } = routes!;
    const before = connection.connects.length;
    const since = now();
    await pass(30_000, () => connection.connects.length > before);
    expect(at()).toBe(DIRECT);
    expect(sent.map(({ origin }) => origin)).toEqual([DIRECT, DIRECT]);
    // Both were asked each time; nobody waited the ten seconds the silent one has.
    expect(asked.filter(({ origin }) => origin === LAN)).toHaveLength(2);
    // It is the nearer one, so each try gives it its head start, and no more.
    expect(now() - since).toBe(WAITS[0] + HEAD_START_MS + WAITS[1] + HEAD_START_MS);
  },
);

/** As `reconnected`, for a client whose waits have grown with each connection lost so soon. */
async function comeBack({ connection, pass }: Routes): Promise<void> {
  const before = connection.connects.length;
  await connection.drop();
  await pass(2 * MINUTE, () => connection.connects.length > before);
}

step(
  "the silent route is still tried when no other route was attempted or the only other failure is blocked",
  async ({ routes }: RoutesWorld) => {
    const { places, at } = routes!;
    const slow = 3_000;
    for (const direct of [
      // Nobody there to attempt, then one that turns the session down.
      { answer: "refuses" },
      { answer: "answers", revoked: true },
      // And one that never gets better holds a slow one up for a single try.
      { answer: "answers", fails: true },
    ] as const) {
      places.set(DIRECT, { answer: "answers" });
      places.delete(LAN);
      if (at() !== DIRECT) await comeBack(routes!);
      expect(at()).toBe(DIRECT);
      places.set(LAN, { answer: "answers", afterMs: slow });
      places.set(DIRECT, direct);
      await comeBack(routes!);
      expect(at()).toBe(LAN);
    }
  },
);
