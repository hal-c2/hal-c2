import { lostUnanswered } from "@hal-c2/client-runtime/rpc";

import type { SectionHost, SectionItem } from "../settingsSections.ts";
import { environmentOf, errorText, type Machine, plural } from "./shared.ts";

// The provider updates of every machine, for the pages that offer them (Updates and
// Providers). What a row says comes from the MC's own entry for the provider
// (`versionAdvisory`, `updateState`), so an open client and one opened later show the same;
// only what this terminal asked for and has no entry for yet is kept here.

export interface WireProviderUpdate {
  readonly instanceId: string;
  readonly driver: string;
  readonly displayName?: string;
  readonly enabled?: boolean;
  readonly versionAdvisory?: {
    readonly status: string;
    readonly currentVersion: string | null;
    readonly latestVersion: string | null;
    readonly canUpdate?: boolean;
  } | null;
  readonly compatibilityAdvisory?: { readonly latestVersionStatus?: string } | null;
  readonly updateState?: { readonly status: string; readonly message: string | null } | null;
}

/** How an update went, in the words its row shows. */
interface Outcome {
  readonly text: string;
  readonly ok: boolean;
}

/** One provider of one machine. */
interface Entry {
  readonly machine: Machine;
  readonly provider: WireProviderUpdate;
  readonly id: string;
}

const keyOf = (machine: Machine) => environmentOf(machine) ?? "";
const providerName = (provider: WireProviderUpdate) => provider.displayName ?? provider.driver;

/** What a provider update came to on a machine, from the state the MC reports for it. */
export function providerOutcome(provider: WireProviderUpdate | undefined): Outcome {
  const state = provider?.updateState;
  if (state?.status === "succeeded") return { text: "Updated", ok: true };
  // The MC says why an update changed nothing, unless there was nothing newer.
  if (state?.status === "unchanged") {
    return state.message === null
      ? { text: "Already up to date", ok: true }
      : { text: `Not updated: ${state.message}`, ok: false };
  }
  return { text: `Failed: ${state?.message ?? "the update did not finish."}`, ok: false };
}

/** Behind its latest release, which this HAL-C2 can run; a provider turned off is left alone. */
const isBehind = (provider: WireProviderUpdate) =>
  provider.enabled !== false &&
  provider.versionAdvisory?.status === "behind_latest" &&
  !["broken", "unsupported"].includes(provider.compatibilityAdvisory?.latestVersionStatus ?? "");

/** Being updated, by any client, or waiting for its turn. */
const isUpdating = (provider: WireProviderUpdate) =>
  ["queued", "running"].includes(provider.updateState?.status ?? "");

/** What the MC still holds of an update that did not bring the provider up to date, or null. */
const unresolved = (provider: WireProviderUpdate): Outcome | null =>
  ["failed", "unchanged"].includes(provider.updateState?.status ?? "") &&
  !providerOutcome(provider).ok
    ? providerOutcome(provider)
    : null;

/** The machine's own entry says how the provider stands, in place of `outcome`. */
const speaksFor = (provider: WireProviderUpdate, outcome: Outcome) =>
  // One that is up to date says nothing more, so what this page did to it stays in view.
  isBehind(provider) ? provider.updateState != null : !outcome.ok;

export interface ProviderUpdates {
  /** The page opened: what earlier ones asked for is no longer listed once it is over. */
  readonly open: () => void;
  /** The machines to cover; those of the ones online that were not are followed. */
  readonly cover: (machines: ReadonlyArray<Machine>) => void;
  /** This machine's entries, as the page that follows them is told. */
  readonly told: (providers: ReadonlyArray<WireProviderUpdate>) => void;
  /**
   * Asks every machine online for its entries, checked anew when `check`. One that cannot say
   * has a line for it and holds up no other; resolves with how many there were.
   */
  readonly read: (how: { readonly check: boolean }) => Promise<number>;
  /**
   * Has every machine online that `can` read its providers' newest releases again, probing no
   * provider. Each is offered what it found as it answers; resolves, once all have, with the
   * names of those asked and of those that could not. Null while an earlier check is out.
   */
  readonly checkVersions: (can: (machine: Machine) => boolean) => Promise<{
    readonly asked: ReadonlyArray<string>;
    readonly failed: ReadonlyArray<string>;
  } | null>;
  /** The machines whose check is still out, by name. */
  readonly checking: () => ReadonlyArray<string>;
  readonly close: () => void;
  /** Each provider that is behind or being updated, and each machine that did not say. */
  readonly rows: () => SectionItem[];
  /** The same provider behind on several machines, updated on all of them at once. */
  readonly byProvider: () => SectionItem[];
  /** "3 updates on 2 machines", or null while there is none to start. */
  readonly summary: () => string | null;
  readonly updateAll: () => void;
}

