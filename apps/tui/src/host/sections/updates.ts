import { lostUnanswered } from "@hal-c2/client-runtime/rpc";
import type { ServerConfig } from "@hal-c2/contracts";
import { compareSemverVersions, parseSemver } from "@hal-c2/shared/semver";

import type { TuiClient } from "../../connection.ts";
import type { MachineFacts } from "../machineFacts.ts";
import type { MutedThreadsStore } from "../mutedThreads.ts";
import type { PaletteCommand } from "../paletteState.ts";
import type { SectionHost, SectionItem, SettingsSection } from "../settingsSections.ts";
import { providerUpdates, type WireProviderUpdate } from "./providerUpdates.ts";
import { effectiveScopes } from "./secrets.ts";
import { environmentOf, errorText, type Machine } from "./shared.ts";
import { DEFAULT_KEY_NAMES, type KeyNameOf } from "../../keymap.ts";

export { providerOutcome } from "./providerUpdates.ts";

// Updating servers and their providers. The app and a server can be on
// different versions: a server behind this app is offered its update where the
// user is (the notice over the conversation) and on the Updates page, which
// also updates every machine at once and each machine's providers.

/** How long after the MC failed to describe the session an open page asks again. */
export const SESSION_RETRY_MS = 30_000;

/**
 * How long a machine that never answered its update may still tell its old version before the
 * update is said to have failed: the update may go on there with nobody waiting for it.
 */
export const LOST_UPDATE_MS = 5 * 60_000;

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

/** The machines a release has a single-file MC for (`.github/release-platforms.json`). */
const MC_FILES: Readonly<Record<string, string>> = {
  "linux/x64": "linux-x64",
  "linux/arm64": "linux-arm64",
  "darwin/arm64": "darwin-arm64",
};

/**
 * The command for a server that cannot update itself, by how it was installed. Only a source
 * checkout is known to be brought up to date by one; anywhere else it starts the release from
 * a file of its own, which leaves what is installed as it is (`updates: false`). Null when the
 * release has no file for the machine, or the machine has not said what it is.
 */
export function manualUpdateCommand(
  environment: Pick<ServerConfig["environment"], "installation" | "platform"> | undefined,
  targetVersion: string,
): { readonly command: string; readonly updates: boolean } | null {
  if (environment?.installation === "checkout") {
    return { command: "git pull && mise run mc:reload", updates: true };
  }
  const platform = MC_FILES[`${environment?.platform?.os}/${environment?.platform?.arch}`];
  if (platform === undefined) return null;
  const file = `hal-c2-mc-${targetVersion}-${platform}`;
  const url = `https://github.com/hal-c2/hal-c2/releases/download/v${targetVersion}/${file}`;
  return { command: `curl -fLO ${url} && chmod +x ${file} && ./${file}`, updates: false };
}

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

type Outcome =
  | { readonly kind: "running" }
  /**
   * The server took the update, or no answer came; `from` is the
   * version it still tells until it is back.
   */
  | {
      readonly kind: "restarting";
      readonly from: string | null;
      readonly target: string;
      /** It went away since, so it is back once it is online again. */
      readonly left: boolean;
      /** Nothing came of the call, so being back on `from` does not end the update yet. */
      readonly lost: boolean;
      /** Why it counts as failed, until the machine tells another version after all. */
      readonly failure?: string;
    }
  | { readonly kind: "done"; readonly text: string; readonly ok: boolean };

