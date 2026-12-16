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

export function formatBytes(bytes: number): string {
  if (bytes >= 1024 ** 3) return `${(bytes / 1024 ** 3).toFixed(1)} GB`;
  if (bytes >= 1024 ** 2) return `${Math.round(bytes / 1024 ** 2)} MB`;
  if (bytes >= 1024) return `${Math.round(bytes / 1024)} KB`;
  return `${bytes} B`;
}

export const formatPercent = (value: number): string => `${value.toFixed(1)}%`;

export const plural = (count: number, one: string, many = `${one}s`): string =>
  `${count} ${count === 1 ? one : many}`;

/** A machine settings can reach through this MC: itself, a cluster member or a linked environment. */
export interface Machine {
  readonly id: string;
  readonly label: string;
  /** The MC the terminal is connected to. */
  readonly local: boolean;
  readonly online: boolean;
  readonly version: string | null;
  /** What its server can do; null when this MC does not know (a cluster member). */
  readonly capabilities: Readonly<Record<string, unknown>> | null;
  /** How the desktop app or a service hosts it, when the MC says. */
  readonly host: string | null;
  /** What this MC's link to it may do there; null when nothing narrows it (this machine). */
  readonly scopes: ReadonlyArray<string> | null;
}

/** False when the link to a machine was paired for reading only. */
export const canChange = (machine: Machine): boolean =>
  machine.scopes === null || machine.scopes.includes("orchestration:operate");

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
  scopes: ReadonlyArray<string> | null = null,
): Machine => ({
  id: descriptor.environmentId ?? fallback.id,
  label: descriptor.label ?? fallback.label,
  local,
  online,
  version: descriptor.serverVersion ?? null,
  capabilities: descriptor.capabilities ?? null,
  host: descriptor.host ?? null,
  scopes,
});

/**
 * This machine first, then the environments its MC is linked to and the other
 * members of its cluster. A server that knows neither (an older one) has just itself.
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
  type WireLink = {
    readonly environment?: WireDescriptor;
    readonly online?: boolean;
    readonly scopes?: ReadonlyArray<string>;
  };
  const links = await client
    .mcCall<ReadonlyArray<WireLink>>("hal-c2.environmentLinks", {})
    .catch((): ReadonlyArray<WireLink> => []);
  for (const link of Array.isArray(links) ? links : []) {
    const descriptor = link.environment ?? {};
    if (!descriptor.environmentId) continue;
    add(
      machineOf(
        descriptor,
        { id: descriptor.environmentId, label: descriptor.environmentId },
        false,
        link.online === true,
        Array.isArray(link.scopes) ? link.scopes : null,
      ),
    );
  }
  const cluster = await client.clusterStatus().catch(() => null);
  if (cluster?.clustered) {
    for (const member of cluster.members) {
      add(machineOf({}, { id: member.id, label: member.label }, false, member.connected));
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
 */
export async function changeSettings(
  client: TuiClient,
  machine: Machine,
  change: (settings: Readonly<Record<string, unknown>>) => Record<string, unknown>,
): Promise<void> {
  for (let attempt = 0; ; attempt += 1) {
    const current = await readSettings(client, machine);
    try {
      await client.mcCall(
        "hal-c2.writeSettings",
        { settings: change(current.settings), version: current.version },
        environmentOf(machine),
      );
      return;
    } catch (error) {
      if (attempt >= 3 || errorText(error) !== "settings changed") throw error;
    }
  }
}
