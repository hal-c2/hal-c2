// @effect-diagnostics globalErrorInEffectFailure:off
// @effect-diagnostics anyUnknownInErrorContext:off
// @effect-diagnostics globalFetch:off
// The client calls behind the settings pages (`host/settingsSections.ts`).
//
// Settings reach machines other than the one the terminal is connected to
// (cluster members and linked environments), so their calls go to the MC by
// its wire method names, addressed by environment id, and return the MC's JSON
// as it was sent. The pages read plain objects; nothing here is decoded.
import {
  type AuthAccessStreamEvent,
  type AwsStatus,
  type EnvironmentTheme,
  type OpenShellOperationState,
  type PluginEntry,
  type ProviderInstanceId,
  type ProviderAuthState,
  type ProviderInstallState,
  type ResourceTelemetrySnapshot,
  type ScheduledTask,
  type ServerConfig,
  type ServerProvider,
  type ServerSettings,
  type SpaceId,
  type SpacePageId,
  type SpacePresenceViewer,
  type StoreSpaceStatus,
  type UsageLimitSourceSnapshots,
  WS_METHODS,
} from "@hal-c2/contracts";
import { EnvironmentSupervisor, retryWithBackoff } from "@hal-c2/client-runtime/connection";
import {
  EnvironmentRpcUnavailableError,
  readAcrossDrops,
  type RpcSession,
  subscribe,
} from "@hal-c2/client-runtime/rpc";
import type { EntityStreamFrame } from "@hal-c2/client-runtime/state/stream-entities";
import * as Cause from "effect/Cause";
import * as Effect from "effect/Effect";
import * as Fiber from "effect/Fiber";
import type * as ManagedRuntime from "effect/ManagedRuntime";
import * as Option from "effect/Option";
import * as Stream from "effect/Stream";
import * as SubscriptionRef from "effect/SubscriptionRef";

import { readSession, SessionRefused } from "./sessionRead.ts";

/** How long an upload's bytes may take before it counts as failed, as on the desktop. */
const UPLOAD_TIMEOUT_MS = 5 * 60_000;

/** Send a file's bytes to an address an MC signed, which is its own authorization. */
export async function uploadToMc(address: URL, bytes: Uint8Array, mimeType: string): Promise<void> {
  const response = await fetch(address, {
    method: "POST",
    headers: { "content-type": mimeType },
    body: bytes as Uint8Array<ArrayBuffer>,
    signal: AbortSignal.timeout(UPLOAD_TIMEOUT_MS),
  });
  if (response.ok) return;
  const reason = await readRefusalText(response, REFUSAL_BODY_MS);
  throw new Error(reason || `The MC refused the upload (${response.status}).`);
}

/** The most of a refusal's text that is read and shown, in bytes. */
const REFUSAL_TEXT_BYTES = 500;

/**
 * What a refusal says in plain text, on one line and no longer than its limit; "" for a
 * page (a proxy's, not the MC's) and for one that says nothing within `ms`.
 */
export async function readRefusalText(response: Response, ms: number): Promise<string> {
  if (response.headers.get("content-type")?.includes("html")) return "";
  const reader = response.body?.getReader();
  if (!reader) return "";
  const giveUp = () => void reader.cancel().catch(() => {});
  const timer = setTimeout(giveUp, ms);
  const text = new Uint8Array(REFUSAL_TEXT_BYTES);
  let length = 0;
  try {
    while (length < text.length) {
      const { done, value } = await reader.read();
      if (done) break;
      const taken = value.subarray(0, text.length - length);
      text.set(taken, length);
      length += taken.length;
    }
  } catch {
    // What arrived before the body broke off still says something.
  } finally {
    clearTimeout(timer);
    giveUp();
  }
  // A letter cut in two at the limit is left out.
  const said = new TextDecoder().decode(text.subarray(0, length), { stream: true });
  return said.replace(/\s+/g, " ").trim();
}

/** What the limits page pools: this machine's providers and the hubs it reads. */
export interface UsageLimitsSnapshot {
  readonly providers: ReadonlyArray<ServerProvider>;
  readonly sources: UsageLimitSourceSnapshots;
}

