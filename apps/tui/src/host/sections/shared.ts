import type { TuiClient } from "../../connection.ts";

// Helpers the settings sections share: reading the MC's JSON (settings calls
// are not decoded, see `settingsClient.ts`) and the machines a page can reach.

/** An `Option` as the MC sends it (`{_tag: "Some", value}`), a decoded one, or a bare value. */
export function optionValue<T>(option: unknown): T | null {
  if (option === null || option === undefined) return null;
  if (typeof option === "object" && "_tag" in option) {
    const tagged = option as { readonly _tag: string; readonly value?: T };
    return tagged._tag === "Some" ? (tagged.value ?? null) : null;
  }
  return option as T;
}

export const errorText = (error: unknown): string =>
  error instanceof Error ? error.message : String(error);

/**
 * An address the user may be sent to: HTTP or HTTPS, never a script or an app's own scheme,
 * and nothing in it that would not show or would break the line it is shown on.
 */
export const isWebLink = (url: string): boolean => /^https?:\/\/[^\s\p{Cc}\p{Cf}]+$/iu.test(url);

export function formatBytes(bytes: number): string {
  if (bytes >= 1024 ** 3) return `${(bytes / 1024 ** 3).toFixed(1)} GB`;
  if (bytes >= 1024 ** 2) return `${Math.round(bytes / 1024 ** 2)} MB`;
  if (bytes >= 1024) return `${Math.round(bytes / 1024)} KB`;
  return `${bytes} B`;
}

/** Bytes in the units a person reads: "512 B", "1.5 MB". */
export function sizeText(bytes: number): string {
  const units = ["B", "KB", "MB", "GB", "TB"];
  let value = bytes;
  let unit = 0;
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit += 1;
  }
  return unit === 0 ? `${bytes} B` : `${value.toFixed(1)} ${units[unit]}`;
}

export const formatPercent = (value: number): string => `${value.toFixed(1)}%`;

export const plural = (count: number, one: string, many = `${one}s`): string =>
  `${count} ${count === 1 ? one : many}`;

/**
 * Which of a page's requests a reply may still act on. `next(kind)` starts a request of a
 * kind and voids the older ones of that kind; `held(kind)` takes the one in force without
 * voiding it (an action about what the page shows now); `voidAll()` voids every one (the
 * page closed). Each returns a check that is true while its request is still in force.
 */
export function tickets<Kind extends string>() {
  let epoch = 0;
  const newest = new Map<Kind, number>();
  const held = (kind: Kind) => {
    const at = epoch;
    const mine = newest.get(kind) ?? 0;
    return () => at === epoch && (newest.get(kind) ?? 0) === mine;
  };
  return {
    held,
    next: (kind: Kind) => {
      newest.set(kind, (newest.get(kind) ?? 0) + 1);
      return held(kind);
    },
    voidAll: () => {
      epoch += 1;
    },
  };
}

/** A machine settings can reach through this MC: itself or another member of its cluster. */
export interface Machine {
  readonly id: string;
  readonly label: string;
  /** The MC the terminal is connected to. */
  readonly local: boolean;
  readonly online: boolean;
  readonly version: string | null;
  /** What its server can do; null for a cluster member, which is asked itself (`readCapabilities`). */
  readonly capabilities: Readonly<Record<string, unknown>> | null;
  /** How the desktop app or a service hosts it, when the MC says. */
  readonly host: string | null;
}

/** The MC the terminal is connected to, for the calls that need nothing else of it. */
export const LOCAL: Machine = {
  id: "local",
  label: "This machine",
  local: true,
  online: true,
  version: null,
  capabilities: null,
  host: null,
};

interface WireDescriptor {
  readonly environmentId?: string;
  readonly label?: string;
  readonly serverVersion?: string;
  readonly capabilities?: Readonly<Record<string, unknown>>;
  readonly host?: string;
}

