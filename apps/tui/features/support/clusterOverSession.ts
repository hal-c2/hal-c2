// Another machine of the cluster the way the app reaches it: the real settings client over
// the session of the machine it is connected to, which looks the other one up when asked.
import { ConnectionTransientError, EnvironmentSupervisor } from "@hal-c2/client-runtime/connection";
import type { RpcSession } from "@hal-c2/client-runtime/rpc";
import * as Effect from "effect/Effect";
import * as Layer from "effect/Layer";
import * as ManagedRuntime from "effect/ManagedRuntime";
import * as Option from "effect/Option";
import * as Stream from "effect/Stream";
import * as SubscriptionRef from "effect/SubscriptionRef";
import * as TestClock from "effect/testing/TestClock";

import { makeTuiSettingsClient } from "../../src/settingsClient.ts";

/**
 * The settings client on "desk", whose cluster has a "laptop" with `providers`; a lookup
 * finds it only while `reachable` says so. The clock stands still until `pass` moves it.
 */
export function clusterOverSession(providers: ReadonlyArray<unknown>, reachable: () => boolean) {
  let lookups = 0;
  const laptop = {
    subscribeServerConfig: () =>
      Stream.concat(Stream.make({ type: "snapshot", config: { providers } }), Stream.never),
  } as unknown as RpcSession;
  const desk = {
    forEnvironment: () =>
      Effect.suspend(() => {
        lookups += 1;
        return reachable()
          ? Effect.succeed(laptop)
          : Effect.fail(
              new ConnectionTransientError({ reason: "network", detail: "laptop is away" }),
            );
      }),
  } as unknown as RpcSession;
  const supervisor = {
    target: { environmentId: "desk" },
    session: Effect.runSync(SubscriptionRef.make(Option.some(desk))),
  } as unknown as EnvironmentSupervisor["Service"];
  const runtime = ManagedRuntime.make(
    Layer.mergeAll(Layer.succeed(EnvironmentSupervisor, supervisor), TestClock.layer()),
  );
  return {
    client: makeTuiSettingsClient(runtime as never),
    /** How often the laptop was looked up. */
    lookups: () => lookups,
    /** Moves the clock, a second at a time so each wait that ends can start the next. */
    pass: (seconds: number) =>
      runtime.runPromise(
        Effect.forEach(Array.from({ length: seconds + 1 }), (_, at) =>
          TestClock.adjust(at === 0 ? 0 : "1 second"),
        ),
      ),
    dispose: () => runtime.dispose(),
  };
}
