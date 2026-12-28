import { EnvironmentId } from "@hal-c2/contracts";
import { describe, expect, it } from "@hal-c2/shared/testing";
import * as Effect from "effect/Effect";
import * as Fiber from "effect/Fiber";
import * as Option from "effect/Option";
import * as Random from "effect/Random";
import * as SubscriptionRef from "effect/SubscriptionRef";
import * as TestClock from "effect/testing/TestClock";

import {
  AVAILABLE_CONNECTION_STATE,
  ConnectionBlockedError,
  type PreparedConnection,
  PrimaryConnectionTarget,
  type SupervisorConnectionState,
} from "../connection/model.ts";
import { EnvironmentSupervisor } from "../connection/supervisor.ts";
import { ClusterDisconnectedError, ClusterRpcError } from "../v3/clusterSocket.ts";
import { lostUnanswered, readAcrossDrops, resendOnDrop } from "./resend.ts";
import type { RpcSession } from "./session.ts";

const TARGET = new PrimaryConnectionTarget({
  environmentId: EnvironmentId.make("environment-1"),
  label: "Test environment",
  httpBaseUrl: "https://environment.example.test",
  wsBaseUrl: "wss://environment.example.test",
});

const aSession = () => Option.some({} as RpcSession);
const dropped = () => new ClusterDisconnectedError("disconnected");
/** No jitter: every wait is as long as it may be. */
const LONGEST_WAITS = { nextIntUnsafe: () => 0, nextDoubleUnsafe: () => 0 };
/** The adapters wrap what the socket said. */
const wrapped = (cause: unknown) => new Error("send failed", { cause });

/** Lets every fiber run until it waits: a change passes through several streams on its way. */
const settle = Effect.forEach(Array.from({ length: 20 }), () => TestClock.adjust(0), {
  discard: true,
});

/**
 * An environment and a call to it that ends as each of `answers` says in turn, then works.
 * `calls` counts how often it was made.
 */
const harness = (answers: ReadonlyArray<Error>, connected = true) =>
  Effect.gen(function* () {
    const session = yield* SubscriptionRef.make<Option.Option<RpcSession>>(
      connected ? aSession() : Option.none(),
    );
    const state = yield* SubscriptionRef.make<SupervisorConnectionState>(
      AVAILABLE_CONNECTION_STATE,
    );
    const supervisor = EnvironmentSupervisor.of({
      target: TARGET,
      state,
      session,
      prepared: yield* SubscriptionRef.make<Option.Option<PreparedConnection>>(Option.none()),
      connect: Effect.void,
      disconnect: Effect.void,
      retryNow: Effect.void,
    });
    let calls = 0;
    const call = Effect.suspend(() => {
      const answer = answers[calls++];
      return answer === undefined ? Effect.succeed("taken") : Effect.fail(answer);
    });
    /** Runs `effect` for this environment until it can go no further by itself. */
    const start = <A, E>(effect: Effect.Effect<A, E, EnvironmentSupervisor>) =>
      Effect.gen(function* () {
        const fiber = yield* effect.pipe(
          Effect.provideService(EnvironmentSupervisor, supervisor),
          Effect.provideService(Random.Random, LONGEST_WAITS),
          Effect.result,
          Effect.forkChild,
        );
        yield* settle;
        return fiber;
      });
    return {
      calls: () => calls,
      call,
      start,
      reconnect: Effect.suspend(() => SubscriptionRef.set(session, aSession())).pipe(
        Effect.andThen(settle),
      ),
      lose: SubscriptionRef.set(session, Option.none()).pipe(Effect.andThen(settle)),
      block: SubscriptionRef.set(state, {
        ...AVAILABLE_CONNECTION_STATE,
        phase: "blocked",
        lastFailure: new ConnectionBlockedError({ reason: "unsupported", detail: "older" }),
      }).pipe(Effect.andThen(settle)),
    };
  });

describe("lostUnanswered", () => {
  it("holds for a call whose answer the connection took with it, here or between MCs", () => {
    expect(lostUnanswered(wrapped(new ClusterDisconnectedError("disconnected", true)))).toBe(true);
    expect(lostUnanswered(wrapped(new ClusterRpcError("MC unavailable: noconnection", null)))).toBe(
      true,
    );
  });

  it("holds for a call the MC gave up waiting for, which goes on at its machine", () => {
    for (const method of ["server.updateServer", "server.updateProvider", "hal-c2.readSettings"]) {
      expect(lostUnanswered(wrapped(new ClusterRpcError(`${method} timed out`, null)))).toBe(true);
    }
  });

  it("does not hold for a call that never went out, or was answered", () => {
    expect(lostUnanswered(wrapped(new ClusterDisconnectedError("not connected")))).toBe(false);
    for (const answer of [
      "already in progress",
      "The desktop app did not finish the update in time.",
      "Codex timed out",
      "The MC failed to finish this; its log has the details.",
    ]) {
      expect(lostUnanswered(wrapped(new ClusterRpcError(answer, null)))).toBe(false);
    }
    expect(lostUnanswered(undefined)).toBe(false);
  });
});

