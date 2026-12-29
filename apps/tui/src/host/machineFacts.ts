import {
  type EnvironmentMachineKind,
  type LowDrive,
  resolveEnvironmentMachineKind,
  type ServerConfig,
} from "@hal-c2/contracts";
import type { ShellNotification } from "@hal-c2/contracts/shell";

import type { TuiClient } from "../connection.ts";
import { pathLine, printable } from "../controlCharacters.ts";
import { environmentOf, type Machine, type MachineList } from "./sections/shared.ts";

/** What a machine's MC says of the machine itself, as its config last had it. */
export interface MachineFacts {
  /** Every machine with drives below their limit, this one first. */
  readonly lowDrives: () => ReadonlyArray<{
    readonly machine: Machine;
    readonly drives: ReadonlyArray<LowDrive>;
  }>;
  /** How the machine describes itself; undefined while it has not said. */
  readonly environment: (machine: Machine) => ServerConfig["environment"] | undefined;
  /** What to draw it as: the user's pick, else what it runs on; a server while it has not said. */
  readonly kind: (machine: Machine | null) => EnvironmentMachineKind;
  /** Whether a machine's server can do `capability`; false while it has not said. */
  readonly can: (machine: Machine, capability: string) => boolean;
  /** Whether a machine lists the plugin and does not run it; false while it has not said. */
  readonly pluginOff: (machine: Machine, id: string) => boolean;
  /** The machine by its environment id, this one for none; null for one not in reach. */
  readonly machine: (id: string | undefined) => Machine | null;
  /** Hears whenever what a machine says changed, until the returned stop. */
  readonly follow: (changed: () => void) => () => void;
}

/** Bytes of a drive as the MC and the limits set for it count them: "40 GB" is 40 × 10⁹. */
export const driveSize = (bytes: number): string =>
  `${(bytes / 1e9).toFixed(1).replace(/\.0$/, "")} GB`;

/** What is wrong with a drive, what matters first: "40 GB free on /home, limit 50 GB". */
export const lowDriveText = (drive: LowDrive): string =>
  `${driveSize(drive.freeBytes)} free on ${pathLine(drive.mount)}, limit ${driveSize(drive.limitBytes)}`;

const alertId = (machine: Machine, mount: string) => `low-drive:${machine.id}:${mount}`;

/**
 * Follows what each machine in reach says of itself. A drive that falls below its limit is an
 * alert (`alerts`) until it recovers, its machine goes away, or the user dismisses it; one
 * dismissed is told again only after it recovered. An MC that knows no limits says nothing.
 */
export function createMachineFacts(options: {
  readonly client: TuiClient;
  readonly machines: MachineList;
  readonly openStorage: () => void;
}) {
  const { client } = options;
  const followers = new Set<() => void>();
  const changed = () => followers.forEach((follower) => follower());
  let machines: ReadonlyArray<Machine> = [];
  const said = new Map<string, Pick<ServerConfig, "lowDrives" | "environment" | "settings">>();
  const following = new Map<string, () => void>();
  /** The plugins each machine has and does not run, by machine. */
  const pluginsOff = new Map<string, ReadonlySet<string>>();
  const dismissed = new Set<string>();

  const lowDrives: MachineFacts["lowDrives"] = () =>
    machines.flatMap((machine) => {
      const drives = said.get(machine.id)?.lowDrives ?? [];
      return drives.length === 0 ? [] : [{ machine, drives }];
    });

  const stop = (id: string) => {
    following.get(id)?.();
    following.delete(id);
    said.delete(id);
    pluginsOff.delete(id);
  };
  const unfollow = options.machines.follow((next) => {
    machines = next;
    const reachable = new Set(next.filter(({ online }) => online).map(({ id }) => id));
    for (const id of following.keys()) if (!reachable.has(id)) stop(id);
    for (const machine of next) {
      if (!reachable.has(machine.id) || following.has(machine.id)) continue;
      // Taken before it is followed: a stream may answer at once.
      following.set(machine.id, () => {});
      const stopPlugins = client.subscribePlugins((plugins) => {
        const off = plugins.filter(({ status }) => status !== "running").map(({ id }) => id);
        const known = pluginsOff.get(machine.id);
        if (off.length === (known?.size ?? 0) && off.every((id) => known?.has(id))) return;
        pluginsOff.set(machine.id, new Set(off));
        changed();
      }, environmentOf(machine));
      const stopConfig = client.subscribeConfig?.((config) => {
        said.set(machine.id, config);
        const low = new Set((config.lowDrives ?? []).map(({ mount }) => alertId(machine, mount)));
        for (const id of dismissed)
          if (id.startsWith(alertId(machine, "")) && !low.has(id)) dismissed.delete(id);
        changed();
      }, environmentOf(machine));
      following.set(machine.id, () => {
        stopPlugins();
        stopConfig?.();
      });
    }
    changed();
  });

  const alerts = (): ReadonlyArray<ShellNotification> =>
    lowDrives().flatMap(({ machine, drives }) =>
      drives
        .map((drive) => ({ drive, id: alertId(machine, drive.mount) }))
        .filter(({ id }) => !dismissed.has(id))
        .map(({ drive, id }) => ({
          id,
          type: "warning" as const,
          title: `Low drive on ${printable(machine.label)}`,
          description: lowDriveText(drive),
          updateKey: 0,
          actions: [{ id: "storage", label: "Storage", primary: true }],
        })),
    );

  return {
    lowDrives,
    environment: (machine) => said.get(machine.id)?.environment,
    kind: (machine) => resolveEnvironmentMachineKind((machine && said.get(machine.id)) ?? null),
    can: (machine, capability) =>
      (said.get(machine.id)?.environment?.capabilities as Record<string, unknown> | undefined)?.[
        capability
      ] === true,
    pluginOff: (machine, id) => pluginsOff.get(machine.id)?.has(id) === true,
    machine: (id) =>
      machines.find((machine) => (id === undefined ? machine.local : machine.id === id)) ?? null,
    follow: (follower) => {
      followers.add(follower);
      return () => void followers.delete(follower);
    },
    alerts,
    /** Dismisses an alert of a drive, or does what it offers; false for any other alert. */
    dispatch: (action: string, id: unknown): boolean => {
      if (action !== "notification.dismiss" && action !== "notification.action") return false;
      if (!alerts().some((alert) => alert.id === id)) return false;
      dismissed.add(id as string);
      changed();
      if (action === "notification.action") options.openStorage();
      return true;
    },
    dispose: () => {
      unfollow();
      for (const id of following.keys()) stop(id);
    },
  } satisfies MachineFacts & Record<string, unknown>;
}
