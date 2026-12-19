import {
  DEFAULT_SERVER_SETTINGS,
  MAX_SIDEBAR_AUTO_SETTLE_AFTER_DAYS,
  MIN_SIDEBAR_AUTO_SETTLE_AFTER_DAYS,
} from "@hal-c2/contracts";

import type { SectionHost, SectionItem, SettingsSection } from "../settingsSections.ts";
import { changeSettings, errorText, type Machine, plural, readSettings } from "./shared.ts";

type Settings = Readonly<Record<string, unknown>>;
type Key =
  | "sidebarAutoSettleOnMerge"
  | "sidebarAutoSettleAfterDays"
  | "sidebarAutoSettleKeepPullRequests";

const record = (value: unknown): Settings =>
  typeof value === "object" && value !== null && !Array.isArray(value) ? (value as Settings) : {};

/** What an MC that never stored the setting does (the contracts' decoding defaults). */
const DEFAULTS: Record<Key, unknown> = {
  sidebarAutoSettleOnMerge: DEFAULT_SERVER_SETTINGS.sidebarAutoSettleOnMerge,
  sidebarAutoSettleAfterDays: DEFAULT_SERVER_SETTINGS.sidebarAutoSettleAfterDays,
  sidebarAutoSettleKeepPullRequests: DEFAULT_SERVER_SETTINGS.sidebarAutoSettleKeepPullRequests,
};

/** The days turning inactive settling on starts from. */
const defaultDays = (): number => DEFAULT_SERVER_SETTINGS.sidebarAutoSettleAfterDays ?? 3;

/** One auto-settle setting at a scope: the project's override, else the environment's, else its default. */
export function settleValue(settings: Settings, key: Key, projectId: string | null): unknown {
  if (projectId !== null) {
    const own = record(record(settings.projectSettingsOverrides)[projectId]);
    if (key in own) return own[key];
  }
  return key in settings ? settings[key] : DEFAULTS[key];
}

/** Whether the project overrides `key` (null scope: the environment, which has no override). */
export const settleOverridden = (settings: Settings, key: Key, projectId: string | null): boolean =>
  projectId !== null && key in record(record(settings.projectSettingsOverrides)[projectId]);

/** Whole days within the range the MC keeps; anything else is not a number of days. */
export function parseDays(typed: string): number | null {
  const text = typed.trim();
  if (!/^\d+$/.test(text)) return null;
  const days = Number(text);
  return days >= MIN_SIDEBAR_AUTO_SETTLE_AFTER_DAYS && days <= MAX_SIDEBAR_AUTO_SETTLE_AFTER_DAYS
    ? days
    : null;
}

type ShellProject = NonNullable<
  ReturnType<SectionHost["store"]["getState"]>["shell"]
>["projects"][number];

/**
 * When the MC settles threads on its own (`sidebarAutoSettleOnMerge`,
 * `sidebarAutoSettleAfterDays`, `sidebarAutoSettleKeepPullRequests`), for the
 * machine's environment or for one project of it, which overrides the
 * environment per setting. "Keep threads with a PR" is listed only while
 * inactive settling is on, as on the desktop. Every override has its way back.
 */