describe("resendOnDrop", () => {
  it.effect("sends again on the next connection, not on the one it was lost with", () =>
    Effect.gen(function* () {
      const mc = yield* harness([wrapped(dropped())]);
      const sending = yield* mc.start(resendOnDrop(mc.call));
      expect(mc.calls()).toBe(1);
      yield* mc.lose;
      expect(mc.calls()).toBe(1);
      yield* mc.reconnect;
      expect(yield* Fiber.join(sending)).toMatchObject({ success: "taken" });
      expect(mc.calls()).toBe(2);
    }),
  );

  it.effect("asks again about a message the MC is still handing over, less and less often", () =>
    Effect.gen(function* () {
      const busy = () => new ClusterRpcError("still sending", { code: "message_still_sending" });
      const mc = yield* harness([busy(), busy()]);
      const sending = yield* mc.start(resendOnDrop(mc.call));
      expect(mc.calls()).toBe(1);
      yield* TestClock.adjust("250 millis");
      expect(mc.calls()).toBe(2);
      yield* TestClock.adjust("500 millis");
      expect(yield* Fiber.join(sending)).toMatchObject({ success: "taken" });
      expect(mc.calls()).toBe(3);
    }),
  );

  it.effect("tells at once what the MC refused, and what never had a connection", () =>
    Effect.gen(function* () {
      const refusal = new ClusterRpcError("no such thread", null);
      const refusing = yield* harness([refusal]);
      const refused = yield* refusing.start(resendOnDrop(refusing.call));
      expect(yield* Fiber.join(refused)).toMatchObject({ failure: refusal });
      expect(refusing.calls()).toBe(1);

      const error = dropped();
      const offline = yield* harness([error], false);
      const unsent = yield* offline.start(resendOnDrop(offline.call));
      expect(yield* Fiber.join(unsent)).toMatchObject({ failure: error });
      expect(offline.calls()).toBe(1);
    }),
  );

  it.effect("gives up after three connections, a minute, or a block", () =>
    Effect.gen(function* () {
      const flapping = yield* harness([dropped(), dropped(), dropped(), dropped()]);
      const lost = yield* flapping.start(resendOnDrop(flapping.call));
      yield* flapping.reconnect;
      yield* flapping.reconnect;
      expect(yield* Fiber.join(lost)).toMatchObject({ _tag: "Failure" });
      expect(flapping.calls()).toBe(3);

      const gone = yield* harness([dropped()]);
      const late = yield* gone.start(resendOnDrop(gone.call));
      yield* gone.lose;
      yield* TestClock.adjust("59 seconds");
      expect(late.pollUnsafe()).toBeUndefined();
      yield* TestClock.adjust("1 second");
      expect(yield* Fiber.join(late)).toMatchObject({ _tag: "Failure" });

      const older = yield* harness([dropped()]);
      const blocked = yield* older.start(resendOnDrop(older.call));
      yield* older.block;
      expect(yield* Fiber.join(blocked)).toMatchObject({ _tag: "Failure" });
      expect(older.calls()).toBe(1);
    }),
  );
});

describe("readAcrossDrops", () => {
  it.effect("waits for a connection, however often and long it is gone", () =>
    Effect.gen(function* () {
      const mc = yield* harness([dropped(), dropped(), wrapped(dropped()), dropped()], false);
      const reading = yield* mc.start(readAcrossDrops(mc.call));
      yield* TestClock.adjust("10 minutes");
      expect(mc.calls()).toBe(1);
      for (let again = 2; again <= 5; again++) {
        yield* mc.reconnect;
        expect(mc.calls()).toBe(again);
        yield* mc.lose;
      }
      expect(yield* Fiber.join(reading)).toMatchObject({ success: "taken" });
    }),
  );

  it.effect("fails with what the MC answered, and when it no longer takes this client", () =>
    Effect.gen(function* () {
      const refusal = new ClusterRpcError("no usage here", null);
      const mc = yield* harness([refusal]);
      const refused = yield* mc.start(readAcrossDrops(mc.call));
      expect(yield* Fiber.join(refused)).toMatchObject({ failure: refusal });

      const older = yield* harness([dropped()]);
      const reading = yield* older.start(readAcrossDrops(older.call));
      yield* older.block;
      expect(yield* Fiber.join(reading)).toMatchObject({ _tag: "Failure" });
    }),
  );
});
