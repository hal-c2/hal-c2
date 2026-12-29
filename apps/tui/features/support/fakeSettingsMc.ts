// The MC behind the settings pages, faked: the methods `TuiSettingsClient`
// reaches by their wire names (`scheduledTasks.upsert`, `server.signalProcess`,
// `hal-c2.readSettings`, …), answered by handlers a step installs with `on`.
// Like the fake MC of launch.feature, a method nobody answers is refused as
// unsupported. Every call is kept in `calls` with the environment it addressed.
import type {
  AuthAccessStreamEvent,
  AwsStatus,
  EnvironmentTheme,
  LowDrive,
  OpenShellOperationState,
  ResourceTelemetrySnapshot,
  ProviderAuthState,
  ProviderInstallState,
  SavedKeybindingRule,
  ScheduledTask,
  ServerSettings,
  SpacePresenceViewer,
  StoreSpaceStatus,
} from "@hal-c2/contracts";

import {
  compileResolvedKeybindingsConfig,
  mergeWithDefaultKeybindings,
} from "@hal-c2/shared/keybindings";
import type { EntityStreamFrame } from "@hal-c2/client-runtime/state/stream-entities";

import type { TuiSettingsClient, UsageLimitsSnapshot } from "../../src/settingsClient.ts";
import { readSession, SessionRefused, type SessionTimers } from "../../src/sessionRead.ts";

export interface FakeMcCall {
  readonly method: string;
  readonly payload: unknown;
  /** The environment addressed; undefined is the MC the terminal is connected to. */
  readonly environmentId: string | undefined;
}

export type FakeMcHandler = (payload: any, environmentId: string | undefined) => unknown;

type Capabilities = Readonly<Record<string, unknown>>;

