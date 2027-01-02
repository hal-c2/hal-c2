import type { StoreSpaceStatus } from "@hal-c2/contracts";

import type { MachineFacts } from "../machineFacts.ts";
import type { SectionHost, SectionItem, SettingsSection } from "../settingsSections.ts";
import { registeredDirectories } from "./registeredDirectories.ts";
import {
  changeSettings,
  errorText,
  type Machine,
  environmentOf,
  readSettings,
  type SettingsDocument,
  sizeText,
} from "./shared.ts";

/** A cleanup rule: on or off, or a number of days (null is off). */
export type StorageValue = boolean | number | null;

interface Rule {
  readonly key: string;
  readonly label: string;
  readonly days: boolean;
  /** The days a rule that was never set reads as; without it the rule starts off. */
  readonly unset?: number;
  /** The fewest days it takes (1 unless said). */
  readonly min?: number;
  /** What turning it on deletes, asked first: it takes folders HAL-C2 did not make. */
  readonly warning?: string;
}

/** The most days a rule takes: ten years. */
const MAX_DAYS = 3650;

/** The MC's cleanup rules (`settings.storageCleanup`). */
export const STORAGE_RULES: ReadonlyArray<Rule> = [
  { key: "worktreeOnDelete", label: "Delete worktrees with deleted threads", days: false },
  { key: "worktreeAfterDays", label: "Delete inactive worktrees", days: true },
  { key: "worktreeOnMerge", label: "Delete merged worktrees", days: false },
  { key: "worktreeUnchanged", label: "Delete unchanged worktrees", days: false },
  {
    key: "threadDirectoriesOnMerge",
    label: "Delete registered directories of merged threads",
    days: false,
    warning:
      "Each directory an agent registered to its thread is deleted with everything in it once all the thread's pull requests are merged or closed. Those of threads already done go right away.",
  },
  {
    key: "worktreeSettledAfterDays",
    label: "Delete worktrees of settled threads",
    days: true,
    min: 0,
  },
  { key: "browserArtifactsAfterDays", label: "Delete old browser artifacts", days: true },
  { key: "logsAfterDays", label: "Delete old rotated logs", days: true },
  {
    key: "threadTempAfterDays",
    label: "Delete idle threads' temporary files",
    days: true,
    unset: 7,
  },
];

/** What local changes keep a worktree (`storageCleanup.worktreeKeepWhen`), the default first. */
export const KEEP_WHEN: ReadonlyArray<{ readonly value: string; readonly label: string }> = [
  { value: "any-local-files", label: "Any local files" },
  { value: "uncommitted-changes", label: "Uncommitted changes" },
  { value: "tracked-changes", label: "Edited tracked files" },
];

/** A machine's choice of what keeps a worktree; one this client does not know reads as the default. */
export function keepWhenOf(document: SettingsDocument): string {
  const { worktreeKeepWhen } = (document.settings.storageCleanup ?? {}) as {
    worktreeKeepWhen?: string;
  };
  return KEEP_WHEN.some((choice) => choice.value === worktreeKeepWhen)
    ? worktreeKeepWhen!
    : KEEP_WHEN[0]!.value;
}

/** One row of a Delete now report (`hal-c2.deleteStorageNow`). */
export interface CleanupEntry {
  readonly outcome: "removed" | "kept" | "failed";
  readonly reason?: string | null;
  readonly path?: string | null;
  readonly threadTitle?: string | null;
  readonly bytes?: number | null;
  /** The machine, its checkout and the full folder (upstream #20211). */
  readonly machine?: string | null;
  readonly projectPath?: string | null;
}

/** What Delete now did on one machine; null entries while it runs. */
interface LastRun {
  readonly label: string;
  entries: ReadonlyArray<CleanupEntry> | null;
  bytesRecovered: number;
  error: string | null;
}

const GIB = 1024 ** 3;

/** One machine's row of the store reclaim notice. */
export interface ReclaimRow {
  readonly machine: Machine;
  readonly reclaimable: number;
  /** "2.7 GiB" */
  readonly size: string;
  readonly command: string;
  readonly canReclaim: boolean;
  /** About how many minutes its MC is away while it rewrites the store. */
  readonly offlineMinutes: number;
  readonly failure: string;
}

/**
 * The reclaim notice's rows: the machines whose MC suggests reclaiming its
 * store's space, or whose last reclaim failed, largest first (upstream #22575).
 */
