import * as Clock from "effect/Clock";
import * as Effect from "effect/Effect";
import * as Option from "effect/Option";
import * as Result from "effect/Result";
import * as Schema from "effect/Schema";
import * as Stream from "effect/Stream";
import * as SubscriptionRef from "effect/SubscriptionRef";

import { retryDelay } from "../connection/backoff.ts";
import { EnvironmentSupervisor } from "../connection/supervisor.ts";
import { ClusterDisconnectedError, ClusterRpcError } from "../v3/clusterSocket.ts";
import { EnvironmentRpcUnavailableError } from "./client.ts";
import type { RpcSession } from "./session.ts";

/** How often one send may lose its connection and be sent again. */
const MAX_DROPS = 2;
/** How long a send goes on being retried, the wait for the connection included. */
const GIVE_UP_AFTER_MS = 60_000;

/** Whether `matches` holds for the error or for one it was caused by. */
const causedBy = (error: unknown, matches: (error: object) => boolean): boolean => {
  for (let at = error, depth = 0; typeof at === "object" && at !== null && depth < 8; depth++) {
    if (matches(at)) return true;
    at = (at as { readonly cause?: unknown }).cause;
  }
  return false;
};

const isUnavailable = Schema.is(EnvironmentRpcUnavailableError);
const lostConnection = (error: object) =>
  error instanceof ClusterDisconnectedError || isUnavailable(error);

/**
 * Whether a call went out and its connection was lost before an answer: the one to this MC, or
 * the MC's own to the machine it was for (which the MC words the same when it never had one).
 * What the call asked for may have happened, or go on still.
 */
export const lostUnanswered = (error: unknown): boolean =>
  causedBy(
    error,
    (at) =>
      (at instanceof ClusterDisconnectedError && at.sent) ||
      (at instanceof ClusterRpcError && at.message === "MC unavailable: noconnection"),
  );

/** The MC has the message and is still handing it to the agent: its answer comes later. */
const stillSending = (error: object) =>
  error instanceof ClusterRpcError &&
  (error.detail as { readonly code?: unknown } | null | undefined)?.code ===
    "message_still_sending";

/** True once the environment has another session than `sentOn`, false once it is blocked. */
const nextSession = (sentOn: Option.Option<RpcSession>) =>
  Effect.gen(function* () {
    const { session, state } = yield* EnvironmentSupervisor;
    return yield* Stream.merge(
      SubscriptionRef.changes(session).pipe(
        Stream.filter(
          (now) => Option.isSome(now) && (Option.isNone(sentOn) || now.value !== sentOn.value),
        ),
        Stream.map(() => true),
      ),
      SubscriptionRef.changes(state).pipe(
        Stream.filter((now) => now.phase === "blocked"),
        Stream.map(() => false),
      ),
    ).pipe(Stream.runHead, Effect.map(Option.getOrElse(() => false)));
  });

/**
 * Asks `read` again on the environment's next session each time it had none or lost it, for a
 * page that shows what it asked for as loading meanwhile. Fails with the read's own error when
 * the MC answered with one, or no longer takes this client.
 */
export const readAcrossDrops = <A, E, R>(read: Effect.Effect<A, E, R>) =>
  Effect.gen(function* () {
    const { session } = yield* EnvironmentSupervisor;
    for (;;) {
      const askedOn = yield* SubscriptionRef.get(session);
      const outcome = yield* Effect.result(read);
      if (Result.isSuccess(outcome)) return outcome.success;
      if (!causedBy(outcome.failure, lostConnection) || !(yield* nextSession(askedOn))) {
        return yield* Effect.fail(outcome.failure);
      }
    }
  });

/**
 * Sends again what lost its connection before the MC answered, once the environment has
 * another one. `send` must carry the same command id every time: the MC may have taken the
 * first one, and answers a repeat with that outcome. Fails with the send's own error when
 * there was no connection to begin with, the MC refused it or no longer takes this client,
 * or a minute has gone.
 */
export const resendOnDrop = <A, E, R>(send: Effect.Effect<A, E, R>) =>
  Effect.gen(function* () {
    const { session } = yield* EnvironmentSupervisor;
    const giveUpAt = (yield* Clock.currentTimeMillis) + GIVE_UP_AFTER_MS;
    let drops = 0;
    let asked = 0;
    for (;;) {
      const sentOn = yield* SubscriptionRef.get(session);
      const outcome = yield* Effect.result(send);
      if (Result.isSuccess(outcome)) return outcome.success;
      const error = outcome.failure;

      let ready: Effect.Effect<boolean, never, EnvironmentSupervisor>;
      if (causedBy(error, stillSending)) {
        ready = retryDelay("250 millis", asked++).pipe(
          Effect.flatMap(Effect.sleep),
          Effect.as(true),
        );
      } else if (Option.isSome(sentOn) && drops++ < MAX_DROPS && causedBy(error, lostConnection)) {
        ready = nextSession(sentOn);
      } else {
        return yield* Effect.fail(error);
      }
      const again = yield* ready.pipe(
        Effect.timeoutOption(Math.max(0, giveUpAt - (yield* Clock.currentTimeMillis))),
      );
      if (!Option.getOrElse(again, () => false)) return yield* Effect.fail(error);
    }
  });
