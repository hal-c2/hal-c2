import * as Cause from "effect/Cause";
import * as Duration from "effect/Duration";
import * as Effect from "effect/Effect";
import * as Random from "effect/Random";

/** No wait between two tries is longer. */
export const MAX_RETRY_DELAY = Duration.seconds(30);

/**
 * How long to wait before retry number `retry` (from 0), in milliseconds: `firstMs`, doubling
 * up to {@link MAX_RETRY_DELAY}, less up to half of it by `random` (0 to 1) so clients that
 * lost the same server do not come back in lockstep. Every retry of a connection or a
 * subscription waits this.
 */
export const retryDelayMs = (firstMs: number, retry: number, random: number): number =>
  Math.min(firstMs * 2 ** Math.min(retry, 30), Duration.toMillis(MAX_RETRY_DELAY)) *
  (1 - random / 2);

/** {@link retryDelayMs} with the runtime's `Random`. */
export const retryDelay = (
  first: Duration.Input,
  retry: number,
): Effect.Effect<Duration.Duration> =>
  Effect.map(Random.next, (random) =>
    Duration.millis(retryDelayMs(Duration.toMillis(first), retry, random)),
  );

/**
 * Runs `attempt` again each time it fails or dies, {@link retryDelay} apart, until it is
 * interrupted. `attempt` runs `settled` once it works: the waits then start over.
 */
export const retryWithBackoff = <A, E, R>(
  first: Duration.Input,
  attempt: (settled: Effect.Effect<void>) => Effect.Effect<A, E, R>,
): Effect.Effect<A, E, R> =>
  Effect.suspend(() => {
    let retry = 0;
    const settled = Effect.sync(() => {
      retry = 0;
    });
    const run: Effect.Effect<A, E, R> = Effect.suspend(() => attempt(settled)).pipe(
      Effect.catchCauseIf(
        (cause) => !Cause.hasInterrupts(cause),
        () => retryDelay(first, retry++).pipe(Effect.flatMap(Effect.sleep), Effect.andThen(run)),
      ),
    );
    return run;
  });
