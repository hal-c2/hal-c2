import type { EnvironmentId, OrchestrationV2ThreadProjection, ThreadId } from "@hal-c2/contracts";
import * as Context from "effect/Context";
import * as Effect from "effect/Effect";
import * as Layer from "effect/Layer";
import * as Ref from "effect/Ref";

import { threadKey } from "./entities.ts";

/**
 * `requested` means the request for earlier turns is out, not that they arrived: the
 * page lands later as a longer thread snapshot, and completion is seen through the
 * thread's history meta (`loading` ends, `historyCursor` moves).
 */
export type ThreadHistoryLoadEarlierResult =
  | { readonly _tag: "requested" }
  | { readonly _tag: "noop" }
  | { readonly _tag: "busy" }
  | { readonly _tag: "error"; readonly message: string };

/**
 * How far one request goes, a bounded page after another: to the start of the `run` the
 * loaded history starts inside, or past it to earlier `turns`. Either way it stops only
 * where a run starts, never partway through one.
 */
export type ThreadHistoryGoal = "run" | "turns";

export type ThreadHistoryHandler = {
  readonly loadEarlier: (goal: ThreadHistoryGoal) => Effect.Effect<ThreadHistoryLoadEarlierResult>;
  /** Shows as ended what the MC's copy of the thread says ended (`endedOnMc`). */
  readonly adoptEnded?: (mc: OrchestrationV2ThreadProjection) => Effect.Effect<void>;
};

/**
 * Opaque registration token returned by `register`. Finalizers must pass the
 * same token so an older fiber cannot delete a newer handler for the key.
 */
export type ThreadHistoryRegistration = {
  readonly environmentId: EnvironmentId;
  readonly threadId: ThreadId;
  readonly handler: ThreadHistoryHandler;
};

/**
 * Per-thread registration for progressive history loads, and for a Stop that finds work
 * already ended on the MC. Thread state fibers register while active; clients dispatch
 * through `loadEarlier` and `adoptEnded`.
 */
export class ThreadHistoryController extends Context.Service<
  ThreadHistoryController,
  {
    readonly register: (
      environmentId: EnvironmentId,
      threadId: ThreadId,
      handler: ThreadHistoryHandler,
    ) => Effect.Effect<ThreadHistoryRegistration>;
    readonly unregister: (registration: ThreadHistoryRegistration) => Effect.Effect<void>;
    readonly loadEarlier: (
      environmentId: EnvironmentId,
      threadId: ThreadId,
      goal?: ThreadHistoryGoal,
    ) => Effect.Effect<ThreadHistoryLoadEarlierResult>;
    /** Nothing happens for a thread no client follows. */
    readonly adoptEnded: (
      environmentId: EnvironmentId,
      mc: OrchestrationV2ThreadProjection,
    ) => Effect.Effect<void>;
  }
>()("@hal-c2/client-runtime/state/threadHistoryController") {}

export const threadHistoryControllerLayer: Layer.Layer<ThreadHistoryController> = Layer.effect(
  ThreadHistoryController,
  Effect.gen(function* () {
    const handlers = yield* Ref.make(new Map<string, ThreadHistoryHandler>());
    return ThreadHistoryController.of({
      register: (environmentId, threadId, handler) =>
        Ref.update(handlers, (current) => {
          const next = new Map(current);
          next.set(threadKey({ environmentId, threadId }), handler);
          return next;
        }).pipe(
          Effect.as({
            environmentId,
            threadId,
            handler,
          } satisfies ThreadHistoryRegistration),
        ),
      unregister: (registration) =>
        Ref.update(handlers, (current) => {
          const key = threadKey({
            environmentId: registration.environmentId,
            threadId: registration.threadId,
          });
          // Only remove when this registration still owns the slot. An older
          // fiber finalizer must not delete a newer handler for the same key.
          if (current.get(key) !== registration.handler) {
            return current;
          }
          const next = new Map(current);
          next.delete(key);
          return next;
        }),
      loadEarlier: (environmentId, threadId, goal = "turns") =>
        Ref.get(handlers).pipe(
          Effect.flatMap((current) => {
            const handler = current.get(threadKey({ environmentId, threadId }));
            if (handler === undefined) {
              return Effect.succeed({ _tag: "noop" } satisfies ThreadHistoryLoadEarlierResult);
            }
            return handler.loadEarlier(goal);
          }),
        ),
      adoptEnded: (environmentId, mc) =>
        Ref.get(handlers).pipe(
          Effect.flatMap(
            (current) =>
              current.get(threadKey({ environmentId, threadId: mc.thread.id }))?.adoptEnded?.(mc) ??
              Effect.void,
          ),
        ),
    });
  }),
);
