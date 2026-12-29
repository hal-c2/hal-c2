// A clock the scenario moves, for waits no test can sit out: retries that back off to 30
// seconds. It stands in for Effect's own `Clock`, so the product's code runs unchanged,
// and `Random` comes with it so a wait's jitter is known.
import * as Clock from "effect/Clock";
import * as Context from "effect/Context";
import * as Duration from "effect/Duration";
import * as Effect from "effect/Effect";
import * as Random from "effect/Random";

import type { TuiRuntime } from "../../src/connection.ts";

/** How long, in real time, what the clock drives may take to ask for its next sleep. */
const WAITED_TIMEOUT_MS = 10_000;

export interface ManualClock {
  /** How long each sleep asked for was, in milliseconds, oldest first. */
  readonly waits: ReadonlyArray<number>;
  /** Resolves once `count` sleeps were asked for; rejects when that does not come. */
  waited(count: number): Promise<void>;
  /** Moves the time on, ending the sleeps that are over by then. */
  advance(ms: number): void;
  /** The sleeps not over and not given up. */
  sleeping(): number;
  /** What runs on this clock is provided these. */
  readonly services: Context.Context<never>;
}

/**
 * Jitter takes `random` (0 to 1) of what it may off a wait: 0 leaves every wait at its longest.
 * The waits in `apart` are other work on the same clock: they end with it and are not counted.
 */
export function manualClock(
  random: () => number = () => 0,
  apart: ReadonlyArray<number> = [],
): ManualClock {
  let now = 0;
  const waits: number[] = [];
  const sleepers = new Set<{
    readonly until: number;
    readonly wake: () => void;
    readonly counted: boolean;
  }>();
  const watching = new Set<() => void>();
  const clock: Clock.Clock = {
    currentTimeMillisUnsafe: () => now,
    currentTimeMillis: Effect.sync(() => now),
    currentTimeNanosUnsafe: () => BigInt(Math.round(now * 1_000_000)),
    currentTimeNanos: Effect.sync(() => BigInt(Math.round(now * 1_000_000))),
    monotonicTimeNanosUnsafe: () => BigInt(Math.round(now * 1_000_000)),
    monotonicTimeNanos: Effect.sync(() => BigInt(Math.round(now * 1_000_000))),
    sleep: (duration) =>
      Effect.callback<void>((resume) => {
        const ms = Duration.toMillis(duration);
        const counted = !apart.includes(ms);
        const sleeper = { until: now + ms, wake: () => resume(Effect.void), counted };
        sleepers.add(sleeper);
        if (counted) waits.push(ms);
        for (const check of watching) check();
        return Effect.sync(() => {
          sleepers.delete(sleeper);
        });
      }),
  };
  return {
    waits,
    waited: (count) =>
      new Promise((resolve, reject) => {
        const timer = setTimeout(() => {
          watching.delete(check);
          reject(new Error(`timed out waiting for sleep ${count}, after ${waits.join(", ")} ms`));
        }, WAITED_TIMEOUT_MS);
        const check = () => {
          if (waits.length < count) return;
          clearTimeout(timer);
          watching.delete(check);
          resolve();
        };
        watching.add(check);
        check();
      }),
    advance: (ms) => {
      now += ms;
      for (const sleeper of sleepers) {
        if (sleeper.until > now) continue;
        sleepers.delete(sleeper);
        sleeper.wake();
      }
    },
    sleeping: () => [...sleepers].filter(({ counted }) => counted).length,
    services: Context.make(Clock.Clock, clock).pipe(
      Context.add(Random.Random, {
        nextDoubleUnsafe: random,
        nextIntUnsafe: () => Math.floor(random() * Number.MAX_SAFE_INTEGER),
      }),
    ) as Context.Context<never>,
  };
}

/** Runs `effect` with `clock` as its time. */
export const runOnClock = <A, E>(effect: Effect.Effect<A, E>, clock: ManualClock): Promise<A> =>
  Effect.runPromise(Effect.provideContext(effect, clock.services));

/** Runs what the client starts on `clock`; its connection keeps the real one. */
export const onClock = (runtime: TuiRuntime, clock: ManualClock): TuiRuntime =>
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
