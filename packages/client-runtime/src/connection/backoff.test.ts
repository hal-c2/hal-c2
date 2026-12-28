import { describe, expect, it } from "@hal-c2/shared/testing";
import * as Effect from "effect/Effect";
import * as Fiber from "effect/Fiber";
import * as Random from "effect/Random";
import * as TestClock from "effect/testing/TestClock";

import { retryDelayMs, retryWithBackoff } from "./backoff.ts";

/** A `Random` whose draws take nothing off a wait. */
const neverShortens = { nextIntUnsafe: () => 0, nextDoubleUnsafe: () => 0 };

describe("retryDelayMs", () => {
  it("doubles up to 30 seconds, less up to half at random", () => {
    const delays = (random: number) =>
      [0, 1, 2, 3, 4, 5, 6, 1_000].map((retry) => retryDelayMs(1_000, retry, random));
    expect(delays(0)).toEqual([1_000, 2_000, 4_000, 8_000, 16_000, 30_000, 30_000, 30_000]);
    expect(delays(1)).toEqual([500, 1_000, 2_000, 4_000, 8_000, 15_000, 15_000, 15_000]);
  });
});

describe("retryWithBackoff", () => {
  it.effect("retries failures and defects, starts over once settled, and ends when left", () =>
    Effect.gen(function* () {
      let tries = 0;
      // Try 4 works before it breaks.
      const fiber = yield* Effect.forkChild(
        retryWithBackoff("1 second", (settled) =>
          Effect.gen(function* () {
            tries += 1;
            if (tries === 4) yield* settled;
            if (tries % 2 === 0) return yield* Effect.die("broken");
            return yield* Effect.fail("failed");
          }),
        ),
      );
      yield* TestClock.adjust(0);
      expect(tries).toBe(1);
      for (const [wait, after] of [
        [1_000, 2],
        [2_000, 3],
        [4_000, 4],
        [1_000, 5],
      ] as const) {
        yield* TestClock.adjust(wait - 1);
        expect(tries).toBe(after - 1);
        yield* TestClock.adjust(1);
        expect(tries).toBe(after);
      }
      yield* Fiber.interrupt(fiber);
      yield* TestClock.adjust("10 minutes");
      expect(tries).toBe(5);
    }).pipe(Effect.provideService(Random.Random, neverShortens)),
  );
});
