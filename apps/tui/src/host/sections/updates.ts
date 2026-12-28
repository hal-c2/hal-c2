import { compareSemverVersions, parseSemver } from "@hal-c2/shared/semver";

import type { TuiClient } from "../../connection.ts";
import type { MutedThreadsStore } from "../mutedThreads.ts";
import type { PaletteCommand } from "../paletteState.ts";
import type { SectionHost, SectionItem, SettingsSection } from "../settingsSections.ts";
import { environmentOf, errorText, type Machine } from "./shared.ts";
import { DEFAULT_KEY_NAMES, type KeyNameOf } from "../../keymap.ts";

// Updating servers and their providers. The app and a server can be on
// different versions: a server behind this app is offered its update where the
// user is (the notice over the conversation) and on the Updates page, which
// also updates every machine at once and each machine's providers.

/** How long after the MC failed to describe the session an open page asks again. */
export const SESSION_RETRY_MS = 30_000;

const SERVER_UPDATE_SCOPES = ["access:write", "terminal:operate"] as const;

/**
 * One-line reason why `scopes` cannot start `server.updateServer`, or null
 * when it holds both required scopes (or when scopes are unknown / unlisted).
 */
export function serverUpdateScopeReason(
  scopes: ReadonlyArray<string> | null | undefined,
): string | null {
  if (scopes === null || scopes === undefined) return null;
  const missing = SERVER_UPDATE_SCOPES.filter((needed) => !scopes.includes(needed));
  if (missing.length === 0) return null;
  return `Updating a server needs a session that can manage this machine and use its terminal (${missing.join(", ")}).`;
}

/** Core `major.minor.patch`, dropping any prerelease or build suffix. */
const versionCore = (version: string): string => version.replace(/[-+].*$/, "");

/**
 * True when the server runs an older HAL-C2 than this app, so the server is
 * the side to update. Two nightly builds compare in full; otherwise only the
 * core version counts. Versions that are not semver are behind when they differ.
 */
export function serverIsBehind(appVersion: string | null, serverVersion: string | null): boolean {
  const app = appVersion?.trim() ?? "";
  const server = serverVersion?.trim() ?? "";
  if (app === "" || server === "") return false;
  const nightlies =
    parseSemver(app)?.prerelease[0] === "nightly" &&
    parseSemver(server)?.prerelease[0] === "nightly";
  if (!parseSemver(versionCore(app)) || !parseSemver(versionCore(server))) return app !== server;
  return (
    compareSemverVersions(
      nightlies ? server : versionCore(server),
      nightlies ? app : versionCore(app),
    ) < 0
  );
}

/** The command for a server that cannot update itself. */
export const manualUpdateCommand = (targetVersion: string): string => `npx hal-c2@${targetVersion}`;

/** How a server behind this app can be brought up to it. */
export type UpdatePath = "update" | "desktop" | "desktop-manual" | "command" | "unknown";

/** `unknown` until another machine has said what its server can do. */
export function updatePath(machine: Machine): UpdatePath {
  if (machine.capabilities === null) return "unknown";
  const selfUpdate = machine.capabilities.serverSelfUpdate ?? null;
  if (selfUpdate === null) return "command";
  if (selfUpdate !== "desktop-managed") return "update";
  return machine.capabilities.desktopAppUpdate === true ? "desktop" : "desktop-manual";
}

const noticeUsesServerUpdate = (capabilities?: Machine["capabilities"]): boolean => {
  if (!capabilities) return true;
  const selfUpdate = capabilities.serverSelfUpdate ?? null;
  if (selfUpdate === null) return false;
  if (selfUpdate !== "desktop-managed") return true;
  return capabilities.desktopAppUpdate === true;
};

/** Published under `updateNotice`: the offer over the conversation, or null. */
export interface TuiUpdateNotice {
  readonly machineId: string;
  readonly label: string;
  readonly serverVersion: string;
  readonly targetVersion: string;
  readonly text: string;
  readonly blockedReason?: string;
  /** The session read is still out: the Update action is not offered yet. */
  readonly pending?: true;
}

const dismissalKey = (machineId: string, targetVersion: string) =>
  `${machineId}\u0000${targetVersion}`;

/**
 * The update notice: shown while the server the terminal is connected to is
 * behind this app, until the user dismisses it. A dismissal is for that server
 * and that version, kept on this device: a newer app asks again.
 */