export function updatesSection(
  host: SectionHost,
  options: {
    readonly appVersion: string | null;
    readonly updated: () => void;
    readonly facts: MachineFacts;
    /** Runs something after a wait, until the returned function calls it off. */
    readonly after: (ms: number, run: () => void) => () => void;
    /** Opens the Welcome page, which comes back here. */
    readonly showWelcome: () => void;
  },
): SettingsSection {
  const { client } = host;
  const appVersion = options.appVersion;
  let machines: Machine[] = [];
  let sessionScopes: ReadonlyArray<string> | null = null;
  /** Why the MC did not describe the session on the last read, or null. */
  let sessionFailure: string | null = null;
  const serverOutcomes = new Map<string, Outcome>();
  const providers = providerUpdates(
    host,
    () => sessionScopes === null || effectiveScopes(sessionScopes).has("providers:manage"),
  );
  let stopFollowingProviders: (() => void) | undefined;
  let stopFollowingFacts: (() => void) | undefined;
  let generation = 0;

  const behind = (machine: Machine) => serverIsBehind(appVersion, machine.version);

  /** The row of a server that cannot update itself: the command to run on its machine. */
  const byHand = (machine: Machine, base: string, target: string) => {
    const manual = manualUpdateCommand(options.facts.environment(machine), target);
    if (manual === null) return { value: `${base} · Update it by hand on that machine` };
    const { command, updates } = manual;
    const where = updates
      ? `Run \`${command}\` in the checkout ${machine.label} runs from.`
      : `Run \`${command}\` on ${machine.label}. It runs a copy of its own and does not update the installed MC.`;
    const name = updates ? "update command" : "relaunch command";
    return {
      value: `${base} · Copy ${name}`,
      run: () => {
        if (host.copyToClipboard(command)) {
          host.status(`${name[0]!.toUpperCase()}${name.slice(1)} copied. ${where}`, "success");
        } else host.status(where, "info");
      },
    };
  };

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
    if (outcome?.kind !== "restarting") return null;
    return outcome.lost || !(outcome.left && machine.online) ? outcome : null;
  };

  /** The machines that are away, and the waits (`LOST_UPDATE_MS`) of those that are not. */
  const away = new Set<string>();
  const waits = new Map<string, () => void>();
  /** Gives a machine that never answered its update so long to tell its new version. */
  const awaitVersion = ({ id, label }: Machine) => {
    // A closed page hears of no version; the next opening starts the wait.
    if (!host.isOpen()) return;
    const outcome = serverOutcomes.get(id);
    if (outcome?.kind !== "restarting" || !outcome.lost || away.has(id) || waits.has(id)) return;
    const callOff = options.after(LOST_UPDATE_MS, () => {
      waits.delete(id);
      const failure = `${label} update failed: it is still on ${outcome.from ?? "its old version"}.`;
      serverOutcomes.set(id, { ...outcome, left: true, lost: false, failure });
      host.status(failure, "error");
      host.refresh();
    });
    waits.set(id, callOff);
  };
  const callOffWait = (id: string) => {
    waits.get(id)?.();
    waits.delete(id);
  };
  /** Whether the machine is there, as its connection or the cluster says. */
  const seen = (machine: Machine, online: boolean) => {
    if (online) {
      away.delete(machine.id);
      awaitVersion(machine);
    } else {
      away.add(machine.id);
      callOffWait(machine.id);
    }
  };

  /**
   * Ends the update of every machine in `list` that tells another version than the one it
   * left. One that came back on the version it left keeps its outcome, so a version told
   * late still ends it, and is offered its update again meanwhile (`awaited`).
   */
  const settleUpdates = (list: ReadonlyArray<Machine>) => {
    for (const machine of list) {
      if (machine.local) awaitVersion(machine);
      else seen(machine, machine.online);
      const outcome = serverOutcomes.get(machine.id);
      if (outcome?.kind !== "restarting") continue;
      if (!machine.online) serverOutcomes.set(machine.id, { ...outcome, left: true });
      else if (machine.version !== null && machine.version !== outcome.from) {
        const text = `${machine.label} was updated and reconnected on ${machine.version}.`;
        callOffWait(machine.id);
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
      const here = machines.find((machine) => machine.local);
      if (here) seen(here, phase === "connected");
      if (phase === "reconnecting") dropped = true;
      if (phase !== "connected" || !dropped) return;
      dropped = false;
      const mine = opening;
      void host.track(
        host.machines().then((list) => {
          if (mine !== opening) return;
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
    readScopes();
    void host.track(
      host.machines().then(async (next) => {
        if (asked !== generation) return;
        machines = [...next];
        settleUpdates(next);
        readCapabilities(asked);
        host.refresh();
        providers.cover(next);
        await providers.read({ check: false });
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
            lost: false,
          });
          settleUpdates(await host.machines().catch(() => []));
          if (serverOutcomes.get(machine.id)?.kind === "restarting") {
            host.status(`${machine.label} took the update and is restarting on ${target}.`, "info");
          }
          host.refresh();
        },
        (cause: unknown) => {
          // The machine goes on with an update nobody waits for, and restarts at its end: only
          // the version it tells once it is back says how that went.
          if (lostUnanswered(cause)) {
            serverOutcomes.set(machine.id, {
              kind: "restarting",
              from: machine.version,
              target: appVersion,
              left: false,
              lost: true,
            });
            // It may have told its new version before the call was given up.
            settleUpdates(machines);
            if (serverOutcomes.get(machine.id)?.kind === "restarting") {
              host.status(
                `${machine.label} has not said how its update went. Waiting for it to come back on ${appVersion}.`,
              );
            }
            host.refresh();
            return;
          }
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

  /** Whether the machine's MC can read its providers' newest releases again without a probe. */
  const checksVersions = (machine: Machine) => options.facts.can(machine, "providerVersionCheck");

  /** Has every machine look for new provider releases, past what its MC read within the hour. */
  const checkVersions = async () => {
    const checked = await providers.checkVersions(checksVersions);
    if (checked === null) return;
    const { asked, failed } = checked;
    if (failed.length > 0) {
      host.status(`Could not check for provider updates on ${failed.join(", ")}.`, "error");
    } else host.status(`Checked for provider updates on ${asked.join(", ")}.`, "success");
  };

  /** Offered while a machine can; it names the ones it waits for until all have answered. */
  const checkRow = (): SectionItem[] => {
    const waiting = providers.checking();
    if (waiting.length === 0 && !machines.some((each) => each.online && checksVersions(each))) {
      return [];
    }
    return [
      {
        kind: "row",
        id: "check-providers",
        label: "Check for updates",
        ...(waiting.length > 0
          ? { value: `Checking ${waiting.join(", ")}…`, tone: "warning" }
          : { run: () => void host.track(checkVersions()) }),
      },
    ];
  };

  const serverRow = (machine: Machine): SectionItem[] => {
    const outcome = serverOutcomes.get(machine.id);
    const version = machine.version ?? "unknown version";
    const items: SectionItem[] = [];
    if (!machine.online) {
      const waiting = awaited(machine);
      items.push({
        kind: "row",
        id: `server-${machine.id}`,
        label: machine.label,
        value: `offline${waiting?.lost ? ` · Waiting for it to come back on ${waiting.target}…` : ""}`,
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
            ? {
                value: restarting.lost
                  ? `${version} · Waiting for it to come back on ${restarting.target}…`
                  : `${version} → ${restarting.target} · Restarting…`,
              }
            : path === "unknown"
              ? { value: `${base} · Checking how it updates…` }
              : path === "command"
                ? byHand(machine, base, target)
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
    if (outcome?.kind === "restarting" && outcome.failure !== undefined && machine.online) {
      items.push({ kind: "note", indent: 2, text: outcome.failure, tone: "error" });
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
      // An update that is not over stays: this page saw none of what the machine did meanwhile,
      // so one that had yet to go away is waited for as if it never answered. One that went away
      // is over when it is back, on either version.
      for (const [id, outcome] of serverOutcomes) {
        if (outcome.kind === "done" || (outcome.kind === "restarting" && outcome.failure)) {
          serverOutcomes.delete(id);
        } else if (outcome.kind === "restarting" && !outcome.left) {
          serverOutcomes.set(id, { ...outcome, lost: true });
        }
      }
      providers.open();
      stopFollowingFacts?.();
      stopFollowingFacts = options.facts.follow(host.refresh);
      stopFollowingProviders?.();
      stopFollowingProviders = client.subscribeProviders?.((next) =>
        providers.told(next as unknown as ReadonlyArray<WireProviderUpdate>),
      );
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
      for (const id of waits.keys()) callOffWait(id);
      away.clear();
      stopFollowingFacts?.();
      stopFollowingFacts = undefined;
      stopFollowingProviders?.();
      stopFollowingProviders = undefined;
      providers.close();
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
      items.push(...checkRow(), ...providers.rows(), ...providers.byProvider());
      items.push({ kind: "blank" });
      items.push({ kind: "heading", text: "About" });
      items.push({
        kind: "row",
        id: "welcome",
        label: "Welcome page",
        value: "agents and import",
        run: options.showWelcome,
      });
      return { title: "updates", items };
    },
  };
}