export interface TuiSettingsClient {
  /**
   * Run an MC method (`scheduledTasks.upsert`, `server.signalProcess`,
   * `hal-c2.readSettings`, …) on the MC serving `environmentId`, this machine's
   * when omitted. Rejects with the MC's message.
   */
  readonly mcCall: <T = unknown>(
    method: string,
    payload: unknown,
    environmentId?: string,
  ) => Promise<T>;
  /**
   * `mcCall` for a read a page shows as loading: without a connection, or when it is lost
   * before the answer, the read waits for the next one instead of failing.
   */
  readonly mcRead: <T = unknown>(
    method: string,
    payload: unknown,
    environmentId?: string,
  ) => Promise<T>;
  /**
   * What a cluster member's server can do now (`capabilities` of its descriptor), which the
   * cluster's status does not say. Rejects when that machine is out of reach.
   */
  readonly readCapabilities: (environmentId: string) => Promise<Readonly<Record<string, unknown>>>;
  /** Send a file to an upload address the MC signed (`attachments.createUploadUrl`). */
  readonly uploadToMc: (relativeUrl: string, bytes: Uint8Array, mimeType: string) => Promise<void>;
  /**
   * What this client's session may do, from `/api/auth/session`: its effective
   * `permissions` (legacy parents with the scopes split from them), else the
   * granted `scopes` an older MC lists, or null when the MC lists neither or is
   * not reachable yet. A slow MC is asked again with longer waits
   * (`readSession`); one that refuses, or is still silent after the last,
   * rejects with the reason to show.
   */
  readonly getSessionScopes?: () => Promise<ReadonlyArray<string> | null>;
  /**
   * A machine's scheduled tasks: the whole list now and after every change
   * (`environmentId` as for `subscribeStoreSpace`).
   */
  readonly subscribeScheduledTasks: (
    onTasks: (tasks: ReadonlyArray<ScheduledTask>) => void,
    environmentId?: string,
  ) => () => void;
  /**
   * This machine's server settings: as they are on each (re)connection, then
   * whenever any client changes them. The same stream carries its provider entries.
   */
  readonly subscribeServerSettings: (
    onSettings: (settings: ServerSettings) => void,
    onProviders?: (providers: ReadonlyArray<ServerProvider>) => void,
  ) => () => void;
  /**
   * The user's keybindings: as they are on each (re)connection, then whenever any client
   * changes them. `keybindingRules` are the rules the user saved, which the machines of a
   * cluster share; `keybindings` holds the desktop's defaults too. Absent on a client of
   * its own making (a test's), which has none.
   */
  readonly subscribeKeybindings?: (
    onKeybindings: (config: Pick<ServerConfig, "keybindings" | "keybindingRules">) => void,
  ) => () => void;
  /**
   * The themes this machine publishes (its `themes` folder): the whole set on
   * each (re)connection, then whenever a file is added, changed or removed.
   * The same stream carries the settings naming its default theme.
   */
  readonly subscribeEnvironmentThemes: (
    onThemes: (themes: ReadonlyArray<EnvironmentTheme>) => void,
    onSettings: (settings: ServerSettings) => void,
  ) => () => void;
  /**
   * A machine's providers and usage hubs (this one's when omitted, else a cluster
   * member's), now and whenever either changes.
   * The MC reads its hubs only for clients that follow them, so unsubscribe on leaving.
   */
  readonly subscribeUsageLimits: (
    onSnapshot: (snapshot: UsageLimitsSnapshot) => void,
    environmentId?: string,
  ) => () => void;
  /**
   * A machine's provider entries (`getServerConfig().providers`; `environmentId` as for
   * `subscribeUsageLimits`): as they are on each (re)connection, then whenever one changes,
   * as while it reads its secrets or is being updated.
   */
  readonly subscribeProviders?: (
    onProviders: (providers: ReadonlyArray<ServerProvider>) => void,
    environmentId?: string,
  ) => () => void;
  /**
   * A machine's config each time its MC sends it whole (`environmentId` as for
   * `subscribeUsageLimits`): on each (re)connection, and when a fact in it that has no event
   * of its own changes, as a drive falling low (`lowDrives`).
   */
  readonly subscribeConfig?: (
    onConfig: (config: ServerConfig) => void,
    environmentId?: string,
  ) => () => void;
  /**
   * This machine's pairing links and paired clients: a snapshot, then each
   * change. `onError` gets the MC's refusal (a session that may not read access).
   */
  readonly subscribeAuthAccess: (
    onEvent: (event: AuthAccessStreamEvent) => void,
    onError?: (message: string) => void,
  ) => () => void;
  /**
   * The OpenShell operation this machine's Settings runs (`server.runOpenShellOperation`),
   * or ran last: at once, then on every step and its outcome, whichever device ran it.
   */
  readonly subscribeOpenShellOperation: (
    onState: (state: OpenShellOperationState) => void,
  ) => () => void;
  /** This machine's resource monitor: a snapshot every few seconds while subscribed. */
  readonly subscribeResourceTelemetry: (
    onSnapshot: (snapshot: ResourceTelemetrySnapshot) => void,
  ) => () => void;
  /**
   * One of a machine's MC entity streams (`spaces`, `space:<id>`, `flows`): a snapshot,
   * then each event, and a fresh snapshot after a reconnection. `environmentId` as for
   * `subscribeStoreSpace`. `onError` gets the MC's refusal, after which nothing more
   * arrives; a member the MC loses answers `MC unavailable: …`.
   */
  readonly subscribeMcStream: (
    stream: string,
    onFrame: (frame: EntityStreamFrame) => void,
    onError?: (message: string) => void,
    environmentId?: string,
  ) => () => void;
  /**
   * A machine's store size and the space it could reclaim (null for a
   * development store): now, then whenever it changes. `environmentId` is a
   * member of this MC's cluster, this machine when omitted; a machine the
   * cluster does not serve sends nothing.
   */
  readonly subscribeStoreSpace: (
    onStatus: (status: StoreSpaceStatus | null) => void,
    environmentId?: string,
  ) => () => void;
  /** This machine's AWS connections: the status now and on every change (a sign-in's code too). */
  readonly subscribeAws: (onStatus: (status: AwsStatus) => void) => () => void;
  /**
   * A machine's plugins (`environmentId` as for `subscribeStoreSpace`): the whole
   * list now, then again on every change.
   */
  readonly subscribePlugins: (
    onPlugins: (plugins: ReadonlyArray<PluginEntry>) => void,
    environmentId?: string,
  ) => () => void;
  /** What plugin `id` on a machine last published on `topic` (null before it has), then each new value. */
  readonly subscribePluginTopic: (
    id: string,
    topic: string,
    onValue: (value: unknown) => void,
    environmentId?: string,
  ) => () => void;
  /**
   * Puts this client on a page of a Space until the returned function is called, and
   * says who else is on it: at once, on every change, and anew after a reconnection.
   * An MC that cannot say makes that nobody, and is asked again each second.
   */
  readonly subscribeSpacePresence: (
    spaceId: SpaceId,
    pageId: SpacePageId,
    onViewers: (viewers: ReadonlyArray<SpacePresenceViewer>) => void,
  ) => () => void;
  /**
   * Where a provider instance's sign-in stands (`provider.auth.start` began it): at once,
   * then on every change. The MC says what the user is to do and, last, what signing in
   * means for them (`message`).
   */
  readonly subscribeProviderAuth: (
    instanceId: string,
    onState: (state: ProviderAuthState) => void,
  ) => () => void;
  /** Where the install of the runtime an instance's MC manages stands: at once, then on every change. */
  readonly subscribeProviderInstall: (
    instanceId: string,
    onState: (state: ProviderInstallState) => void,
  ) => () => void;
}