export function createUpdateNotice(ctx: {
  readonly client: Pick<TuiClient, "getServerConfig"> &
    Partial<Pick<TuiClient, "getSessionScopes">>;
  readonly appVersion: string | null;
  readonly dismissed: MutedThreadsStore;
  readonly publish: (notice: TuiUpdateNotice | null) => void;
  readonly keyName?: KeyNameOf;
}) {
  let current: TuiUpdateNotice | null = null;
  const pending = new Set<Promise<unknown>>();
  const set = (next: TuiUpdateNotice | null) => {
    current = next;
    ctx.publish(next);
  };
  /** Counts checks: a session read belongs to the check that asked it. */
  let checking = 0;
  /** The scopes the last session read answered, and the machine it was for. */
  let knownScopes: { machineId: string; scopes: ReadonlyArray<string> } | null = null;
  const palette = () => (ctx.keyName ?? DEFAULT_KEY_NAMES)("palette.open");
  const check = () => {
    const appVersion = ctx.appVersion;
    if (appVersion === null) return;
    const mine = ++checking;
    // The notice shows as soon as the server's version is known. Only its
    // Update action waits on the session read, which can take minutes
    // (`readSession`): until it answers the notice says so and offers none.
    const reading = ctx.client.getServerConfig().then(
      (config) => {
        if (mine !== checking) return;
        const environment = config.environment as
          | {
              environmentId?: string;
              label?: string;
              serverVersion?: string;
              capabilities?: Machine["capabilities"];
            }
          | undefined;
        const serverVersion = environment?.serverVersion ?? null;
        const machineId = environment?.environmentId ?? "local";
        if (
          serverVersion === null ||
          !serverIsBehind(appVersion, serverVersion) ||
          ctx.dismissed.load().includes(dismissalKey(machineId, appVersion))
        ) {
          set(null);
          return;
        }
        const label = environment?.label ?? "This server";
        const offer = (sessionScopes: ReadonlyArray<string> | null, waiting: boolean) => {
          const behind = `${label} is on ${serverVersion}, behind this app (${appVersion}).`;
          const blockedReason = noticeUsesServerUpdate(environment?.capabilities)
            ? serverUpdateScopeReason(sessionScopes)
            : null;
          const text = waiting
            ? `${behind} Checking whether this session may update it…`
            : blockedReason !== null
              ? `${behind} ${blockedReason}`
              : palette()
                ? `${behind} Update it: ${palette()}, "Updates".`
                : `${behind} Update it on the Updates page.`;
          set({
            machineId,
            label,
            serverVersion,
            targetVersion: appVersion,
            text,
            ...(blockedReason !== null ? { blockedReason } : {}),
            ...(waiting ? { pending: true } : {}),
          });
        };
        if (!ctx.client.getSessionScopes || !noticeUsesServerUpdate(environment?.capabilities)) {
          offer(null, false);
          return;
        }
        // A reconnection keeps the offer the last read made while it asks again.
        const known = knownScopes?.machineId === machineId ? knownScopes.scopes : null;
        offer(known, known === null);
        const read = ctx.client.getSessionScopes().then(
          (scopes) => scopes,
          () => null,
        );
        // Not tracked in `pending`: the read can take minutes, and nothing waits on it.
        void read.then((scopes) => {
          // A newer check, or a dismissal, has the notice now.
          if (mine !== checking) return;
          if (scopes !== null) knownScopes = { machineId, scopes };
          if (current?.machineId === machineId) offer(scopes, false);
        });
      },
      () => {
        // Not connected yet; the next connection checks again.
      },
    );
    pending.add(reading);
    void reading.finally(() => pending.delete(reading));
  };
  return {
    /** Read the server's version again (on every connection, and after an update). */
    check,
    state: () => current,
    dismiss: () => {
      if (!current) return;
      const key = dismissalKey(current.machineId, current.targetVersion);
      ctx.dismissed.save([...ctx.dismissed.load().filter((known) => known !== key), key]);
      set(null);
    },
    commands: (): PaletteCommand[] =>
      current
        ? [
            ...(current.blockedReason || current.pending
              ? []
              : [
                  {
                    id: "update.notice.open",
                    title: `Update ${current.label}…`,
                    keywords: "server version upgrade",
                    action: "section.open",
                    payload: { id: "updates" },
                  },
                ]),
            {
              id: "update.notice.dismiss",
              title: "Dismiss the update notice",
              keywords: "server version hide",
              action: "update.notice.dismiss",
            },
          ]
        : [],
    settled: async () => {
      while (pending.size > 0) await Promise.allSettled(pending);
    },
  };
}

