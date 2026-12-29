// The addresses of one environment on a network that is not there: each answers, keeps
// silent, refuses or is another environment's, as the scenario says. The client's real
// supervisor and saved sessions run against it, on a clock the scenario moves.
import * as NodeFS from "node:fs";
import * as NodeOS from "node:os";
import * as NodePath from "node:path";

import type { ServerDirectEndpoint } from "@hal-c2/contracts";
import * as Effect from "effect/Effect";

import { savedAddresses } from "../../src/environments.ts";
import { type McTarget, readSavedSessions, type SavedSession } from "../../src/mcDiscovery.ts";
import { type ManualClock, manualClock } from "./manualClock.ts";
import { type ConnectionHarness, startConnection } from "./reconnectWorld.ts";
import type { World } from "./world.ts";

/** The environment the client is paired with (`startConnection`'s). */
export const ENVIRONMENT = "reconnect-test";

export interface Place {
  /** What a client that asks who is there gets: "silent" is no answer at all. */
  answer: "answers" | "silent" | "refuses";
  /** How long the answer takes. */
  afterMs?: number;
  environmentId?: string;
  protocol?: number;
  /** It turns the session down. */
  revoked?: boolean;
  /** It says who is there and then gives no connection: always, or for the next try only. */
  fails?: boolean;
  failsOnce?: boolean;
}

export interface Routes {
  readonly clock: ManualClock;
  readonly connection: ConnectionHarness;
  readonly credentialsPath: string;
  /** Who is at each address; an address not here is silent. */
  readonly places: Map<string, Place>;
  /** What the environment reports: over its next connections, and when `connection.report` is called. */
  endpoints: ServerDirectEndpoint[];
  /** When the client asked who is at each address, in order. */
  readonly asked: Array<{ readonly origin: string; readonly at: number }>;
  /** Where the client sent a session, to which environment, in order. */
  readonly sent: Array<{
    readonly origin: string;
    readonly bearerToken: string;
    readonly environmentId: string;
  }>;
  /** The milliseconds that passed. */
  readonly now: () => number;
  /** Lets time pass, with everything due done at its time, until `done` or for all of `ms`. */
  readonly pass: (ms: number, done?: () => boolean) => Promise<void>;
  /** The address of the connection in use. */
  readonly at: () => string;
  readonly saved: () => Record<string, SavedSession>;
}

/** The run loop goes round: whatever was about to happen has. */
export const turns = async () => {
  for (let turn = 0; turn < 4; turn++) await new Promise((resolve) => setImmediate(resolve));
};

const STEP_MS = 100;
/** How long the client waits for who is at an address (`describeMc`). */
const GIVES_UP_MS = 10_000;

/** A client connected at the first of `paired` (origin and session), which its environment answers at. */
export async function connectedOver(
  ctx: Pick<World, "cleanups">,
  paired: Readonly<Record<string, string>>,
  setup: {
    readonly endpoints?: ServerDirectEndpoint[];
    readonly places?: Readonly<Record<string, Place>>;
  } = {},
): Promise<Routes> {
  const root = NodeFS.mkdtempSync(NodePath.join(NodeOS.tmpdir(), "tui-routes-"));
  ctx.cleanups.push(() => NodeFS.rmSync(root, { recursive: true, force: true }));
  const credentialsPath = NodePath.join(root, "tui", "credentials.json");
  NodeFS.mkdirSync(NodePath.dirname(credentialsPath));
  const sessions = Object.fromEntries(
    Object.entries(paired).map(([origin, bearerToken]) => [
      origin,
      { bearerToken, environmentId: ENVIRONMENT, pairedAt: "2026-12-28T09:00:00.000Z" },
    ]),
  );
  NodeFS.writeFileSync(credentialsPath, JSON.stringify({ version: 1, sessions }));

  const [origin, bearerToken] = Object.entries(paired)[0]!;
  const clock = manualClock();
  const places = new Map<string, Place>([
    [origin, { answer: "answers" }],
    ...Object.entries(setup.places ?? {}),
  ]);
  const asked: Routes["asked"] = [];
  const sent: Routes["sent"] = [];
  let now = 0;
  const idOf = (at: string) => places.get(at)?.environmentId ?? ENVIRONMENT;
  const routes: Pick<Routes, "endpoints"> = { endpoints: setup.endpoints ?? [] };
  const target: McTarget = {
    origin,
    bearerToken,
    environmentId: ENVIRONMENT,
    label: "work",
    orchestrationProtocolVersion: 3,
    machine: undefined,
    machineId: undefined,
    local: false,
  };
  const connection = await startConnection(ctx as World, {
    origin,
    bearerToken,
    services: clock.services,
    reconnectDelay: 1_000,
    reports: () => routes.endpoints,
    describe: async ({ origin: at }) => {
      asked.push({ origin: at, at: now });
      const place = places.get(at) ?? { answer: "silent" };
      const silent = place.answer === "silent";
      const ms = silent ? GIVES_UP_MS : place.afterMs;
      if (ms) await Effect.runPromise(Effect.provideContext(Effect.sleep(ms), clock.services));
      if (silent) throw new Error(`${at} did not answer in time`);
      if (place.answer === "refuses") throw new Error(`nothing is listening at ${at}`);
      return {
        environmentId: idOf(at),
        orchestrationProtocolVersion: place.protocol ?? 3,
      } as never;
    },
    mintSocketUrl: async (to) => {
      sent.push({ ...to, environmentId: idOf(to.origin) });
      if (places.get(to.origin)?.revoked) {
        throw Object.assign(new Error("invalid"), { _tag: "EnvironmentAuthInvalidError" });
      }
      const place = places.get(to.origin);
      if (place?.fails || place?.failsOnce) {
        delete place.failsOnce;
        throw new Error("the server is starting");
      }
      return `${to.origin.replace("http", "ws")}/ws?wsTicket=${sent.length}`;
    },
    ...savedAddresses(target, { credentialsPath, onTailnet: () => true }),
  });
  await turns();
  return Object.assign(routes, {
    clock,
    connection,
    credentialsPath,
    places,
    asked,
    sent,
    now: () => now,
    pass: async (ms: number, done: () => boolean = () => false) => {
      await turns();
      for (let left = ms; left > 0 && !done(); left -= STEP_MS) {
        const step = Math.min(STEP_MS, left);
        now += step;
        clock.advance(step);
        await turns();
      }
    },
    at: () => new URL(connection.connects.at(-1)!.replace(/^ws/, "http")).origin,
    saved: () => readSavedSessions(credentialsPath) as Record<string, SavedSession>,
  });
}