export function providerUpdates(
  host: SectionHost,
  /** Whether this session may update providers, as far as is known. */
  allowed: () => boolean,
): ProviderUpdates {
  const { client } = host;
  let machines: ReadonlyArray<Machine> = [];
  /** By machine key: what it last told, and how often it did. */
  const known = new Map<string, ReadonlyArray<WireProviderUpdate>>();
  const tells = new Map<string, number>();
  /** Why a machine's last read brought nothing. */
  const failures = new Map<string, string>();
  const following = new Map<string, () => void>();
  /** By entry id: the calls that are out, and what one came to that its machine has not told. */
  const asking = new Set<string>();
  const outcomes = new Map<string, Outcome>();
  /** The machines asked for their newest releases that have not answered, by key. */
  const checks = new Map<string, string>();

  const idOf = (key: string, instanceId: string) => `${key}\u0000${instanceId}`;

  const tell = (key: string, providers: ReadonlyArray<WireProviderUpdate>) => {
    known.set(key, providers);
    tells.set(key, (tells.get(key) ?? 0) + 1);
    failures.delete(key);
    for (const provider of providers) {
      const id = idOf(key, provider.instanceId);
      const outcome = outcomes.get(id);
      if (outcome !== undefined && speaksFor(provider, outcome)) outcomes.delete(id);
    }
    host.refresh();
  };

  const cover = (next: ReadonlyArray<Machine>) => {
    machines = next;
    const reachable = new Set(
      next.filter((machine) => !machine.local && machine.online).map((machine) => keyOf(machine)),
    );
    for (const [key, stop] of following) {
      if (reachable.has(key)) continue;
      stop();
      following.delete(key);
      known.delete(key);
      failures.delete(key);
    }
    for (const key of reachable) {
      if (following.has(key)) continue;
      const stop = client.subscribeProviders?.(
        (providers) => tell(key, providers as unknown as ReadonlyArray<WireProviderUpdate>),
        key,
      );
      following.set(key, stop ?? (() => {}));
    }
  };

  const online = () => machines.filter((machine) => machine.online);
  const refreshed = async (machine: Machine, how: { readonly latestVersionsOnly?: true } = {}) =>
    (
      await client.mcCall<{ readonly providers?: unknown }>(
        "server.refreshProviders",
        how,
        environmentOf(machine),
      )
    ).providers;

  /** Takes the entries a machine answers with, or why it has none; false when it has none. */
  const take = async (machine: Machine, answer: Promise<unknown>): Promise<boolean> => {
    const key = keyOf(machine);
    const before = tells.get(key);
    // What the machine told meanwhile is newer than an answer asked for before it.
    const overtaken = () =>
      tells.get(key) !== before || !online().some(({ id }) => id === machine.id);
    try {
      const providers = await answer;
      if (!overtaken()) tell(key, (providers ?? []) as ReadonlyArray<WireProviderUpdate>);
      return true;
    } catch (cause) {
      if (!overtaken()) {
        failures.set(key, errorText(cause));
        host.refresh();
      }
      return false;
    }
  };

  const read = async ({ check }: { readonly check: boolean }) => {
    const took = await Promise.all(
      online().map((machine) =>
        take(
          machine,
          machine.local && !check
            ? client.getServerConfig().then(({ providers }) => providers)
            : refreshed(machine),
        ),
      ),
    );
    return took.filter((told) => !told).length;
  };

  const checkVersions = async (can: (machine: Machine) => boolean) => {
    if (checks.size > 0) return null;
    const asked = online().filter(can);
    for (const machine of asked) checks.set(keyOf(machine), machine.label);
    host.refresh();
    const took = await Promise.all(
      asked.map(async (machine) => {
        const told = await take(machine, refreshed(machine, { latestVersionsOnly: true }));
        checks.delete(keyOf(machine));
        host.refresh();
        return told;
      }),
    );
    return {
      asked: asked.map(({ label }) => label),
      failed: asked.filter((_, at) => !took[at]).map(({ label }) => label),
    };
  };

  const entries = (): Entry[] =>
    machines
      .filter((machine) => machine.online)
      .flatMap((machine) =>
        (known.get(keyOf(machine)) ?? []).map((provider) => ({
          machine,
          provider,
          id: idOf(keyOf(machine), provider.instanceId),
        })),
      );
  const busy = ({ provider, id }: Entry) => asking.has(id) || isUpdating(provider);
  const startable = (entry: Entry) =>
    allowed() &&
    isBehind(entry.provider) &&
    entry.provider.versionAdvisory?.canUpdate !== false &&
    outcomes.get(entry.id)?.ok !== true &&
    !busy(entry);

  /**
   * Keeps what an update of `entry` came to, unless the machine told since it was asked how
   * the provider stands: that is newer than this answer. Returns whether the provider is
   * still behind, as far as is known.
   */
  const conclude = ({ machine, provider, id }: Entry, outcome: Outcome): boolean => {
    const now = known
      .get(keyOf(machine))
      ?.find(({ instanceId }) => instanceId === provider.instanceId);
    const told =
      now !== undefined &&
      !isUpdating(now) &&
      (!isBehind(now) || JSON.stringify(now.updateState) !== JSON.stringify(provider.updateState));
    if (!told || !speaksFor(now, outcome)) outcomes.set(id, outcome);
    return now === undefined || isBehind(now);
  };

  /** `among` several, a failure names the provider and the machine it is about. */
  const update = async (entry: Entry, among = false): Promise<void> => {
    const { machine, provider, id } = entry;
    if (!startable(entry)) return;
    asking.add(id);
    outcomes.delete(id);
    host.refresh();
    const where = `${providerName(provider)} on ${machine.label}`;
    const failed = (text: string) => host.status(among ? `${where}: ${text}` : text, "error");
    try {
      const reply = await client.mcCall<{ readonly providers?: ReadonlyArray<WireProviderUpdate> }>(
        "server.updateProvider",
        { provider: provider.driver, instanceId: provider.instanceId },
        environmentOf(machine),
      );
      const outcome = providerOutcome(
        reply.providers?.find((answered) => answered.instanceId === provider.instanceId),
      );
      const still = conclude(entry, outcome);
      // A failed update says why where the user looks, not only in its row.
      if (!outcome.ok && still) failed(outcome.text.replace(/^(Failed|Not updated): /, ""));
    } catch (cause) {
      // The machine goes on with an update nobody waits for: its entry tells how that ends.
      if (lostUnanswered(cause)) {
        host.status(`${where}: no answer came about the update, which may go on there.`);
      } else if (conclude(entry, { text: `Failed: ${errorText(cause)}`, ok: false })) {
        failed(errorText(cause));
      }
    }
    asking.delete(id);
    host.refresh();
  };
  const updateEach = (list: ReadonlyArray<Entry>) =>
    void host.track(Promise.all(list.map((entry) => update(entry, list.length > 1))));

  const row = (entry: Entry): SectionItem[] => {
    const { machine, provider, id } = entry;
    const outcome = outcomes.get(id) ?? unresolved(provider);
    if (!isBehind(provider) && !busy(entry) && outcome === null) return [];
    const advisory = provider.versionAdvisory;
    const versions = `${advisory?.currentVersion ?? "?"} → ${advisory?.latestVersion ?? "latest"}`;
    const base = {
      kind: "row" as const,
      id: `provider-${machine.id}\u0000${provider.instanceId}`,
      label: `${providerName(provider)} on ${machine.label}`,
    };
    if (busy(entry)) return [{ ...base, value: `${versions} · Updating…`, tone: "warning" }];
    const run = startable(entry) ? { run: () => updateEach([entry]) } : {};
    if (outcome !== null) {
      return [
        {
          ...base,
          value: outcome.text + ("run" in run ? ` · ${versions} · Update again` : ""),
          tone: outcome.ok ? "success" : "error",
          ...run,
        },
      ];
    }
    const how = !allowed()
      ? "This session may not update it"
      : advisory?.canUpdate === false
        ? "Cannot be updated from here"
        : "Update";
    return [{ ...base, value: `${versions} · ${how}`, tone: "warning", ...run }];
  };

  return {
    open: () => outcomes.clear(),
    cover,
    told: (providers) => tell("", providers),
    read,
    checkVersions,
    checking: () => [...checks.values()],
    close: () => {
      for (const stop of following.values()) stop();
      following.clear();
      known.clear();
      failures.clear();
      machines = [];
    },
    rows: () => {
      const items = entries().flatMap(row);
      const silent: SectionItem[] = [];
      for (const machine of machines) {
        const failure = failures.get(keyOf(machine));
        if (!machine.online) {
          silent.push({ kind: "note", text: `${machine.label} is offline.`, tone: "dim" });
        } else if (failure !== undefined) {
          silent.push({
            kind: "note",
            text: `${machine.label} could not check its providers: ${failure}`,
            tone: "error",
          });
        } else if (!known.has(keyOf(machine))) {
          silent.push({
            kind: "note",
            text: `${machine.label} has not told its providers yet.`,
            tone: "dim",
          });
        }
      }
      if (items.length === 0 && silent.length < machines.length) {
        const every = silent.length === 0 ? "Every provider" : "Every other provider";
        items.push({ kind: "note", text: `${every} is on its latest release.` });
      }
      return [...items, ...silent];
    },
    byProvider: () => {
      const drivers = new Map<string, Entry[]>();
      for (const entry of entries().filter(startable)) {
        const { driver } = entry.provider;
        drivers.set(driver, [...(drivers.get(driver) ?? []), entry]);
      }
      return [...drivers].flatMap(([driver, list]): SectionItem[] => {
        const count = new Set(list.map(({ machine }) => machine.id)).size;
        if (count < 2) return [];
        return [
          {
            kind: "row",
            id: `provider-all-${driver}`,
            label: `Update ${providerName(list[0]!.provider)} on ${count} machines`,
            tone: "accent",
            run: () => updateEach(list),
          },
        ];
      });
    },
    summary: () => {
      const list = entries().filter(startable);
      if (list.length === 0) return null;
      const count = new Set(list.map(({ machine }) => machine.id)).size;
      return `${plural(list.length, "update")} on ${plural(count, "machine")}`;
    },
    updateAll: () => updateEach(entries().filter(startable)),
  };
}