const machineOf = (
  descriptor: WireDescriptor,
  fallback: { readonly id: string; readonly label: string },
  local: boolean,
  online: boolean,
): Machine => ({
  id: descriptor.environmentId ?? fallback.id,
  label: descriptor.label ?? fallback.label,
  local,
  online,
  version: descriptor.serverVersion ?? null,
  capabilities: descriptor.capabilities ?? null,
  host: descriptor.host ?? null,
});

/**
 * This machine first, then the other members of its cluster, without the ones the user switched
 * off. A server that is not clustered has just itself.
 */
export async function readMachines(client: TuiClient): Promise<Machine[]> {
  const config = await client.getServerConfig().catch(() => null);
  const local = machineOf(
    { capabilities: {}, ...(config?.environment as WireDescriptor | undefined) },
    { id: "local", label: "This machine" },
    true,
    true,
  );
  const machines = [local];
  const add = (machine: Machine) => {
    if (!machines.some((known) => known.id === machine.id)) machines.push(machine);
  };
  const cluster = await client.clusterStatus().catch(() => null);
  if (cluster?.clustered) {
    for (const member of cluster.members) {
      if (member.off) continue;
      add(
        machineOf(
          member.version ? { serverVersion: member.version } : {},
          { id: member.id, label: member.label },
          false,
          member.connected,
        ),
      );
    }
  }
  return machines;
}

/**
 * The host's one list of machines, which follows them as they come and go. `read` asks
 * the MC again and resolves with what it says; whenever a read finds the list changed,
 * each `follow`er hears the new one. The host reads it when the MC says the cluster
 * changed and when a connection comes up; a page reads it when it opens.
 */
export interface MachineList {
  readonly read: () => Promise<Machine[]>;
  /**
   * Called with every list that differs from the last one read, and at once with the one
   * already known. Every delivery passes the same guard, so a stale read never lands.
   */
  readonly follow: (onChange: (machines: ReadonlyArray<Machine>) => void) => () => void;
}

export function createMachineList(client: TuiClient): MachineList {
  const followers = new Set<(machines: ReadonlyArray<Machine>) => void>();
  let last: string | null = null;
  let known: Machine[] | null = null;
  // Reads answer concurrently: only the latest one asked tells the followers.
  let generation = 0;
  return {
    read: async () => {
      const asked = ++generation;
      const machines = await readMachines(client);
      const seen = JSON.stringify(machines);
      if (asked === generation && seen !== last) {
        last = seen;
        known = machines;
        for (const onChange of followers) onChange(machines);
      }
      return machines;
    },
    follow: (onChange) => {
      followers.add(onChange);
      if (known) onChange(known);
      return () => {
        followers.delete(onChange);
      };
    },
  };
}

/** A machine's settings document and the version a write must name (`hal-c2.readSettings`). */
export interface SettingsDocument {
  readonly settings: Readonly<Record<string, unknown>>;
  readonly version: number;
}

/** The environment a call addresses: nothing for the MC the terminal is connected to. */
export const environmentOf = (machine: Machine): string | undefined =>
  machine.local ? undefined : machine.id;

export const readSettings = (client: TuiClient, machine: Machine): Promise<SettingsDocument> =>
  client.mcCall<SettingsDocument>("hal-c2.readSettings", {}, environmentOf(machine));

/**
 * Change a machine's settings: read them, apply `change`, and write them back
 * naming the version read. Another client's write in between sends it round again.
 * A `change` that returns null has nothing to write. Resolves with the settings as the
 * machine holds them then.
 */
export async function changeSettings(
  client: TuiClient,
  machine: Machine,
  change: (settings: Readonly<Record<string, unknown>>) => Record<string, unknown> | null,
): Promise<Readonly<Record<string, unknown>>> {
  for (let attempt = 0; ; attempt += 1) {
    const current = await readSettings(client, machine);
    const settings = change(current.settings);
    if (settings === null) return current.settings;
    try {
      await client.mcCall(
        "hal-c2.writeSettings",
        { settings, version: current.version },
        environmentOf(machine),
      );
      return settings;
    } catch (error) {
      if (attempt >= 3 || errorText(error) !== "settings changed") throw error;
    }
  }
}