export function reclaimRows(
  machines: ReadonlyArray<Machine>,
  statuses: ReadonlyMap<string, StoreSpaceStatus | null>,
): ReclaimRow[] {
  return machines
    .flatMap((machine) => {
      const status = statuses.get(machine.id);
      const failure = status?.reclaimFailure ?? "";
      if (!status || (!status.suggestReclaim && failure === "")) return [];
      const live = Math.max(0, status.storeBytes - status.reclaimableBytes);
      return [
        {
          machine,
          reclaimable: status.reclaimableBytes,
          size: `${(status.reclaimableBytes / GIB).toFixed(1)} GiB`,
          command: status.doctorCommand,
          canReclaim: status.canReclaim,
          offlineMinutes: Math.max(1, Math.ceil(live / GIB / 2)),
          failure,
        },
      ];
    })
    .sort((a, b) => b.reclaimable - a.reclaimable);
}

const RECLAIM_NOTICE =
  "These databases still hold space freed by history cleanup. Run the command on each machine to reclaim it, or reclaim it from here: the MC stops, rebuilds its database, and starts again.";

const UPDATE_NOTICE =
  "Update the selected environments to use storage cleanup, or choose a machine that supports it.";

/** What a rule reads across the machines in scope: their one value, or mixed. */
export function ruleValue(
  rule: Rule,
  documents: ReadonlyArray<SettingsDocument>,
): { readonly mixed: boolean; readonly value: StorageValue } {
  const values = documents.map((document) => {
    const cleanup = (document.settings.storageCleanup ?? {}) as Record<string, StorageValue>;
    const value = cleanup[rule.key];
    return value === undefined && rule.unset !== undefined
      ? rule.unset
      : (value ?? (rule.days ? null : false));
  });
  const first = values[0] ?? (rule.days ? null : false);
  return { mixed: values.some((value) => value !== first), value: first };
}

/** Where new worktrees go on a machine (`settings.worktreesDirectory`); "" is the default. */
export function worktreeLocationOf(document: SettingsDocument): string {
  const { worktreesDirectory } = document.settings as { worktreesDirectory?: string };
  return typeof worktreesDirectory === "string" ? worktreesDirectory : "";
}

function folderOf(document: SettingsDocument): string {
  const { temporaryFilesFolder } = (document.settings.storageCleanup ?? {}) as {
    temporaryFilesFolder?: string;
  };
  return temporaryFilesFolder ?? "";
}

/**
 * Storage settings: the rules by which the MC removes worktrees and old files
 * it made. They are read from and written to one machine or all of them; a
 * rule the machines disagree on reads "mixed" until it is set.
 */
