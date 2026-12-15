// The MC behind the settings pages, faked: the methods `TuiSettingsClient`
// reaches by their wire names (`scheduledTasks.upsert`, `server.signalProcess`,
// `hal-c2.readSettings`, …), answered by handlers a step installs with `on`.
// Like the fake MC of launch.feature, a method nobody answers is refused as
// unsupported. Every call is kept in `calls` with the environment it addressed.
import type {
  AuthAccessStreamEvent,
  OpenShellOperationState,
  ResourceTelemetrySnapshot,
  ScheduledTask,
  ServerSettings,
  SpacePresenceViewer,
  StoreSpaceStatus,
} from "@hal-c2/contracts";

import type { EntityStreamFrame } from "@hal-c2/client-runtime/state/stream-entities";

import type { TuiSettingsClient, UsageLimitsSnapshot } from "../../src/settingsClient.ts";

export interface FakeMcCall {
  readonly method: string;
  readonly payload: unknown;
  /** The environment addressed; undefined is the MC the terminal is connected to. */
  readonly environmentId: string | undefined;
}

export type FakeMcHandler = (payload: any, environmentId: string | undefined) => unknown;

export interface FakeSettingsMc {
  readonly client: TuiSettingsClient;
  readonly calls: FakeMcCall[];
  /** Answer `method` (a returned promise is awaited; a throw is the MC's refusal). */
  readonly on: (method: string, handler: FakeMcHandler) => void;
  readonly callsTo: (method: string) => FakeMcCall[];
  /** Scopes `/api/auth/session` reports for this session (null: MC omits scopes). */
  sessionScopes: ReadonlyArray<string> | null;
  /** Push this machine's scheduled tasks to whoever watches them. */
  readonly emitScheduledTasks: (tasks: ReadonlyArray<ScheduledTask>) => void;
  /** Called when the client starts watching scheduled tasks. */
  onScheduledTasksSubscribe: (() => void) | null;
  readonly emitTelemetry: (snapshot: ResourceTelemetrySnapshot) => void;
  /** The OpenShell operation running or last run; set it, then `emitOpenShellOperation`. */
  openShellOperation: OpenShellOperationState;
  /** Tell whoever follows the OpenShell operation what `openShellOperation` holds now. */
  readonly emitOpenShellOperation: () => void;
  /** How many clients watch the resource monitor right now. */
  readonly telemetryWatchers: () => number;
  onTelemetrySubscribe: (() => void) | null;
  /** This machine's providers and hubs, as its config says; set them, then `emitUsageLimits`. */
  usageLimits: UsageLimitsSnapshot;
  /** Tell whoever follows limits what `usageLimits` holds now. */
  readonly emitUsageLimits: () => void;
  /** How many clients follow limits right now. */
  readonly usageLimitWatchers: () => number;
  /** Push the MC's settings to whoever follows them, as when another client changes them. */
  readonly emitServerSettings: (settings: ServerSettings) => void;
  /** Tell whoever follows the access list (pairing links, paired clients) what changed. */
  readonly emitAuthAccess: (event: AuthAccessStreamEvent) => void;
  /** Called when a client starts following the access list (send it the snapshot). */
  onAuthAccessSubscribe: (() => void) | null;
  readonly authAccessWatchers: () => number;
  /**
   * Each machine's store status ("" is this machine's); a machine with none
   * sends nothing. Set one, then `emitStoreSpace`.
   */
  readonly storeSpace: Map<string, StoreSpaceStatus | null>;
  /** Tell whoever follows a machine's store ("" is this one) what `storeSpace` holds now. */
  readonly emitStoreSpace: (environmentId: string) => void;
  /** How many follow the stores right now, by machine ("" is this one). */
  readonly storeSpaceWatchers: () => ReadonlyArray<string>;
  /** Serves `subscribeSpacePresence`: returns the leaving of the page. Unset, nobody else is on it. */
  presence:
    | ((
        pageId: string,
        onViewers: (viewers: ReadonlyArray<SpacePresenceViewer>) => void,
      ) => () => void)
    | null;
  /**
   * Serves `subscribeMcStream` (a Space's stream, the Spaces index): returns the
   * unsubscribe. Unset, a stream sends nothing.
   */
  streams:
    | ((
        stream: string,
        onFrame: (frame: EntityStreamFrame) => void,
        onError?: (message: string) => void,
      ) => () => void)
    | null;
}