/** The first wait before a cluster member that could not be reached is tried again. */
const MEMBER_RETRY = "1 second";

/** How long a refusal's body is waited on for its reason, in ms. */
const REFUSAL_BODY_MS = 2_000;

/** The response's JSON body, or null if it is not JSON or does not finish within `ms` or `signal`. */
export function readBodyWithin(
  response: Response,
  ms: number,
  signal?: AbortSignal,
): Promise<unknown> {
  return new Promise((resolve) => {
    const finish = (value: unknown) => {
      clearTimeout(timer);
      signal?.removeEventListener("abort", giveUp);
      resolve(value);
    };
    const giveUp = () => {
      finish(null);
      void response.body?.cancel().catch(() => {});
    };
    const timer = setTimeout(giveUp, ms);
    if (signal?.aborted) return giveUp();
    signal?.addEventListener("abort", giveUp, { once: true });
    response.json().then(finish, () => finish(null));
  });
}

export function makeTuiSettingsClient(
  runtime: ManagedRuntime.ManagedRuntime<EnvironmentSupervisor, never>,
  origin: () => string = () => "",
): TuiSettingsClient {
  const drain = <A>(stream: Stream.Stream<A, unknown, EnvironmentSupervisor>): (() => void) => {
    const fiber = runtime.runFork(Stream.runDrain(stream));
    return () => {
      runtime.runFork(Fiber.interrupt(fiber));
    };
  };
  // What `follow` streams from a machine (this one when omitted, else a cluster member
  // over this socket), anew from its first answer after each reconnection. A member that
  // cannot be reached sends nothing, and is tried again for as long as it is followed.
  const onMachine = <A, E = never>(
    environmentId: string | undefined,
    follow: (session: RpcSession) => Stream.Stream<A, E>,
  ): Stream.Stream<A, E, EnvironmentSupervisor> =>
    Stream.unwrap(
      Effect.gen(function* () {
        const supervisor = yield* EnvironmentSupervisor;
        const here = supervisor.target.environmentId;
        const target = environmentId ?? here;
        return SubscriptionRef.changes(supervisor.session).pipe(
          Stream.switchMap(
            Option.match({
              onNone: () => Stream.empty,
              onSome: (session: RpcSession) =>
                Stream.unwrap(
                  (target === here
                    ? Effect.succeed(session)
                    : session.forEnvironment === undefined
                      ? Effect.fail(new Error("Not in this cluster."))
                      : retryWithBackoff(MEMBER_RETRY, () => session.forEnvironment!(target))
                  ).pipe(
                    Effect.map(follow),
                    Effect.orElseSucceed(() => Stream.empty),
                  ),
                ),
            }),
          ),
        );
      }),
    );
  const configEvents = (environmentId: string | undefined) =>
    environmentId === undefined
      ? subscribe(WS_METHODS.subscribeServerConfig, {})
      : onMachine(environmentId, (session) =>
          session.subscribeServerConfig({}).pipe(Stream.catchCause(() => Stream.empty)),
        );
  const callMc = <T>(method: string, payload: unknown, environmentId?: string) =>
    Effect.gen(function* () {
      const supervisor = yield* EnvironmentSupervisor;
      const session = yield* SubscriptionRef.get(supervisor.session);
      if (Option.isNone(session)) {
        return yield* new EnvironmentRpcUnavailableError({
          environmentId: supervisor.target.environmentId,
          message: `${supervisor.target.label} is not connected.`,
        });
      }
      const call = session.value.callEnvironment;
      if (!call) {
        return yield* Effect.fail(new Error("This server cannot be changed from here."));
      }
      return (yield* call(environmentId ?? supervisor.target.environmentId, method, payload)) as T;
    });
  return {
    mcCall: (method, payload, environmentId) =>
      runtime.runPromise(callMc(method, payload, environmentId)),
    mcRead: (method, payload, environmentId) =>
      runtime.runPromise(readAcrossDrops(callMc(method, payload, environmentId))),
    getSessionScopes: async () => {
      const prepared = await runtime.runPromise(
        Effect.gen(function* () {
          const supervisor = yield* EnvironmentSupervisor;
          return yield* SubscriptionRef.get(supervisor.prepared);
        }),
      );
      const baseUrl = Option.isSome(prepared) ? prepared.value.httpBaseUrl : origin();
      if (!baseUrl) return null;
      const auth = Option.isSome(prepared) ? prepared.value.httpAuthorization : null;
      // Without a DPoP proof signer here, querying `/api/auth/session` would
      // look unauthenticated; let the MC enforce scopes on the RPC itself.
      if (auth?._tag === "Dpop") return null;
      const headers: Record<string, string> = { accept: "application/json" };
      if (auth?._tag === "Bearer" && auth.token.length > 0) {
        headers.authorization = `Bearer ${auth.token}`;
      }
      return readSession(async (signal) => {
        // A request that fails without an answer is asked again by `readSession`.
        const response = await fetch(new URL("/api/auth/session", baseUrl), { headers, signal });
        type Body = {
          authenticated?: unknown;
          scopes?: unknown;
          permissions?: unknown;
          message?: unknown;
          error?: unknown;
        };
        if (!response.ok) {
          const body = (await readBodyWithin(response, REFUSAL_BODY_MS, signal)) as Body | null;
          const reason = body?.message ?? body?.error;
          throw new SessionRefused(typeof reason === "string" ? reason : response.statusText);
        }
        const body = (await response.json().catch(() => null)) as Body | null;
        if (!body || typeof body !== "object") return null;
        if (body.authenticated === false) return [];
        const listed = Array.isArray(body.permissions) ? body.permissions : body.scopes;
        if (!Array.isArray(listed)) return null;
        return listed.filter((scope): scope is string => typeof scope === "string");
      });
    },
    // Its config comes with a session of its own, so each read is what the machine says now.
    readCapabilities: (environmentId) =>
      runtime.runPromise(
        Effect.gen(function* () {
          const supervisor = yield* EnvironmentSupervisor;
          const home = Option.getOrNull(yield* SubscriptionRef.get(supervisor.session));
          if (!home?.forEnvironment) {
            return yield* Effect.fail(new Error(`${supervisor.target.label} is not connected.`));
          }
          const member = yield* home
            .forEnvironment(environmentId)
            .pipe(Effect.raceFirst(home.closed));
          return (yield* member.initialConfig).environment.capabilities;
        }),
      ),
    uploadToMc: (relativeUrl, bytes, mimeType) =>
      uploadToMc(new URL(relativeUrl, origin() || undefined), bytes, mimeType),
    subscribeScheduledTasks: (onTasks, environmentId) =>
      drain(
        (environmentId === undefined
          ? subscribe(WS_METHODS.scheduledTasksSubscribe, {})
          : onMachine(environmentId, (member) =>
              member.client[WS_METHODS.scheduledTasksSubscribe]({}).pipe(
                Stream.catchCause(() => Stream.empty),
              ),
            )
        ).pipe(Stream.tap((result) => Effect.sync(() => onTasks(result.tasks)))),
      ),
    subscribeServerSettings: (onSettings, onProviders) =>
      drain(
        // `subscribe` follows the supervisor's session, so a new connection starts on its snapshot.
        subscribe(WS_METHODS.subscribeServerConfig, {}).pipe(
          Stream.tap((event) =>
            Effect.sync(() => {
              if (event.type === "snapshot") {
                onSettings(event.config.settings);
                onProviders?.(event.config.providers);
              }
              if (event.type === "settingsUpdated") onSettings(event.payload.settings);
              if (event.type === "providerStatuses") onProviders?.(event.payload.providers);
            }),
          ),
        ),
      ),
    subscribeKeybindings: (onKeybindings) =>
      drain(
        subscribe(WS_METHODS.subscribeServerConfig, {}).pipe(
          Stream.tap((event) =>
            Effect.sync(() => {
              if (event.type === "snapshot") onKeybindings(event.config);
              if (event.type === "keybindingsUpdated") onKeybindings(event.payload);
            }),
          ),
        ),
      ),
    subscribeEnvironmentThemes: (onThemes, onSettings) =>
      drain(
        Stream.unwrap(
          Effect.gen(function* () {
            const supervisor = yield* EnvironmentSupervisor;
            return SubscriptionRef.changes(supervisor.session);
          }),
        ).pipe(
          // A new connection has a new session: its config stream sends the set again.
          Stream.switchMap((session) =>
            Option.isNone(session)
              ? Stream.empty
              : session.value
                  .subscribeServerConfig({ environmentThemes: true })
                  .pipe(Stream.catchCause(() => Stream.empty)),
          ),
          Stream.tap((event) =>
            Effect.sync(() => {
              if (event.type === "environmentThemesUpdated") onThemes(event.payload.themes);
              if (event.type === "snapshot") onSettings(event.config.settings);
              if (event.type === "settingsUpdated") onSettings(event.payload.settings);
              // An MC from before published themes never sends them: it offers none.
              if (
                event.type === "snapshot" &&
                !event.config.environment.capabilities.environmentThemes
              )
                onThemes([]);
            }),
          ),
        ),
      ),
    subscribeUsageLimits: (onSnapshot, environmentId) => {
      let snapshot: UsageLimitsSnapshot = { providers: [], sources: [] };
      const emit = (next: Partial<UsageLimitsSnapshot>) =>
        Effect.sync(() => {
          snapshot = { ...snapshot, ...next };
          onSnapshot(snapshot);
        });
      return drain(
        // A new connection has a new session: follow its config in place of the old one's.
        onMachine(environmentId, (session) =>
          session
            .subscribeServerConfig({ usageLimitSources: true })
            .pipe(Stream.catchCause(() => Stream.empty)),
        ).pipe(
          Stream.tap((event) => {
            if (event.type === "snapshot") return emit({ providers: event.config.providers });
            if (event.type === "providerStatuses") {
              return emit({ providers: event.payload.providers });
            }
            if (event.type === "usageLimitSourcesUpdated") {
              return emit({ sources: event.payload.sources });
            }
            return Effect.void;
          }),
        ),
      );
    },
    subscribeConfig: (onConfig, environmentId) =>
      drain(
        configEvents(environmentId).pipe(
          Stream.tap((event) =>
            Effect.sync(() => {
              if (event.type === "snapshot") onConfig(event.config);
            }),
          ),
        ),
      ),
    subscribeProviders: (onProviders, environmentId) =>
      drain(
        configEvents(environmentId).pipe(
          Stream.tap((event) =>
            Effect.sync(() => {
              if (event.type === "snapshot") onProviders(event.config.providers);
              if (event.type === "providerStatuses") onProviders(event.payload.providers);
            }),
          ),
        ),
      ),
    subscribeAuthAccess: (onEvent, onError) =>
      drain(
        subscribe(WS_METHODS.subscribeAuthAccess, {}).pipe(
          Stream.tap((event) => Effect.sync(() => onEvent(event))),
          Stream.catchCause((cause) =>
            Stream.fromEffect(Effect.sync(() => onError?.(String(Cause.squash(cause))))),
          ),
        ),
      ),
    subscribeOpenShellOperation: (onState) =>
      drain(
        subscribe(WS_METHODS.serverSubscribeOpenShellOperation, {}).pipe(
          Stream.tap((state) => Effect.sync(() => onState(state))),
        ),
      ),
    subscribeResourceTelemetry: (onSnapshot) =>
      drain(
        subscribe(WS_METHODS.subscribeResourceTelemetry, {}).pipe(
          Stream.tap((snapshot) => Effect.sync(() => onSnapshot(snapshot))),
        ),
      ),
    subscribeStoreSpace: (onStatus, environmentId) =>
      drain(
        onMachine(environmentId, (member) => member.subscribeStoreSpace?.() ?? Stream.empty).pipe(
          Stream.tap((status) => Effect.sync(() => onStatus(status))),
        ),
      ),
    subscribeAws: (onStatus) =>
      drain(
        onMachine(undefined, (member) => member.subscribeAws?.() ?? Stream.empty).pipe(
          Stream.tap((status) => Effect.sync(() => onStatus(status))),
        ),
      ),
    subscribePlugins: (onPlugins, environmentId) =>
      drain(
        onMachine(environmentId, (member) => member.subscribePlugins?.() ?? Stream.empty).pipe(
          Stream.tap((plugins) => Effect.sync(() => onPlugins(plugins))),
        ),
      ),
    subscribePluginTopic: (id, topic, onValue, environmentId) =>
      drain(
        onMachine(
          environmentId,
          (member) => member.subscribePluginTopic?.(id, topic) ?? Stream.empty,
        ).pipe(Stream.tap((value) => Effect.sync(() => onValue(value)))),
      ),
    subscribeSpacePresence: (spaceId, pageId, onViewers) =>
      drain(
        subscribe(
          WS_METHODS.subscribeSpacePresence,
          { spaceId, pageId },
          {
            onExpectedFailure: () => Effect.sync(() => onViewers([])),
            retryExpectedFailureAfter: "1 second",
          },
        ).pipe(Stream.tap((event) => Effect.sync(() => onViewers(event.viewers)))),
      ),
    subscribeProviderAuth: (instanceId, onState) =>
      drain(
        subscribe(
          WS_METHODS.providerAuthSubscribe,
          { instanceId: instanceId as ProviderInstanceId },
          { onExpectedFailure: () => Effect.void },
        ).pipe(Stream.tap((state) => Effect.sync(() => onState(state)))),
      ),
    subscribeProviderInstall: (instanceId, onState) =>
      drain(
        subscribe(
          WS_METHODS.providerInstallSubscribe,
          { instanceId: instanceId as ProviderInstanceId },
          { onExpectedFailure: () => Effect.void },
        ).pipe(Stream.tap((state) => Effect.sync(() => onState(state)))),
      ),
    subscribeMcStream: (stream, onFrame, onError, environmentId) =>
      drain(
        onMachine(
          environmentId,
          (session) => session.subscribeStream?.(stream) ?? Stream.empty,
        ).pipe(
          Stream.tap((frame) => Effect.sync(() => onFrame(frame))),
          Stream.catchCause((cause) =>
            Stream.fromEffect(
              Effect.sync(() => {
                const error = Cause.squash(cause);
                onError?.(error instanceof Error ? error.message : String(error));
              }),
            ),
          ),
        ),
      ),
  };
}