interface WireProvider {
  readonly instanceId: string;
  readonly driver: string;
  readonly displayName?: string;
  readonly versionAdvisory?: {
    readonly status: string;
    readonly currentVersion: string | null;
    readonly latestVersion: string | null;
    readonly canUpdate?: boolean;
  } | null;
  readonly updateState?: { readonly status: string; readonly message: string | null } | null;
}

/** A provider that is behind its latest release on one machine. */
interface ProviderUpdate {
  readonly machine: Machine;
  readonly provider: WireProvider;
}

type Outcome =
  | { readonly kind: "running" }
  /** The server took the update; `from` is the version it still tells until it is back. */
  | {
      readonly kind: "restarting";
      readonly from: string | null;
      readonly target: string;
      /** It went away since, so it is back once it is online again. */
      readonly left: boolean;
    }
  | { readonly kind: "done"; readonly text: string; readonly ok: boolean };

const providerName = (provider: WireProvider) => provider.displayName ?? provider.driver;

/** What a provider update came to on a machine, from the state the MC reports for it. */
export function providerOutcome(provider: WireProvider | undefined): {
  readonly text: string;
  readonly ok: boolean;
} {
  const state = provider?.updateState;
  if (state?.status === "succeeded") return { text: "Updated", ok: true };
  if (state?.status === "unchanged") return { text: "Already up to date", ok: true };
  return { text: `Failed: ${state?.message ?? "the update did not finish."}`, ok: false };
}