export function storageSection(
  host: SectionHost,
  options: {
    readonly facts: MachineFacts;
    readonly after: (ms: number, run: () => void) => () => void;
  },
): SettingsSection {
  const { client } = host;
  let machines: Machine[] = [];
  /** The machine in scope; null is all of them. Starts on this machine. */
  let scope: string | null = null;
  let scopeChosen = false;
  const documents = new Map<string, SettingsDocument>();
  let error: string | null = null;
  /** Machines the last change could not reach. */
  let failed: string[] = [];
  let loading = true;
  /** Counts the page's reads: only the latest one asked is shown. */
  let generation = 0;
  /** Counts openings: what a change came to is told on the page it was made on. */
  let opening = 0;
  /** Each machine's last save, by its id: the next one waits for it. */
  const saves = new Map<string, Promise<string | null>>();
  /** Delete now's run, one per machine in scope when it was chosen; null before. */
  let lastRun: LastRun[] | null = null;
  const running = () => lastRun?.some((run) => run.entries === null && run.error === null) ?? false;
  /** Each machine's store, followed while the page is open (`storeSpace`). */
  const stores = new Map<string, StoreSpaceStatus | null>();
  const following = new Map<string, () => void>();
  /** Machines whose dismiss or reclaim call is under way. */
  const busy = new Set<string>();

  /** Follow every machine's store, and stop following the ones gone. */
  const follow = () => {
    for (const [id, stop] of following) {
      if (machines.some((machine) => machine.id === id)) continue;
      stop();
      following.delete(id);
      stores.delete(id);
    }
    for (const machine of machines) {
      if (following.has(machine.id)) continue;
      following.set(
        machine.id,
        client.subscribeStoreSpace((status) => {
          stores.set(machine.id, status);
          host.refresh();
        }, environmentOf(machine)),
      );
    }
  };
  const unfollow = () => {
    for (const stop of following.values()) stop();
    following.clear();
    stores.clear();
    busy.clear();
  };

  /** Dismiss or reclaim on one machine; the store's next status shows the outcome. */
  const reclaimCall = (machine: Machine, method: string, failed: string) => {
    if (busy.has(machine.id)) return;
    busy.add(machine.id);
    host.refresh();
    void host.track(
      client.mcCall(method, {}, environmentOf(machine)).then(
        () => {
          busy.delete(machine.id);
          host.refresh();
        },
        (cause: unknown) => {
          busy.delete(machine.id);
          host.status(`${failed}: ${errorText(cause)}`, "error");
          host.refresh();
        },
      ),
    );
  };

  const reclaimItems = (): SectionItem[] => {
    const rows = reclaimRows(machines, stores);
    if (rows.length === 0) return [];
    const items: SectionItem[] = [{ kind: "note", text: RECLAIM_NOTICE, tone: "warning" }];
    for (const row of rows) {
      const { machine } = row;
      const working = busy.has(machine.id);
      items.push({
        kind: "row",
        id: `reclaim-copy-${machine.id}`,
        label: `${row.size} on ${machine.label}`,
        value: "copy the command",
        tone: "warning",
        run: () => {
          if (host.copyToClipboard(row.command)) host.status("Command copied.", "success");
          else host.status("Could not reach the clipboard", "error");
        },
      });
      items.push({ kind: "note", text: row.command, tone: "dim", indent: 2 });
      if (row.failure !== "")
        items.push({ kind: "note", text: row.failure, tone: "error", indent: 2 });
      if (row.canReclaim) {
        items.push({
          kind: "row",
          id: `reclaim-run-${machine.id}`,
          label: `  Reclaim on ${machine.label}`,
          value: working ? "working…" : "restarts its MC",
          tone: "dim",
          run: () =>
            host.confirm(
              `Reclaim ${row.size} on ${machine.label}? Its MC stops, rebuilds its database, and starts again. It is offline for about ${row.offlineMinutes} min. Running agents stop when it restarts.`,
              () => reclaimCall(machine, "server.reclaimStoreSpace", "Could not reclaim space"),
            ),
        });
      }
      items.push({
        kind: "row",
        id: `reclaim-dismiss-${machine.id}`,
        label: `  Dismiss ${machine.label}`,
        value: working ? "working…" : "hide this suggestion",
        tone: "dim",
        run: () => reclaimCall(machine, "server.dismissStoreReclaim", "Could not dismiss"),
      });
    }
    items.push({ kind: "blank" });
    return items;
  };

  const targets = () =>
    scope === null ? machines : machines.filter((machine) => machine.id === scope);
  const directories = registeredDirectories(host, { ...options, targets });
  const supported = (machine: Machine) =>
    machine.capabilities === null || machine.capabilities.storageCleanup === true;

  const load = () => {
    const asked = ++generation;
    loading = true;
    void host.track(
      host.machines().then(async (next) => {
        if (asked !== generation) return;
        machines = next;
        follow();
        // A machine the user picked that has since gone: back to this one.
        if (!scopeChosen || (scope !== null && !next.some((machine) => machine.id === scope))) {
          scope = next.find((machine) => machine.local)?.id ?? null;
        }
        error = null;
        directories.load();
        await Promise.all(
          targets()
            .filter((machine) => machine.online && supported(machine))
            .map((machine) =>
              readSettings(client, machine).then(
                (document) => {
                  if (asked === generation) documents.set(machine.id, document);
                },
                (cause: unknown) => {
                  if (asked === generation) error = `${machine.label}: ${errorText(cause)}`;
                },
              ),
            ),
        );
        if (asked !== generation) return;
        loading = false;
        host.refresh();
      }),
    );
    host.refresh();
  };

  const set = (rule: Pick<Rule, "key">, value: StorageValue | string, on = targets()) =>
    change(
      (settings) => ({
        ...settings,
        storageCleanup: {
          ...(settings.storageCleanup as object | undefined),
          [rule.key]: value,
        },
      }),
      on,
    );

  /** Turn a rule on or off; one with a warning asks before it goes on, for the machines it names. */
  const toggle = (rule: Rule, on: boolean) => {
    const asked = targets();
    if (!on || rule.warning === undefined) return set(rule, on, asked);
    const names = asked.map((machine) => machine.label).join(", ");
    host.confirm(`${rule.label} on ${names}? ${rule.warning}`, () => set(rule, true, asked));
  };

  const change = (
    update: (settings: SettingsDocument["settings"]) => Record<string, unknown>,
    on = targets(),
  ) => {
    const [mine, scoped] = [opening, scope];
    void host.track(
      Promise.all(
        on.map((machine) => {
          // One behind the other, so a machine ends up on what the user chose last.
          const saved = (saves.get(machine.id) ?? Promise.resolve(null)).then(() =>
            changeSettings(client, machine, update).then(
              () => null,
              () => machine.label,
            ),
          );
          saves.set(machine.id, saved);
          return saved;
        }),
      ).then((results) => {
        const missed = results.filter((label): label is string => label !== null);
        if (mine === opening) {
          if (scope === scoped) failed = missed;
          if (missed.length === 0) host.status("Storage setting saved.", "success");
          else if (missed.length === results.length)
            host.status("Could not save the setting", "error");
          else host.status("Setting saved on some environments", "error");
        }
        // Whatever was read since the change was made, the page shows what it left behind.
        if (host.isOpen()) load();
      }),
    );
  };

  /** Delete now: each machine runs its cleanup rules once, after any sweep under way. */
  const deleteNow = () => {
    if (running()) return;
    const runs = targets().map((machine) => ({
      machine,
      run: { label: machine.label, entries: null, bytesRecovered: 0, error: null } as LastRun,
    }));
    lastRun = runs.map(({ run }) => run);
    host.refresh();
    void host.track(
      Promise.all(
        runs.map(({ machine, run }) =>
          client
            .mcCall<{ entries?: CleanupEntry[]; bytesRecovered?: number }>(
              "hal-c2.deleteStorageNow",
              {},
              environmentOf(machine),
            )
            .then(
              (report) => {
                run.entries = report.entries ?? [];
                run.bytesRecovered = report.bytesRecovered ?? 0;
              },
              (cause: unknown) => {
                run.error = errorText(cause);
              },
            ),
        ),
      ).then(() => host.refresh()),
    );
  };

  const scopeLabel = () =>
    scope === null
      ? "All machines"
      : (machines.find((machine) => machine.id === scope)?.label ?? scope);

  return {
    id: "storage",
    machinesChanged: () => load(),
    commands: () => [
      {
        id: "section.storage",
        title: "Storage",
        keywords:
          "settings cleanup worktrees worktree location disk logs artifacts delete temporary files tmp tmpdir folder reclaim database doctor",
        action: "section.open",
        payload: { id: "storage" },
      },
    ],
    open: () => {
      opening += 1;
      documents.clear();
      machines = [];
      scope = null;
      scopeChosen = false;
      failed = [];
      lastRun = null;
      unfollow();
      directories.open();
      load();
    },
    close: () => {
      generation += 1;
      opening += 1;
      unfollow();
      directories.close();
    },
    page: () => {
      const items: SectionItem[] = [];
      if (machines.length > 1) {
        items.push({
          kind: "row",
          id: "scope",
          label: "Applies to",
          value: scopeLabel(),
          run: () => {
            const ids: Array<string | null> = [...machines.map((machine) => machine.id), null];
            scope = ids[(ids.indexOf(scope) + 1) % ids.length] ?? null;
            scopeChosen = true;
            failed = [];
            load();
          },
        });
        items.push({ kind: "blank" });
      }
      items.push(...directories.drives(), ...reclaimItems());
      if (loading && machines.length === 0) {
        items.push({ kind: "note", text: "Reading storage settings…" });
        return { title: "storage", items };
      }
      const inScope = targets();
      const offline = inScope.filter((machine) => !machine.online);
      if (offline.length > 0) {
        items.push({
          kind: "note",
          text: `Reconnect ${offline.map((machine) => machine.label).join(", ")} to change this setting.`,
          tone: "warning",
        });
        return { title: "storage", items };
      }
      if (inScope.some((machine) => !supported(machine))) {
        items.push({ kind: "note", text: UPDATE_NOTICE, tone: "warning" });
        return { title: "storage", items };
      }
      if (error !== null) items.push({ kind: "note", text: error, tone: "error" });
      if (failed.length > 0) {
        items.push({
          kind: "note",
          text: `Could not update ${failed.join(", ")}.`,
          tone: "error",
        });
      }
      const read = inScope.flatMap((machine) => documents.get(machine.id) ?? []);
      if (read.length < inScope.length) {
        if (error === null) items.push({ kind: "note", text: "Reading storage settings…" });
        return { title: "storage", items };
      }
      items.push({
        kind: "note",
        text: "Cleanup errs on the side of keeping work. Rules for worktrees, artifacts and logs are off until turned on.",
      });
      // Where new worktrees go, per machine (upstream #16231): the top of the worktree rows.
      const location = read[0] === undefined ? "" : worktreeLocationOf(read[0]);
      const locationMixed = read.some((document) => worktreeLocationOf(document) !== location);
      items.push({
        kind: "row",
        id: "worktree-location",
        label: "Worktree location",
        value: locationMixed ? "mixed" : location === "" ? "default" : location,
        tone: locationMixed ? "warning" : location === "" ? "dim" : "success",
        run: () =>
          host.ask(
            {
              label: "Folder",
              value: locationMixed ? "" : location,
              placeholder: "an absolute path, such as ~/worktrees, or blank for the default",
            },
            (text) => change((settings) => ({ ...settings, worktreesDirectory: text.trim() })),
          ),
      });
      const keep = read[0] === undefined ? KEEP_WHEN[0]!.value : keepWhenOf(read[0]);
      const keepMixed = read.some((document) => keepWhenOf(document) !== keep);
      items.push({
        kind: "row",
        id: "keep-when",
        label: "Keep worktrees with local changes",
        value: keepMixed
          ? "mixed"
          : (KEEP_WHEN.find((choice) => choice.value === keep)?.label ?? keep),
        tone: keepMixed ? "warning" : "success",
        run: () => {
          const at = keepMixed ? -1 : KEEP_WHEN.findIndex((choice) => choice.value === keep);
          set({ key: "worktreeKeepWhen" }, KEEP_WHEN[(at + 1) % KEEP_WHEN.length]!.value);
        },
      });
      for (const rule of STORAGE_RULES) {
        const { mixed, value } = ruleValue(rule, read);
        items.push({
          kind: "row",
          id: `rule-${rule.key}`,
          label: rule.label,
          value: mixed
            ? "mixed"
            : rule.days
              ? value === null
                ? "off"
                : `after ${value} days`
              : value === true
                ? "on"
                : "off",
          tone: mixed ? "warning" : value === null || value === false ? "dim" : "success",
          run: rule.days
            ? () =>
                host.ask(
                  {
                    label: "Days",
                    value: mixed || value === null ? "" : String(value),
                    placeholder: "a number of days, or blank to turn it off",
                  },
                  (text) => {
                    const days = Number(text);
                    if (text === "") set(rule, null);
                    else if (Number.isInteger(days) && days >= (rule.min ?? 1))
                      set(rule, Math.min(days, MAX_DAYS));
                    else host.status("Enter a whole number of days", "warning");
                  },
                )
            : () => toggle(rule, mixed || value !== true),
        });
      }
      const folder = read[0] === undefined ? "" : folderOf(read[0]);
      const folderMixed = read.some((document) => folderOf(document) !== folder);
      items.push({
        kind: "row",
        id: "temporary-files-folder",
        label: "Temporary files folder",
        value: folderMixed ? "mixed" : folder === "" ? "cache directory" : folder,
        tone: folderMixed ? "warning" : folder === "" ? "dim" : "success",
        run: () =>
          host.ask(
            {
              label: "Folder",
              value: folderMixed ? "" : folder,
              placeholder: "an absolute path, or blank for the cache directory",
            },
            (text) => set({ key: "temporaryFilesFolder" }, text.trim()),
          ),
      });
      items.push({ kind: "blank" });
      items.push({
        kind: "row",
        id: "delete-now",
        label: "Delete now",
        value: running() ? "running…" : "run the cleanup rules now",
        tone: running() ? "warning" : "dim",
        run: deleteNow,
      });
      const hiding = host.store.getState().shell?.whole !== undefined;
      for (const run of lastRun ?? []) {
        if (run.error !== null) {
          items.push({ kind: "note", text: `${run.label}: ${run.error}`, tone: "error" });
          continue;
        }
        if (run.entries === null) continue;
        items.push({
          kind: "note",
          text: `${run.label}: ${sizeText(run.bytesRecovered)} recovered`,
          tone: "success",
        });
        for (const entry of run.entries) {
          const size =
            entry.outcome === "removed" && typeof entry.bytes === "number"
              ? sizeText(entry.bytes)
              : null;
          items.push({
            kind: "note",
            // Whose folder it was is not said by id, so while threads are hidden none is named.
            text: [entry.outcome, (!hiding && entry.threadTitle) || entry.path, size, entry.reason]
              .filter((part) => part)
              .join(" · "),
            tone: entry.outcome === "failed" ? "error" : "dim",
          });
          // Where it was: an MC older than upstream #20211 names no machine.
          items.push({
            kind: "note",
            text: `  ${[entry.machine || run.label, entry.projectPath, entry.path]
              .filter((part) => part)
              .join(" · ")}`,
            tone: "dim",
          });
        }
      }
      items.push(...directories.items());
      return { title: "storage", items };
    },
  };
}