export function autoSettleSection(host: SectionHost): SettingsSection {
  const { client, store } = host;
  let machines: Machine[] = [];
  let machineId: string | null = null;
  // The project the page edits, by its id in the merged shell; null is the environment.
  let scopeId: string | null = null;
  let settings: Settings | null = null;
  let error: string | null = null;
  let generation = 0;
  let saves: Promise<void> = Promise.resolve();
  let pendingSaves = 0;
  let reloadWhenDrained = false;

  const machine = () =>
    machines.find((candidate) => candidate.id === machineId) ??
    machines.find((candidate) => candidate.local) ??
    null;

  /** The projects the machine owns, as the shell lists them. */
  const projectsOf = (target: Machine): ReadonlyArray<ShellProject> => {
    const state = store.getState().shell;
    const home = state?.machines?.[0]?.id;
    return (state?.projects ?? []).filter((candidate) =>
      target.local
        ? candidate.machineId === undefined || candidate.machineId === home
        : candidate.machineId === target.id,
    );
  };

  /** The project's id on its own MC: peers' projects are prefixed in the merged shell. */
  const ownId = (target: Machine, id: string): string =>
    !target.local && id.startsWith(`${target.id}:`) ? id.slice(target.id.length + 1) : id;

  const scope = (): { readonly project: ShellProject; readonly id: string } | null => {
    const target = machine();
    if (!target || scopeId === null) return null;
    const project = projectsOf(target).find((candidate) => candidate.id === scopeId);
    return project ? { project, id: ownId(target, project.id) } : null;
  };

  const load = () => {
    const asked = ++generation;
    void host.track(
      host
        .machines()
        .then((next) => {
          if (asked !== generation) return null;
          machines = next;
          const target = machine();
          return target ? readSettings(client, target) : null;
        })
        .then(
          (document) => {
            if (asked !== generation || document === null) return;
            // A save queued after this read may store another value: show
            // the stored one only once the saves have settled.
            if (pendingSaves > 0) {
              reloadWhenDrained = true;
              return;
            }
            settings = document.settings;
            error = null;
            host.refresh();
          },
          (cause: unknown) => {
            if (asked !== generation) return;
            error = errorText(cause);
            host.refresh();
          },
        ),
    );
  };

  /**
   * Store `change` of one setting at the scope: `undefined` removes the
   * project's override (the environment's value shows through again).
   */
  const write = (key: Key, value: unknown, saved: string) => {
    const target = machine();
    if (!target) return;
    const projectId = scope()?.id ?? null;
    generation += 1;
    // Show the press at once; the reload after the saves settle corrects it.
    const shown = settings ?? {};
    if (projectId === null) {
      settings = { ...shown, [key]: value };
    } else {
      const overrides = record(shown.projectSettingsOverrides);
      const own = { ...record(overrides[projectId]) };
      if (value === undefined) delete own[key];
      else own[key] = value;
      settings = { ...shown, projectSettingsOverrides: { ...overrides, [projectId]: own } };
    }
    host.refresh();
    pendingSaves += 1;
    // One save behind the other, in press order (see pullRequestWakes).
    saves = saves
      .then(() =>
        changeSettings(client, target, (current) => {
          if (projectId === null) return { ...current, [key]: value };
          const overrides = record(current.projectSettingsOverrides);
          const own = { ...record(overrides[projectId]) };
          if (value === undefined) delete own[key];
          else own[key] = value;
          return { ...current, projectSettingsOverrides: { ...overrides, [projectId]: own } };
        }).then(
          () => host.status(`${saved} saved.`, "success"),
          (cause: unknown) => {
            host.status(`Could not save ${saved.toLowerCase()}: ${errorText(cause)}`, "error");
            reloadWhenDrained = true;
          },
        ),
      )
      .then(() => {
        pendingSaves -= 1;
        if (pendingSaves === 0 && reloadWhenDrained) {
          reloadWhenDrained = false;
          load();
        }
      });
    void host.track(saves);
  };

  const rows = (current: Settings): SectionItem[] => {
    const projectId = scope()?.id ?? null;
    const items: SectionItem[] = [];
    const value = (key: Key) => settleValue(current, key, projectId);
    const tag = (key: Key) => (settleOverridden(current, key, projectId) ? " · this project" : "");
    const clear = (key: Key, title: string): SectionItem[] =>
      settleOverridden(current, key, projectId)
        ? [
            {
              kind: "row",
              id: `clear-${key}`,
              label: `Clear project override: ${title}`,
              run: () => write(key, undefined, title),
            },
          ]
        : [];

    const onMerge = value("sidebarAutoSettleOnMerge") !== false;
    items.push({
      kind: "row",
      id: "onMerge",
      label: "Auto-settle merged threads",
      value: `${onMerge ? "On" : "Off"}${tag("sidebarAutoSettleOnMerge")}`,
      tone: "accent",
      run: () => write("sidebarAutoSettleOnMerge", !onMerge, "Merge settling"),
    });
    items.push({
      kind: "note",
      text: "Settle a thread when its pull request merges. Closed pull requests still settle automatically.",
    });
    items.push(...clear("sidebarAutoSettleOnMerge", "Merge settling"));

    const days = value("sidebarAutoSettleAfterDays");
    const inactiveOn = typeof days === "number";
    items.push({
      kind: "row",
      id: "inactive",
      label: "Auto-settle inactive threads",
      value: `${inactiveOn ? "On" : "Off"}${tag("sidebarAutoSettleAfterDays")}`,
      tone: "accent",
      run: () =>
        write("sidebarAutoSettleAfterDays", inactiveOn ? null : defaultDays(), "Inactive settling"),
    });
    items.push({
      kind: "note",
      text: "Sidebar threads with no activity for this long settle automatically. Any new activity un-settles a thread.",
    });
    if (inactiveOn) {
      items.push({
        kind: "row",
        id: "days",
        label: "Days of inactivity before auto-settle",
        value: plural(days, "day"),
        tone: "accent",
        run: () =>
          host.ask(
            {
              label: `Days of inactivity, ${MIN_SIDEBAR_AUTO_SETTLE_AFTER_DAYS} to ${MAX_SIDEBAR_AUTO_SETTLE_AFTER_DAYS}`,
              value: String(days),
            },
            (typed) => {
              const next = parseDays(typed);
              if (next === null) {
                host.status(
                  `Days must be a whole number from ${MIN_SIDEBAR_AUTO_SETTLE_AFTER_DAYS} to ${MAX_SIDEBAR_AUTO_SETTLE_AFTER_DAYS}.`,
                  "error",
                );
                return;
              }
              write("sidebarAutoSettleAfterDays", next, "Inactivity days");
            },
          ),
      });
    }
    items.push(...clear("sidebarAutoSettleAfterDays", "Inactive settling"));

    if (inactiveOn) {
      const keep = value("sidebarAutoSettleKeepPullRequests") === true;
      items.push({
        kind: "row",
        id: "keep",
        label: "Keep threads with a PR",
        value: `${keep ? "On" : "Off"}${tag("sidebarAutoSettleKeepPullRequests")}`,
        tone: "accent",
        run: () => write("sidebarAutoSettleKeepPullRequests", !keep, "Keeping threads with a PR"),
      });
      items.push({
        kind: "note",
        text: "Inactivity does not settle a thread that links a pull request. Its merge or close still can.",
      });
      items.push(...clear("sidebarAutoSettleKeepPullRequests", "Keeping threads with a PR"));
    }
    return items;
  };

  return {
    id: "autoSettle",
    machinesChanged: () => load(),
    commands: () => [
      {
        id: "section.autoSettle",
        title: "Auto-settle threads",
        keywords: "auto settle merge inactive days keep pull request pr threads settings",
        action: "section.open",
        payload: { id: "autoSettle" },
      },
    ],
    open: () => {
      settings = null;
      error = null;
      machineId = null;
      scopeId = null;
      load();
    },
    close: () => {
      generation += 1;
    },
    page: () => {
      const items: SectionItem[] = [];
      const target = machine();
      if (machines.length > 1 && target) {
        items.push({
          kind: "row",
          id: "machine",
          label: "Machine",
          value: target.label,
          run: () => {
            machineId = machines[(machines.indexOf(target) + 1) % machines.length]!.id;
            scopeId = null;
            settings = null;
            load();
            host.refresh();
          },
        });
      }
      if (error !== null) items.push({ kind: "note", text: error, tone: "error" });
      if (settings === null) {
        if (error === null) items.push({ kind: "note", text: "Reading the auto-settle settings…" });
        return { title: "auto-settle", items };
      }
      if (target?.capabilities?.threadAutoSettlement === false) {
        items.push({ kind: "note", text: "This machine's MC does not settle threads." });
        return { title: "auto-settle", items };
      }
      const projects = target ? projectsOf(target) : [];
      if (projects.length > 0) {
        const chosen = scope();
        items.push({
          kind: "row",
          id: "scope",
          label: "Applies to",
          value: chosen ? chosen.project.title : "Every project",
          run: () => {
            const at = projects.findIndex((candidate) => candidate.id === scopeId);
            scopeId = at + 1 < projects.length ? projects[at + 1]!.id : null;
            if (at === -1) scopeId = projects[0]!.id;
            host.refresh();
          },
        });
        items.push({
          kind: "note",
          text: chosen
            ? "This project's own choices; anything it leaves alone follows every project."
            : "Every project, unless one overrides a setting. Choose a project to override it there.",
        });
      }
      items.push(...rows(settings));
      return { title: "auto-settle", items };
    },
  };
}