export interface FakeSettingsMc {
  readonly client: TuiSettingsClient;
  readonly calls: FakeMcCall[];
  /** Answer `method` (a returned promise is awaited; a throw is the MC's refusal). */
  readonly on: (method: string, handler: FakeMcHandler) => void;
  readonly callsTo: (method: string) => FakeMcCall[];
  /**
   * Holds the reply to the next call of `method` (whose payload `when` accepts) once the
   * handler has run, so a step can act while a save or read is in flight. `arrived` settles
   * when that call is held; `release` answers it, or fails it with `error`. Not a sleep:
   * await `arrived`, act, then `release`.
   */
  readonly hold: (
    method: string,
    when?: (payload: any) => boolean,
  ) => { arrived: Promise<void>; release: (error?: Error) => void };
  /** Scopes `/api/auth/session` reports for this session (null: MC omits scopes). */
  sessionScopes: ReadonlyArray<string> | null;
  /**
   * How `/api/auth/session` answers, read through the client's own retries
   * (`readSession`): at once by default. `hold` keeps each ask out until
   * `answerSessions`; `refusal` is the MC's reason for refusing; `timers` is
   * the clock the client waits on (the real one when null).
   */
  readonly session: {
    hold: boolean;
    refusal: string | null;
    timers: SessionTimers | null;
    /** How many times the client asked. */
    asked: number;
  };
  /** Answer the asks `hold` kept out (the first `count`, else all), as the MC would now. */
  readonly answerSessions: (count?: number) => void;
  /** Push a machine's scheduled tasks (this one's when no environment) to whoever watches them. */
  readonly emitScheduledTasks: (
    tasks: ReadonlyArray<ScheduledTask>,
    environmentId?: string,
  ) => void;
  /** Called when the client starts watching a machine's scheduled tasks. */
  onScheduledTasksSubscribe: ((environmentId: string | undefined) => void) | null;
  /** How many clients watch a machine's scheduled tasks right now. */
  readonly scheduledTaskWatchers: (environmentId?: string) => number;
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
  /** The other machines' providers and hubs, by environment; one with none sends nothing. */
  readonly memberLimits: Map<string, UsageLimitsSnapshot>;
  /** How many follow limits right now, on every machine. */
  readonly usageLimitWatchers: () => number;
  /** The themes this machine publishes; set them, then `emitEnvironmentThemes`. */
  environmentThemes: ReadonlyArray<EnvironmentTheme>;
  /** The shortcuts the user saved on the MC, as any client saved them. */
  keybindingRules: ReadonlyArray<SavedKeybindingRule>;
  /** Shortcuts as the MC resolves them, beside those of `keybindingRules`. */
  resolvedKeybindings: ReadonlyArray<unknown>;
  /** Tell whoever follows the shortcuts what `keybindingRules` holds now. */
  readonly emitKeybindings: () => void;
  /** Tell whoever follows the published themes what `environmentThemes` holds now. */
  readonly emitEnvironmentThemes: () => void;
  /** The settings last pushed, which a new theme subscriber starts from. */
  serverSettings: ServerSettings | null;
  /** Push the MC's settings to whoever follows them, as when another client changes them. */
  readonly emitServerSettings: (settings: ServerSettings) => void;
  /** Push a machine's provider entries (this one's) to whoever follows them (`subscribeProviders`). */
  readonly emitProviders: (providers: ReadonlyArray<unknown>, environmentId?: string) => void;
  /** What a follower of another machine's entries is told at once; one with none sends nothing. */
  readonly memberProviders: Map<string, ReadonlyArray<unknown>>;
  /**
   * What each machine's config says of itself ("" is this machine's); one with none sends
   * nothing. Set it, then `emitConfig`.
   */
  readonly configs: Map<string, FakeConfig>;
  /** Send a machine's config ("" is this one's) to whoever follows it (`subscribeConfig`). */
  readonly emitConfig: (environmentId: string) => void;
  /** How many follow a machine's config right now ("" is this one's). */
  readonly configWatchers: (environmentId: string) => number;
  /** The AWS connections as the MC holds them; set them, then `emitAws`. */
  aws: AwsStatus;
  /** Tell whoever follows the AWS connections what `aws` holds now. */
  readonly emitAws: () => void;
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
  /** What a cluster member's descriptor says its server can do; null while it is out of reach. */
  capabilitiesOf: (environmentId: string) => Capabilities | null | Promise<Capabilities | null>;
  /**
   * Each machine's plugins ("" is this machine's); null sends nothing (a machine that is
   * offline). Change what it answers, then `emitPlugins`.
   */
  pluginsOf: (environmentId: string) => ReadonlyArray<unknown> | null;
  /** Tell whoever follows a machine's plugins ("" is this one) what `pluginsOf` says now. */
  readonly emitPlugins: (environmentId: string) => void;
  /** What each machine's plugins last published, by `environment/id/topic`. */
  readonly topics: Map<string, unknown>;
  /** Publish `value` on a plugin's topic to whoever follows it. */
  readonly emitPluginTopic: (
    environmentId: string,
    id: string,
    topic: string,
    value: unknown,
  ) => void;
  /** The topics followed right now, one `environment/id/topic` per follower. */
  readonly topicWatchers: () => ReadonlyArray<string>;
  /** Serves `subscribeProviderAuth`: returns the leaving of the sign-in. Unset, it never changes. */
  providerAuth:
    | ((instanceId: string, onState: (state: ProviderAuthState) => void) => () => void)
    | null;
  /** Serves `subscribeProviderInstall`: returns the leaving of it. Unset, no state is ever told. */
  providerInstall:
    | ((instanceId: string, onState: (state: ProviderInstallState) => void) => () => void)
    | null;
  /** Serves `subscribeSpacePresence`: returns the leaving of the page. Unset, nobody else is on it. */
  presence:
    | ((
        pageId: string,
        onViewers: (viewers: ReadonlyArray<SpacePresenceViewer>) => void,
      ) => () => void)
    | null;
  /**
   * Serves `subscribeMcStream` (a Space's stream, the Spaces index) of a machine
   * (undefined: this one): returns the unsubscribe. Unset, a stream sends nothing.
   */
  streams:
    | ((
        stream: string,
        onFrame: (frame: EntityStreamFrame) => void,
        onError?: (message: string) => void,
        environmentId?: string,
      ) => () => void)
    | null;
}

/** The part of a machine's config the client reads from its stream. */
export interface FakeConfig {
  lowDrives?: ReadonlyArray<LowDrive>;
  environment?: {
    capabilities?: Record<string, unknown>;
    installation?: string;
    platform?: { os: string; arch: string };
  };
}

