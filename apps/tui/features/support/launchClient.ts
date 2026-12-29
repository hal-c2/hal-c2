// The real client over an MC that is only the requests a test names, so a step or
// a test sees what is asked of the MC, not what the composer asked the client for.
import * as NodeCrypto from "node:crypto";

import { EnvironmentSupervisor } from "@hal-c2/client-runtime/connection";
import {
  ORCHESTRATION_V2_WS_METHODS,
  type OrchestrationV2ThreadLaunchInput,
} from "@hal-c2/contracts";
import * as Crypto from "effect/Crypto";
import * as Effect from "effect/Effect";
import * as Layer from "effect/Layer";
import * as ManagedRuntime from "effect/ManagedRuntime";
import * as Option from "effect/Option";
import * as SubscriptionRef from "effect/SubscriptionRef";

import { makeTuiClient, type TuiClient, type TuiRuntime } from "../../src/connection.ts";

/** `createThread` as the terminal client sends it; `launched` gets each launch. */
export function launchClient(
  launched: (launch: OrchestrationV2ThreadLaunchInput) => void,
): Pick<TuiClient, "createThread"> {
  return clientOver({
    [ORCHESTRATION_V2_WS_METHODS.launchThread]: (launch: OrchestrationV2ThreadLaunchInput) => {
      launched(launch);
      return { threadId: launch.threadId, resumed: false };
    },
  });
}

/** The real client over an MC at `origin` that answers the requests in `methods`; one that throws refuses. */
export function clientOver(
  methods: Readonly<Record<string, (payload: never) => unknown>>,
  origin?: string,
  capabilities: Readonly<Record<string, boolean>> = {},
): TuiClient {
  const client = Object.fromEntries(
    Object.entries(methods).map(([method, answer]) => [
      method,
      (payload: never) => Effect.promise(async () => answer(payload)),
    ]),
  );
  const session = {
    client,
    initialConfig: Effect.succeed({ environment: { capabilities } }),
  };
  const supervisor = Layer.effect(
    EnvironmentSupervisor,
    Effect.gen(function* () {
      return {
        target: { environmentId: "fake-mc" },
        session: yield* SubscriptionRef.make(Option.some(session)),
      } as never;
    }),
  );
  const crypto = Layer.succeed(
    Crypto.Crypto,
    Crypto.make({
      randomBytes: (size) => new Uint8Array(NodeCrypto.randomBytes(size)),
      digest: (_algorithm, data) => Effect.succeed(data),
    }),
  );
  return makeTuiClient(
    ManagedRuntime.make(Layer.merge(supervisor, crypto)) as unknown as TuiRuntime,
    () => origin ?? "",
  );
}
