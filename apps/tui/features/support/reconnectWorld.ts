// The client's real connection supervisor with the server faked: a session
// factory whose sessions the scenario drops, and a ticket minter that hands out
// a fresh socket URL on every call. The supervisor's phases feed the fake client
// the host listens to, through the same mapping the real client uses.
import type {
  PreparedConnection,
  SupervisorConnectionState,
} from "@hal-c2/client-runtime/connection";
import { ConnectionTransientError } from "@hal-c2/client-runtime/connection";
import type { ServerDirectEndpoint } from "@hal-c2/contracts";
import { RpcSessionFactory, type RpcSession } from "@hal-c2/client-runtime/rpc";
import * as Context from "effect/Context";
import * as Deferred from "effect/Deferred";
import * as Effect from "effect/Effect";
import * as Exit from "effect/Exit";
import * as Layer from "effect/Layer";
import * as ManagedRuntime from "effect/ManagedRuntime";
import * as Queue from "effect/Queue";
import * as Scope from "effect/Scope";
import * as Stream from "effect/Stream";
import * as SubscriptionRef from "effect/SubscriptionRef";

import {
  connectionPhases,
  makeTuiSupervisor,
  type TuiConnectionPhase,
  type TuiOptions,
} from "../../src/connection.ts";
import type { World } from "./world.ts";

/** The environment the harness's client is for: what its MC says it is. */
export const RECONNECT_ENVIRONMENT = "reconnect-test";

export interface ConnectionHarness {
  /** Socket URLs the supervisor connected with, in order. */
  readonly connects: string[];
  /** The ones whose socket the supervisor let go of, in order. */
  readonly closes: string[];
  /** Phases the client reported to the host, in order. */
  readonly phases: TuiConnectionPhase[];
  /** The supervisor's state now. */
  readonly state: () => SupervisorConnectionState;
  /** Resolves once the supervisor has connected `count` times and is connected now. */
  readonly connected: (count: number) => Promise<void>;
  /** Resolves once the supervisor's state is in `phase`. */
  readonly reached: (phase: SupervisorConnectionState["phase"]) => Promise<void>;
  /** The server side of the socket goes away. */
  readonly drop: () => Promise<void>;
  /** The server sends its config again over the socket it has now. */
  readonly report: () => void;
  /** Socket URLs over which a command is still running. */
  readonly running: Set<string>;
}

export interface ReconnectWorld extends World {
  connection?: ConnectionHarness;
  /** The page the host showed when the connection dropped. */
  pageBeforeDrop?: { kind: string; key?: string };
  /** What the host asked to run later (its `after`), fired by hand. */
  timers?: Array<{ ms: number; run: () => void; cancelled: boolean }>;
}

/** Give the host a clock the scenario moves: its `after` calls wait in `ctx.timers`. */
export function useManualTimers(ctx: ReconnectWorld): void {
  const timers: NonNullable<ReconnectWorld["timers"]> = (ctx.timers = []);
  ctx.hostOptions = {
    ...ctx.hostOptions,
    after: (ms, run) => {
      const timer = { ms, run, cancelled: false };
      timers.push(timer);
      return () => {
        timer.cancelled = true;
      };
    },
  };
}

/** Run every waiting timer due within `ms`. */
export function elapse(ctx: ReconnectWorld, ms: number): void {
  for (const timer of ctx.timers ?? []) {
    if (timer.cancelled || timer.ms > ms) continue;
    timer.cancelled = true;
    timer.run();
  }
}

/** Resolve when `check` passes, re-checking on every notification. */
function waiter() {
  const listeners = new Set<() => void>();
  return {
    notify: () => {
      for (const listener of listeners) listener();
    },
    until: <T>(check: () => T | undefined): Promise<T> =>
      new Promise<T>((resolve) => {
        const run = () => {
          const value = check();
          if (value === undefined) return;
          listeners.delete(run);
          resolve(value);
        };
        listeners.add(run);
        run();
      }),
  };
}

export interface ConnectionSetup extends Partial<
  Pick<
    TuiOptions,
    | "origin"
    | "bearerToken"
    | "mintSocketUrl"
    | "describe"
    | "reconnectDelay"
    | "routes"
    | "onRoute"
    | "onEndpoints"
  >