export function fakeSettingsMc(): FakeSettingsMc {
  const handlers = new Map<string, FakeMcHandler>([["hal-c2.environmentLinks", () => []]]);
  const calls: FakeMcCall[] = [];
  const taskWatchers = new Set<(tasks: ReadonlyArray<ScheduledTask>) => void>();
  const telemetryWatchers = new Set<(snapshot: ResourceTelemetrySnapshot) => void>();
  const limitWatchers = new Set<(snapshot: UsageLimitsSnapshot) => void>();
  const accessWatchers = new Set<(event: AuthAccessStreamEvent) => void>();
  const settingsWatchers = new Set<(settings: ServerSettings) => void>();
  const openShellWatchers = new Set<(state: OpenShellOperationState) => void>();
  const storeWatchers = new Set<{
    readonly environmentId: string;
    readonly onStatus: (status: StoreSpaceStatus | null) => void;
  }>();
  const fake: FakeSettingsMc = {
    storeSpace: new Map(),
    emitStoreSpace: (environmentId) => {
      if (!fake.storeSpace.has(environmentId)) return;
      for (const watcher of storeWatchers)
        if (watcher.environmentId === environmentId)
          watcher.onStatus(fake.storeSpace.get(environmentId) ?? null);
    },
    storeSpaceWatchers: () => [...storeWatchers].map((watcher) => watcher.environmentId),
    emitServerSettings: (settings) => {
      for (const watcher of settingsWatchers) watcher(settings);
    },
    emitAuthAccess: (event) => {
      for (const watcher of accessWatchers) watcher(event);
    },
    onAuthAccessSubscribe: null,
    authAccessWatchers: () => accessWatchers.size,
    usageLimits: { providers: [], sources: [] },
    emitUsageLimits: () => {
      for (const watcher of limitWatchers) watcher(fake.usageLimits);
    },
    usageLimitWatchers: () => limitWatchers.size,
    calls,
    on: (method, handler) => {
      handlers.set(method, handler);
    },
    callsTo: (method) => calls.filter((call) => call.method === method),
    sessionScopes: [
      "orchestration:read",
      "orchestration:operate",
      "access:write",
      "terminal:operate",
    ],
    emitScheduledTasks: (tasks) => {
      for (const watcher of taskWatchers) watcher(tasks);
    },
    onScheduledTasksSubscribe: null,
    emitTelemetry: (snapshot) => {
      for (const watcher of telemetryWatchers) watcher(snapshot);
    },
    telemetryWatchers: () => telemetryWatchers.size,
    onTelemetrySubscribe: null,
    openShellOperation: { operation: null, run: 0, running: false, steps: [], result: null },
    emitOpenShellOperation: () => {
      for (const watcher of openShellWatchers) watcher(fake.openShellOperation);
    },
    presence: null,
    streams: null,
    client: {
      mcCall: async <T>(method: string, payload: unknown, environmentId?: string) => {
        calls.push({ method, payload, environmentId });
        const handler = handlers.get(method);
        if (!handler) throw new Error("unsupported");
        return (await handler(payload, environmentId)) as T;
      },
      getSessionScopes: async () => fake.sessionScopes,
      // An upload is a call as far as a fake MC goes; `upload` answers it if it keeps the bytes.
      uploadToMc: async (relativeUrl, bytes, mimeType) => {
        calls.push({
          method: "upload",
          payload: { relativeUrl, mimeType },
          environmentId: undefined,
        });
        const handler = handlers.get("upload");
        if (!handler) throw new Error("unsupported");
        await handler({ relativeUrl, bytes, mimeType }, undefined);
      },
      subscribeScheduledTasks: (onTasks) => {
        taskWatchers.add(onTasks);
        fake.onScheduledTasksSubscribe?.();
        return () => {
          taskWatchers.delete(onTasks);
        };
      },
      // Nothing at once: the host reads the settings with `getServerConfig`, which steps fake.
      subscribeServerSettings: (onSettings) => {
        settingsWatchers.add(onSettings);
        return () => {
          settingsWatchers.delete(onSettings);
        };
      },
      // Like the config stream, a subscriber gets the current state at once.
      subscribeUsageLimits: (onSnapshot) => {
        limitWatchers.add(onSnapshot);
        onSnapshot(fake.usageLimits);
        return () => {
          limitWatchers.delete(onSnapshot);
        };
      },
      subscribeAuthAccess: (onEvent) => {
        accessWatchers.add(onEvent);
        fake.onAuthAccessSubscribe?.();
        return () => {
          accessWatchers.delete(onEvent);
        };
      },
      // Like the openShell shape, a subscriber gets the operation at once.
      subscribeOpenShellOperation: (onState) => {
        openShellWatchers.add(onState);
        onState(fake.openShellOperation);
        return () => {
          openShellWatchers.delete(onState);
        };
      },
      subscribeResourceTelemetry: (onSnapshot) => {
        telemetryWatchers.add(onSnapshot);
        fake.onTelemetrySubscribe?.();
        return () => {
          telemetryWatchers.delete(onSnapshot);
        };
      },
      subscribeMcStream: (stream, onFrame, onError) =>
        fake.streams?.(stream, onFrame, onError) ?? (() => {}),
      subscribeStoreSpace: (onStatus, environmentId) => {
        const watcher = { environmentId: environmentId ?? "", onStatus };
        storeWatchers.add(watcher);
        if (fake.storeSpace.has(watcher.environmentId))
          onStatus(fake.storeSpace.get(watcher.environmentId) ?? null);
        return () => {
          storeWatchers.delete(watcher);
        };
      },
      subscribeSpacePresence: (_spaceId, pageId, onViewers) =>
        fake.presence?.(pageId, onViewers) ?? (() => {}),
    },
  };
  return fake;
}