export function updatesSection(
  host: SectionHost,
  options: {
    readonly appVersion: string | null;
    readonly updated: () => void;
    /** Runs something after a wait, until the returned function calls it off. */
    readonly after: (ms: number, run: () => void) => () => void;
  },
): SettingsSection {
  const { client } = host;
  const appVersion = options.appVersion;
  let machines: Machine[] = [];
  let sessionScopes: ReadonlyArray<string> | null = null;
  /** Why the MC did not describe the session on the last read, or null. */
  let sessionFailure: string | null = null;
  let providers: ProviderUpdate[] = [];
  let loading = true;
  const serverOutcomes = new Map<string, Outcome>();
  /** By machine id and provider instance. */
  const providerOutcomes = new Map<string, Outcome>();
  let generation = 0;

  const behind = (machine: Machine) => serverIsBehind(appVersion, machine.version);
  const providerKey = (update: ProviderUpdate) =>
    `${update.machine.id}\u0000${update.provider.instanceId}`;

  /**
   * One-line reason why `server.updateServer` cannot start on `machine`, or
   * null when allowed (or when updating does not call `server.updateServer`).
   */
  const serverUpdateBlocked = (machine: Machine): string | null => {
    const path = updatePath(machine);
    if (path !== "update" && path !== "desktop") return null;
    if (sessionFailure !== null) {
      return `${sessionFailure} It is asked again every ${SESSION_RETRY_MS / 1000} seconds while this page is open.`;
    }
    return serverUpdateScopeReason(sessionScopes);
  };

  const readProviders = (machine: Machine): Promise<ReadonlyArray<WireProvider>> =>
    machine.local
      ? client.getServerConfig().then((config) => config.providers as never)
      : client
          .mcCall<{
            readonly providers: ReadonlyArray<WireProvider>;
          }>("server.refreshProviders", {}, machine.id)
          .then((result) => result.providers);

  /** Counts openings: a scope read belongs to the opening that asked it. */
  let opening = 0;
  /** The opening whose scope read is out, or null. */
  let readingIn: number | null = null;
  /**
   * What this session may do, unless this opening's read is already out. A slow
   * MC is not waited on: until it answers, an update goes to the MC, which
   * checks it. Not tracked, as the read can take minutes (`readSession`). A read
   * of an earlier opening may still be out; its answer is dropped. After a failure
   * the open page asks again by itself: the connection can stay up all the while.
   */
  let callOffRetry: (() => void) | null = null;
  const readScopes = () => {
    if (readingIn === opening || !client.getSessionScopes) return;
    callOffRetry?.();
    callOffRetry = null;
    const mine = opening;
    readingIn = mine;
    client
      .getSessionScopes()
      .then(
        (scopes) => {
          if (mine !== opening) return;
          sessionScopes = scopes;
          sessionFailure = null;
        },
        (cause: unknown) => {
          if (mine !== opening) return;
          sessionFailure = errorText(cause);
          callOffRetry = options.after(SESSION_RETRY_MS, readScopes);
        },
      )
      .finally(() => {
        if (mine === opening) readingIn = null;
        host.refresh();
      });
  };

  /**
   * Asks the other machines behind this app what their servers can do, on every read: how one
   * updates can have changed since it last said. One that cannot say is left with the command,
   * which needs nothing from it. Not waited on: a slow machine holds only its own row.
   */
  const readCapabilities = (asked: number) => {
    for (const { id } of machines.filter(
      (machine) => !machine.local && machine.online && behind(machine),
    )) {
      void host.track(
        client
          .readCapabilities(id)
          .catch(() => ({}))
          .then((said) => {
            if (asked !== generation) return;
            machines = machines.map((machine) =>
              machine.id === id ? { ...machine, capabilities: said } : machine,
            );
            host.refresh();
          }),
      );
    }
  };

  /** An update the machine took that is not over: it has yet to come back on its new version. */
  const awaited = (machine: Machine) => {
    const outcome = serverOutcomes.get(machine.id);
    return outcome?.kind === "restarting" && !(outcome.left && machine.online) ? outcome : null;
  };

  /**
   * Ends the update of every machine in `list` that tells another version than the one it
   * left. One that came back on the version it left keeps its outcome, so a version told
   * late still ends it, and is offered its update again meanwhile (`awaited`).
   */
  const settleUpdates = (list: ReadonlyArray<Machine>) => {
    for (const machine of list) {
      const outcome = serverOutcomes.get(machine.id);
      if (outcome?.kind !== "restarting") continue;
      if (!machine.online) serverOutcomes.set(machine.id, { ...outcome, left: true });
      else if (machine.version !== null && machine.version !== outcome.from) {
        const text = `${machine.label} was updated and reconnected on ${machine.version}.`;
        serverOutcomes.set(machine.id, { kind: "done", ok: true, text });
        machines = machines.map((known) => (known.id === machine.id ? machine : known));
        host.status(text, "success");
        options.updated();
      }
    }
  };

  /**
   * This machine's restart is seen as the connection to it dropping: it is online in every
   * list. The list is the same as before when it came back on the version it left, so
   * `machinesChanged` would not say.
   */
  let stopFollowingConnection: (() => void) | null = null;
  const followConnection = () => {
    let dropped = false;
    stopFollowingConnection = client.subscribeConnection((phase) => {
      if (phase === "reconnecting") dropped = true;
      if (phase !== "connected" || !dropped) return;
      dropped = false;
      void host.track(
        host.machines().then((list) => {
          const local = list.find((machine) => machine.local);
          const outcome = local && serverOutcomes.get(local.id);
          if (outcome?.kind !== "restarting") return;
          serverOutcomes.set(local!.id, { ...outcome, left: true });
          settleUpdates(list);
          host.refresh();
        }),
      );
    });
  };

  const load = () => {
    const asked = ++generation;
    loading = true;
    readScopes();
    void host.track(
      host.machines().then(async (next) => {
        if (asked !== generation) return;
        machines = [...next];
        settleUpdates(next);
        readCapabilities(asked);
        host.refresh();
        const lists = await Promise.all(
          next
            .filter((machine) => machine.online)
            .map((machine) =>
              readProviders(machine).then(
                (list) => ({ machine, list: list ?? [] }),
                () => ({ machine, list: [] as ReadonlyArray<WireProvider> }),
              ),
            ),
        );
        if (asked !== generation) return;
        providers = lists.flatMap(({ machine, list }) =>
          list
            .filter((provider) => provider.versionAdvisory?.status === "behind_latest")
            .map((provider) => ({ machine, provider })),
        );
        loading = false;
        host.refresh();
      }),
    );
  };

  /** Update one server to this app's version; each machine reports for itself. */
  const updateServer = (machine: Machine): Promise<void> => {
    if (
      appVersion === null ||
      serverOutcomes.get(machine.id)?.kind === "running" ||
      awaited(machine) !== null ||
      serverUpdateBlocked(machine) !== null
    ) {
      return Promise.resolve();
    }
    serverOutcomes.set(machine.id, { kind: "running" });
    host.refresh();
    return client
      .mcCall<{
        readonly targetVersion?: string;
      }>("server.updateServer", { targetVersion: appVersion }, environmentOf(machine))
      .then(
        async (result) => {
          // The server answers before it restarts, so the update is over only once the machine
          // tells its new version: now, or in a later read (`machinesChanged`).
          const target = result.targetVersion ?? appVersion;
          serverOutcomes.set(machine.id, {
            kind: "restarting",
            from: machine.version,
            target,
            left: false,
          });
          settleUpdates(await host.machines().catch(() => []));
          if (serverOutcomes.get(machine.id)?.kind === "restarting") {
            host.status(`${machine.label} took the update and is restarting on ${target}.`, "info");
          }
          host.refresh();
        },
        (cause: unknown) => {
          const text = `${machine.label} update failed: ${errorText(cause)}`;
          serverOutcomes.set(machine.id, { kind: "done", ok: false, text });
          host.status(text, "error");
          host.refresh();
        },
      );
  };

  const updateAll = () => {
    const eligible = machines.filter(
      (machine) =>
        machine.online &&
        behind(machine) &&
        awaited(machine) === null &&
        serverUpdateBlocked(machine) === null &&
        (updatePath(machine) === "update" || updatePath(machine) === "desktop"),
    );
    if (eligible.length === 0) return;
    const run = () => void host.track(Promise.all(eligible.map(updateServer)));
    const desktops = eligible.filter((machine) => updatePath(machine) === "desktop");
    if (desktops.length === 0) run();
    else {
      host.confirm(
        `Update the HAL-C2 desktop apps on ${desktops.map((machine) => machine.label).join(", ")}? They will close and relaunch on those machines.`,
        run,
      );
    }
  };

  const updateProvider = (update: ProviderUpdate): Promise<void> => {
    const key = providerKey(update);
    if (providerOutcomes.get(key)?.kind === "running") return Promise.resolve();
    providerOutcomes.set(key, { kind: "running" });
    host.refresh();
    return client
      .mcCall<{ readonly providers: ReadonlyArray<WireProvider> }>(
        "server.updateProvider",
        { provider: update.provider.driver, instanceId: update.provider.instanceId },
        environmentOf(update.machine),
      )
      .then(
        (result) => {
          const outcome = providerOutcome(
            result.providers?.find(
              (provider) => provider.instanceId === update.provider.instanceId,
            ),
          );
          providerOutcomes.set(key, { kind: "done", ...outcome });
          // A failed update says why where the user looks, not only in its row.
          if (!outcome.ok) host.status(outcome.text.replace(/^Failed: /, ""), "error");
          host.refresh();
        },
        (cause: unknown) => {
          providerOutcomes.set(key, {
            kind: "done",
            ok: false,
            text: `Failed: ${errorText(cause)}`,
          });
          host.status(errorText(cause), "error");
          host.refresh();
        },
      );
  };

  const serverRow = (machine: Machine): SectionItem[] => {
    const outcome = serverOutcomes.get(machine.id);
    const version = machine.version ?? "unknown version";
    const items: SectionItem[] = [];
    if (!machine.online) {
      items.push({
        kind: "row",
        id: `server-${machine.id}`,
        label: machine.label,
        value: "offline",
      });
    } else if (!behind(machine)) {
      items.push({
        kind: "row",
        id: `server-${machine.id}`,
        label: machine.label,
        value: `${version} · up to date`,
        tone: "success",
      });
    } else {
      const path = updatePath(machine);
      const target = appVersion ?? "";
      const base = `${version} → ${target}`;
      const blocked = serverUpdateBlocked(machine);
      const restarting = awaited(machine);
      items.push({
        kind: "row",
        id: `server-${machine.id}`,
        label: machine.label,
        tone: "warning",
        ...(outcome?.kind === "running"
          ? { value: `${base} · Updating…` }
          : restarting !== null
            ? { value: `${version} → ${restarting.target} · Restarting…` }
            : path === "unknown"
              ? { value: `${base} · Checking how it updates…` }
              : path === "command"
                ? {
                    value: `${base} · Copy update command`,
                    run: () => {
                      const command = manualUpdateCommand(target);
                      if (host.copyToClipboard(command)) {
                        host.status(
                          `Update command copied. Run \`${command}\` on ${machine.label}.`,
                          "success",
                        );
                      } else host.status(`Run \`${command}\` on ${machine.label}.`, "info");
                    },
                  }
                : path === "desktop-manual"
                  ? {
                      value: `${base} · Update the desktop app on that machine to update this server.`,
                    }
                  : blocked !== null
                    ? { value: `${base} · Update unavailable` }
                    : path === "desktop"
                      ? {
                          value: `${base} · Update the desktop app`,
                          run: () =>
                            host.confirm(
                              `Update the HAL-C2 desktop app that runs ${machine.label}? It will close and relaunch on that machine.`,
                              () => void host.track(updateServer(machine)),
                            ),
                        }
                      : {
                          value: `${base} · Update server`,
                          run: () => void host.track(updateServer(machine)),
                        }),
      });
      if (blocked !== null && outcome?.kind !== "running" && restarting === null) {
        items.push({
          kind: "note",
          indent: 2,
          tone: "dim",
          text: blocked,
        });
      }
    }
    if (outcome?.kind === "done") {
      items.push({
        kind: "note",
        indent: 2,
        text: outcome.text,
        tone: outcome.ok ? "success" : "error",
      });
    }
    return items;
  };

  return {
    id: "updates",
    machinesChanged: () => load(),
    commands: () => [
      {
        id: "section.updates",
        title: "Updates",
        keywords: "update server provider version upgrade settings",
        action: "section.open",
        payload: { id: "updates" },
      },
    ],
    open: () => {
      opening += 1;
      callOffRetry?.();
      callOffRetry = null;
      machines = [];
      sessionScopes = null;
      sessionFailure = null;
      providers = [];
      serverOutcomes.clear();
      providerOutcomes.clear();
      stopFollowingConnection?.();
      followConnection();
      load();
    },
    close: () => {
      generation += 1;
      // An answer that is still out belongs to no opening, so it starts no retry.
      opening += 1;
      callOffRetry?.();
      callOffRetry = null;
      stopFollowingConnection?.();
      stopFollowingConnection = null;
    },
    page: () => {
      const items: SectionItem[] = [];
      items.push({
        kind: "note",
        text:
          appVersion === null
            ? "This app does not know its own version, so it cannot tell which servers are behind."
            : `This app is ${appVersion}. A server behind it can be updated to match.`,
      });
      if (machines.length === 0) {
        items.push({ kind: "note", text: "Reading versions…" });
        return { title: "updates", items };
      }
      items.push({ kind: "heading", text: "Servers" });
      for (const machine of machines) items.push(...serverRow(machine));
      const updatable = machines.filter(
        (machine) =>
          machine.online &&
          behind(machine) &&
          awaited(machine) === null &&
          serverUpdateBlocked(machine) === null &&
          (updatePath(machine) === "update" || updatePath(machine) === "desktop"),
      );
      if (updatable.length > 1) {
        items.push({
          kind: "row",
          id: "update-all",
          label: "Update all machines",
          tone: "accent",
          run: updateAll,
        });
      }
      items.push({ kind: "blank" });
      items.push({ kind: "heading", text: "Providers" });
      if (loading) items.push({ kind: "note", text: "Checking provider versions…" });
      else if (providers.length === 0) {
        items.push({ kind: "note", text: "Every provider is on its latest release." });
      }
      for (const update of providers) {
        const outcome = providerOutcomes.get(providerKey(update));
        const advisory = update.provider.versionAdvisory;
        const versions = `${advisory?.currentVersion ?? "?"} → ${advisory?.latestVersion ?? "latest"}`;
        items.push({
          kind: "row",
          id: `provider-${providerKey(update)}`,
          label: `${providerName(update.provider)} on ${update.machine.label}`,
          value:
            outcome?.kind === "running"
              ? `${versions} · Updating…`
              : outcome?.kind === "done"
                ? outcome.text
                : `${versions} · Update`,
          tone: outcome?.kind === "done" ? (outcome.ok ? "success" : "error") : "warning",
          run: () => void host.track(updateProvider(update)),
        });
      }
      // The same provider behind on several machines can be updated on all of them at once.
      const drivers = new Map<string, ProviderUpdate[]>();
      for (const update of providers) {
        drivers.set(update.provider.driver, [
          ...(drivers.get(update.provider.driver) ?? []),
          update,
        ]);
      }
      for (const [driver, updates] of drivers) {
        if (updates.length < 2) continue;
        items.push({
          kind: "row",
          id: `provider-all-${driver}`,
          label: `Update ${providerName(updates[0]!.provider)} on ${updates.length} machines`,
          tone: "accent",
          run: () => void host.track(Promise.all(updates.map(updateProvider))),
        });
      }
      return { title: "updates", items };
    },
  };
}