> {
  /** The addresses the MC reports over a new session. */
  readonly reports?: () => ServerDirectEndpoint[];
  /** What the supervisor runs on, such as a clock the scenario moves (`manualClock`). */
  readonly services?: Context.Context<never>;
}

/** Start the supervisor against the fakes; the fake client follows its phases. */
export async function startConnection(
  ctx: ReconnectWorld,
  { services, reports, ...setup }: ConnectionSetup = {},
): Promise<ConnectionHarness> {
  const changed = waiter();
  const connects: string[] = [];
  const closes: string[] = [];
  const phases: TuiConnectionPhase[] = [];
  const running = new Set<string>();
  const drops: Array<Deferred.Deferred<never, ConnectionTransientError>> = [];
  const configs: Array<Queue.Queue<unknown>> = [];
  const snapshot = () => ({ type: "snapshot", config: { directEndpoints: reports?.() } });
  let tickets = 0;
  const mintSocketUrl = async () => `ws://127.0.0.1:1/ws?wsTicket=ticket-${++tickets}`;

  const factory = RpcSessionFactory.of({
    connect: (prepared: PreparedConnection) =>
      Effect.gen(function* () {
        connects.push(prepared.socketUrl);
        const closed = yield* Deferred.make<never, ConnectionTransientError>();
        drops.push(closed);
        const config = yield* Queue.unbounded<unknown>();
        configs.push(config);
        changed.notify();
        yield* Effect.addFinalizer(() => Effect.sync(() => closes.push(prepared.socketUrl)));
        // All the supervisor looks at: it reads the addresses in the config.
        return {
          ready: Effect.void,
          closed: Deferred.await(closed),
          busy: () => running.has(prepared.socketUrl),
          subscribeServerConfig: () =>
            Stream.concat(Stream.sync(snapshot), Stream.fromQueue(config)),
        } as unknown as RpcSession;
      }),
  });

  const runtime = ManagedRuntime.make(
    Layer.merge(
      Layer.succeed(RpcSessionFactory, factory),
      Layer.succeedContext(services ?? Context.empty()),
    ),
  );
  const scope = await runtime.runPromise(Scope.make());
  const supervisor = await runtime.runPromise(
    makeTuiSupervisor({
      origin: "http://127.0.0.1:1",
      bearerToken: "reconnect-test",
      environmentId: RECONNECT_ENVIRONMENT,
      mintSocketUrl,
      reconnectDelay: 0,
      ...setup,
    }).pipe(Effect.provideService(Scope.Scope, scope)),
  );
  const toPhase = connectionPhases();
  let latest = Effect.runSync(SubscriptionRef.get(supervisor.state));
  runtime.runFork(
    SubscriptionRef.changes(supervisor.state).pipe(
      Stream.runForEach((state) =>
        Effect.sync(() => {
          latest = state;
          const shown = toPhase(state);
          if (phases.at(-1) !== shown) phases.push(shown);
          ctx.fake?.emitConnection(shown);
          changed.notify();
        }),
      ),
    ),
  );
  ctx.cleanups.push(async () => {
    await runtime.runPromise(Scope.close(scope, Exit.void));
    await runtime.dispose();
  });

  const connection: ConnectionHarness = {
    connects,
    closes,
    phases,
    state: () => latest,
    running,
    report: () => {
      Queue.offerUnsafe(configs.at(-1)!, snapshot());
    },
    connected: async (count) => {
      await changed.until(() =>
        connects.length >= count && latest.phase === "connected" ? true : undefined,
      );
    },
    reached: async (phase) => {
      await changed.until(() => (latest.phase === phase ? true : undefined));
    },
    drop: async () => {
      const current = drops.at(-1);
      if (!current) throw new Error("no connection to drop");
      await runtime.runPromise(
        Deferred.fail(
          current,
          new ConnectionTransientError({ reason: "network", detail: "socket closed" }),
        ),
      );
    },
  };
  ctx.connection = connection;
  await connection.connected(1);
  return connection;
}