export function fakeSettingsMc(): FakeSettingsMc {
  const handlers = new Map<string, FakeMcHandler>();
  const calls: FakeMcCall[] = [];
  const holds: Array<{
    method: string;
    when: (payload: any) => boolean;
    arrive: () => void;
    gate: Promise<void>;
  }> = [];
  const taskWatchers = new Set<{
    readonly environmentId: string;
    readonly onTasks: (tasks: ReadonlyArray<ScheduledTask>) => void;
  }>();
  const telemetryWatchers = new Set<(snapshot: ResourceTelemetrySnapshot) => void>();
  const limitWatchers = new Map<(snapshot: UsageLimitsSnapshot) => void, string | undefined>();
  const accessWatchers = new Set<(event: AuthAccessStreamEvent) => void>();
  const awsWatchers = new Set<(status: AwsStatus) => void>();
  const settingsWatchers = new Set<(settings: ServerSettings) => void>();
  const providerWatchers = new Map<(providers: ReadonlyArray<any>) => void, string | undefined>();
  const configWatchers = new Map<(config: any) => void, string>();
  const keybindingWatchers = new Set<
    Parameters<NonNullable<TuiSettingsClient["subscribeKeybindings"]>>[0]
  >();
  // As the client decodes them: the rules, and those merged with the desktop's defaults.
  const keybindings = () => ({
    keybindings: [
      ...mergeWithDefaultKeybindings(
        compileResolvedKeybindingsConfig(fake.keybindingRules as never),
      ),
      ...(fake.resolvedKeybindings as never[]),
    ],
    keybindingRules: fake.keybindingRules,
  });
  const themeWatchers = new Set<(themes: ReadonlyArray<EnvironmentTheme>) => void>();
  const openShellWatchers = new Set<(state: OpenShellOperationState) => void>();
  const storeWatchers = new Set<{
    readonly environmentId: string;
    readonly onStatus: (status: StoreSpaceStatus | null) => void;
  }>();
  const pluginWatchers = new Set<{
    readonly environmentId: string;
    readonly onPlugins: (plugins: ReadonlyArray<any>) => void;
  }>();
  const topicWatchers = new Set<{
    readonly key: string;
    readonly onValue: (value: unknown) => void;
  }>();
  const heldSessions: Array<() => void> = [];
  const fake: FakeSettingsMc = {
    pluginsOf: () => null,
    emitPlugins: (environmentId) => {
      const list = fake.pluginsOf(environmentId);
      if (!list) return;
      for (const watcher of pluginWatchers)
        if (watcher.environmentId === environmentId) watcher.onPlugins(structuredClone(list));
    },
    topics: new Map(),
    emitPluginTopic: (environmentId, id, topic, value) => {
      const key = `${environmentId}/${id}/${topic}`;
      fake.topics.set(key, value);
      for (const watcher of topicWatchers) if (watcher.key === key) watcher.onValue(value);
    },
    topicWatchers: () => [...topicWatchers].map((watcher) => watcher.key),
    storeSpace: new Map(),
    emitStoreSpace: (environmentId) => {
      if (!fake.storeSpace.has(environmentId)) return;
      for (const watcher of storeWatchers)
        if (watcher.environmentId === environmentId)
          watcher.onStatus(fake.storeSpace.get(environmentId) ?? null);
    },
    storeSpaceWatchers: () => [...storeWatchers].map((watcher) => watcher.environmentId),
    keybindingRules: [],
    resolvedKeybindings: [],
    emitKeybindings: () => {
      for (const watcher of keybindingWatchers) watcher(keybindings());
    },
    environmentThemes: [],
    emitEnvironmentThemes: () => {
      for (const watcher of themeWatchers) watcher(fake.environmentThemes);
    },
    serverSettings: null,
    emitServerSettings: (settings) => {
      fake.serverSettings = settings;
      for (const watcher of settingsWatchers) watcher(settings);
    },
    emitProviders: (providers, environmentId) => {
      if (environmentId !== undefined) fake.memberProviders.set(environmentId, providers);
      for (const [watcher, followed] of providerWatchers)
        if (followed === environmentId) watcher(structuredClone(providers) as any);
    },
    memberProviders: new Map(),
    configs: new Map(),
    emitConfig: (environmentId) => {
      const config = fake.configs.get(environmentId);
      if (!config) return;
      for (const [watcher, followed] of configWatchers)
        if (followed === environmentId) watcher(structuredClone(config));
    },
    configWatchers: (environmentId) =>
      [...configWatchers.values()].filter((followed) => followed === environmentId).length,
    aws: { connections: [], profiles: [], signIn: null },
    emitAws: () => {
      for (const watcher of awsWatchers) watcher(fake.aws);
    },
    emitAuthAccess: (event) => {
      for (const watcher of accessWatchers) watcher(event);
    },
    onAuthAccessSubscribe: null,
    authAccessWatchers: () => accessWatchers.size,
    usageLimits: { providers: [], sources: [] },
    memberLimits: new Map(),
    emitUsageLimits: () => {
      for (const [watcher, environmentId] of limitWatchers) {
        const said =
          environmentId === undefined ? fake.usageLimits : fake.memberLimits.get(environmentId);
        if (said) watcher(said);
      }
    },
    usageLimitWatchers: () => limitWatchers.size,
    calls,
    on: (method, handler) => {
      handlers.set(method, handler);
    },
    callsTo: (method) => calls.filter((call) => call.method === method),
    hold: (method, when = () => true) => {
      let arrive!: () => void;
      const arrived = new Promise<void>((resolve) => (arrive = resolve));
      let release!: (error?: Error) => void;
      const gate = new Promise<void>((resolve, reject) => {
        release = (error) => (error ? reject(error) : resolve());
      });
      // A rejection nobody awaits yet is not unhandled: the held call awaits it.
      gate.catch(() => {});
      holds.push({ method, when, arrive, gate });
      return { arrived, release };
    },
    session: { hold: false, refusal: null, timers: null, asked: 0 },
    answerSessions: (count) => {
      for (const answer of heldSessions.splice(0, count ?? heldSessions.length)) answer();
    },
    sessionScopes: [
      "orchestration:read",
      "orchestration:operate",
      "access:write",
      "terminal:operate",
    ],
    emitScheduledTasks: (tasks, environmentId) => {
      for (const watcher of taskWatchers) {
        if (watcher.environmentId === (environmentId ?? "")) watcher.onTasks(tasks);
      }
    },
    onScheduledTasksSubscribe: null,
    scheduledTaskWatchers: (environmentId) =>
      [...taskWatchers].filter((watcher) => watcher.environmentId === (environmentId ?? "")).length,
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
    providerAuth: null,
    providerInstall: null,
    streams: null,
    capabilitiesOf: () => null,
    client: {
      mcCall: async <T>(method: string, payload: unknown, environmentId?: string) => {
        calls.push({ method, payload, environmentId });
        const handler = handlers.get(method);
        if (!handler) throw new Error("unsupported");
        const reply = (await handler(payload, environmentId)) as T;
        const at = holds.findIndex((each) => each.method === method && each.when(payload));
        if (at >= 0) {
          const [held] = holds.splice(at, 1);
          held!.arrive();
          await held!.gate;
        }
        return reply;
      },
      mcRead: (method, payload, environmentId) =>
        fake.client.mcCall(method, payload, environmentId),
      getSessionScopes: () =>
        readSession(() => {
          fake.session.asked += 1;
          const answer = () =>
            fake.session.refusal === null
              ? Promise.resolve(fake.sessionScopes)
              : Promise.reject(new SessionRefused(fake.session.refusal));
          if (!fake.session.hold) return answer();
          return new Promise<void>((resolve) => heldSessions.push(resolve)).then(answer);
        }, fake.session.timers ?? undefined),
      readCapabilities: async (environmentId) => {
        const said = await fake.capabilitiesOf(environmentId);
        if (said === null) throw new Error("Not in this cluster.");
        return said;
      },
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
      subscribeScheduledTasks: (onTasks, environmentId) => {
        const watcher = { environmentId: environmentId ?? "", onTasks };
        taskWatchers.add(watcher);
        fake.onScheduledTasksSubscribe?.(environmentId);
        return () => {
          taskWatchers.delete(watcher);
        };
      },
      // Nothing at once: the host reads the settings with `getServerConfig`, which steps fake.
      subscribeServerSettings: (onSettings, onProviders) => {
        settingsWatchers.add(onSettings);
        // The config stream decodes its providers, so each one has a list of models.
        const heard = (providers: ReadonlyArray<any>) =>
          onProviders?.(providers.map((provider) => ({ models: [], ...provider })));
        providerWatchers.set(heard, undefined);
        return () => {
          settingsWatchers.delete(onSettings);
          providerWatchers.delete(heard);
        };
      },
      // Nothing at once either: the page reads its first list with `getServerConfig`.
      subscribeProviders: (onProviders, environmentId) => {
        providerWatchers.set(onProviders, environmentId);
        const said =
          environmentId === undefined ? undefined : fake.memberProviders.get(environmentId);
        if (said) onProviders(structuredClone(said) as any);
        return () => {
          providerWatchers.delete(onProviders);
        };
      },
      subscribeConfig: (onConfig, environmentId = "") => {
        configWatchers.set(onConfig, environmentId);
        const said = fake.configs.get(environmentId);
        if (said) onConfig(structuredClone(said) as any);
        return () => {
          configWatchers.delete(onConfig);
        };
      },
      // Like the config stream, a subscriber gets the shortcuts at once.
      subscribeKeybindings: (onKeybindings) => {
        keybindingWatchers.add(onKeybindings);
        onKeybindings(keybindings());
        return () => {
          keybindingWatchers.delete(onKeybindings);
        };
      },
      // Like the config stream, a subscriber gets the published set at once.
      subscribeEnvironmentThemes: (onThemes, onSettings) => {
        themeWatchers.add(onThemes);
        settingsWatchers.add(onSettings);
        onThemes(fake.environmentThemes);
        if (fake.serverSettings) onSettings(fake.serverSettings);
        return () => {
          themeWatchers.delete(onThemes);
          settingsWatchers.delete(onSettings);
        };
      },
      // Like the config stream, a subscriber gets the current state at once.
      subscribeUsageLimits: (onSnapshot, environmentId) => {
        limitWatchers.set(onSnapshot, environmentId);
        const said =
          environmentId === undefined ? fake.usageLimits : fake.memberLimits.get(environmentId);
        if (said) onSnapshot(said);
        return () => {
          limitWatchers.delete(onSnapshot);
        };
      },
      // Like the aws shape, a subscriber gets the status at once.
      subscribeAws: (onStatus) => {
        awsWatchers.add(onStatus);
        onStatus(fake.aws);
        return () => {
          awsWatchers.delete(onStatus);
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
      subscribeMcStream: (stream, onFrame, onError, environmentId) =>
        fake.streams?.(stream, onFrame, onError, environmentId) ?? (() => {}),
      subscribeStoreSpace: (onStatus, environmentId) => {
        const watcher = { environmentId: environmentId ?? "", onStatus };
        storeWatchers.add(watcher);
        if (fake.storeSpace.has(watcher.environmentId))
          onStatus(fake.storeSpace.get(watcher.environmentId) ?? null);
        return () => {
          storeWatchers.delete(watcher);
        };
      },
      subscribePlugins: (onPlugins, environmentId) => {
        const watcher = { environmentId: environmentId ?? "", onPlugins };
        pluginWatchers.add(watcher);
        const list = fake.pluginsOf(watcher.environmentId);
        if (list) onPlugins(structuredClone(list) as any);
        return () => {
          pluginWatchers.delete(watcher);
        };
      },
      // Like the MC, the last value (null before one) at once.
      subscribePluginTopic: (id, topic, onValue, environmentId) => {
        const watcher = { key: `${environmentId ?? ""}/${id}/${topic}`, onValue };
        topicWatchers.add(watcher);
        onValue(fake.topics.get(watcher.key) ?? null);
        return () => {
          topicWatchers.delete(watcher);
        };
      },
      subscribeProviderAuth: (instanceId, onState) =>
        fake.providerAuth?.(instanceId, onState) ?? (() => {}),
      subscribeProviderInstall: (instanceId, onState) =>
        fake.providerInstall?.(instanceId, onState) ?? (() => {}),
      subscribeSpacePresence: (_spaceId, pageId, onViewers) =>
        fake.presence?.(pageId, onViewers) ?? (() => {}),
    },
  };
  return fake;
}
