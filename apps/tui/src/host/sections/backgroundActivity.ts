import type { SectionHost, SectionItem, SettingsSection } from "../settingsSections.ts";
import { changeSettings, errorText, type Machine, readSettings } from "./shared.ts";

type Profile = "balanced" | "performance" | "battery-saver";
type Selection = Profile | "custom";

/** What a profile sets; intervals in milliseconds, 0 for never. */
export interface BackgroundPolicy {
  readonly automaticGitFetchInterval: number;
  readonly providerHealthRefreshInterval: number;
  readonly pauseWhenHostLocked: boolean;
  readonly pauseWhenHostLowPower: boolean;
  readonly pauseWhenClientLowPower: boolean;
  readonly pauseWhenOnBattery: boolean;
}

/** The MC's presets (`HalC2.BackgroundPolicy`): what a custom profile starts from. */
export const BACKGROUND_PRESETS: Record<Profile, BackgroundPolicy> = {
  performance: {
    automaticGitFetchInterval: 15_000,
    providerHealthRefreshInterval: 60_000,
    pauseWhenHostLocked: true,
    pauseWhenHostLowPower: false,
    pauseWhenClientLowPower: false,
    pauseWhenOnBattery: false,
  },
  balanced: {
    automaticGitFetchInterval: 30_000,
    providerHealthRefreshInterval: 300_000,
    pauseWhenHostLocked: true,
    pauseWhenHostLowPower: true,
    pauseWhenClientLowPower: true,
    pauseWhenOnBattery: false,
  },
  "battery-saver": {
    automaticGitFetchInterval: 0,
    providerHealthRefreshInterval: 900_000,
    pauseWhenHostLocked: true,
    pauseWhenHostLowPower: true,
    pauseWhenClientLowPower: true,
    pauseWhenOnBattery: true,
  },
};

interface Activity {
  readonly profile: Selection;
  readonly baseProfile: Profile;
  readonly overrides: Partial<BackgroundPolicy>;
}

const isProfile = (value: unknown): value is Profile =>
  value === "balanced" || value === "performance" || value === "battery-saver";

/** `settings.backgroundActivity` as it is stored, with the MC's defaults filled in. */
export function readActivity(settings: Readonly<Record<string, unknown>>): Activity {
  const stored = (settings.backgroundActivity ?? {}) as Record<string, unknown>;
  const custom = stored.profile === "custom";
  return {
    profile: custom ? "custom" : isProfile(stored.profile) ? stored.profile : "balanced",
    baseProfile: custom
      ? isProfile(stored.baseProfile)
        ? stored.baseProfile
        : "balanced"
      : isProfile(stored.profile)
        ? stored.profile
        : "balanced",
    overrides: custom ? ((stored.overrides ?? {}) as Partial<BackgroundPolicy>) : {},
  };
}

/** The policy in effect: the base profile's preset with the custom overrides over it. */
export const effectivePolicy = (activity: Activity): BackgroundPolicy => ({
  ...BACKGROUND_PRESETS[activity.baseProfile],
  ...activity.overrides,
});

/**
 * "30s", "2m", "1h" or a bare number of seconds, as milliseconds of whole seconds and never
 * below 0; null when it is none of them.
 */
export function parseInterval(text: string): number | null {
  const match = /^(-?\d+(?:\.\d+)?)\s*(s|sec|m|min|h)?$/i.exec(text.trim());
  if (!match) return null;
  const unit = (match[2] ?? "s").toLowerCase();
  const scale = unit.startsWith("h") ? 3600 : unit.startsWith("m") ? 60 : 1;
  return Math.max(0, Math.round(Number(match[1]) * scale)) * 1000;
}

export function intervalLabel(ms: number): string {
  if (ms <= 0) return "never";
  if (ms % 3_600_000 === 0) return `every ${ms / 3_600_000} h`;
  if (ms % 60_000 === 0) return `every ${ms / 60_000} min`;
  return `every ${Math.round(ms / 1000)} sec`;
}

const PROFILE_LABEL: Record<Selection, string> = {
  balanced: "Balanced",
  performance: "Performance",
  "battery-saver": "Battery saver",
  custom: "Custom",
};
const PROFILE_ORDER: Selection[] = ["balanced", "performance", "battery-saver", "custom"];

const INTERVALS = [
  { key: "automaticGitFetchInterval", label: "Fetch git" },
  { key: "providerHealthRefreshInterval", label: "Check providers" },
] as const;

/** The intervals the user set themselves, over the profile's. */
const ownIntervals = ({ overrides }: Activity): Partial<BackgroundPolicy> =>
  Object.fromEntries(
    INTERVALS.flatMap(({ key }) => (overrides[key] === undefined ? [] : [[key, overrides[key]]])),
  );

const PAUSES = [
  { key: "pauseWhenHostLocked", label: "Pause when the host is locked" },
  { key: "pauseWhenHostLowPower", label: "Pause when the host is on low power" },
  { key: "pauseWhenClientLowPower", label: "Pause when a client is on low power" },
  { key: "pauseWhenOnBattery", label: "Pause on battery" },
] as const;

/**
 * Background activity: how often the MC fetches git and checks providers, and
 * when it pauses. A profile sets all of it; "Custom" starts from the profile
 * it replaced and lets each value be set (`settings.backgroundActivity`).
 */
export function backgroundActivitySection(host: SectionHost): SettingsSection {
  const { client } = host;
  let machines: Machine[] = [];
  let machineId: string | null = null;
  let activity: Activity | null = null;
  /** `keepAwakeWhileAgentsWork`: on unless turned off, as the MC reads it. */
  let keepAwake = true;
  let error: string | null = null;
  /** The profile list is open (its own page). */
  let choosing = false;
  let generation = 0;
  let opened = false;
  /** Each machine's last save, by its id: the next one waits for it. */
  const saves = new Map<string, Promise<void>>();

  const machine = () =>
    machines.find((candidate) => candidate.id === machineId) ??
    machines.find((candidate) => candidate.local) ??
    null;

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
            // Read before a save that is still out: the page reads again once it is over.
            if (activity !== null && saves.has(machine()?.id ?? "")) return;
            activity = readActivity(document.settings);
            keepAwake = document.settings.keepAwakeWhileAgentsWork !== false;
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

  const save = (
    target: Machine,
    change: (settings: Readonly<Record<string, unknown>>) => Record<string, unknown>,
  ) => {
    // A read still out may predate this change, so it does not land over it; the page
    // reads again once the machine's last save is over, if it still shows that machine.
    generation += 1;
    const reread = () => {
      if (saves.get(target.id) !== saved) return;
      saves.delete(target.id);
      if (opened && machine()?.id === target.id) load();
    };
    host.refresh();
    // One behind the other, so the machine ends up on what the user chose last.
    const saved: Promise<void> = (saves.get(target.id) ?? Promise.resolve())
      .then(() =>
        changeSettings(client, target, (settings) => ({ ...settings, ...change(settings) })),
      )
      .then(
        () => {
          host.status("Background activity saved.", "success");
          reread();
        },
        (cause: unknown) => {
          host.status(`Could not save background activity: ${errorText(cause)}`, "error");
          reread();
        },
      );
    saves.set(target.id, saved);
    void host.track(saved);
  };

  /** `change` is applied to the activity as the machine holds it when the save lands. */
  const write = (change: (stored: Activity) => Activity) => {
    const target = machine();
    if (!target || !activity) return;
    activity = change(activity);
    save(target, (settings) => {
      const next = change(readActivity(settings));
      return {
        backgroundActivity:
          next.profile === "custom"
            ? {
                schemaVersion: 1,
                profile: "custom",
                baseProfile: next.baseProfile,
                overrides: next.overrides,
              }
            : { schemaVersion: 1, profile: next.profile, overrides: {} },
      };
    });
  };

  const override = (patch: Partial<BackgroundPolicy>) =>
    write((stored) => ({
      ...stored,
      profile: "custom",
      overrides: { ...stored.overrides, ...patch },
    }));

  const setKeepAwake = (on: boolean) => {
    const target = machine();
    if (!target) return;
    keepAwake = on;
    save(target, () => ({ keepAwakeWhileAgentsWork: on }));
  };

  return {
    id: "backgroundActivity",
    machinesChanged: () => load(),
    commands: () => [
      {
        id: "section.backgroundActivity",
        title: "Background activity",
        keywords:
          "git fetch interval provider check battery power sleep awake profile advanced settings",
        action: "section.open",
        payload: { id: "backgroundActivity" },
      },
    ],
    back: () => {
      if (!choosing) return false;
      choosing = false;
      return true;
    },
    open: () => {
      opened = true;
      choosing = false;
      activity = null;
      error = null;
      machineId = null;
      load();
    },
    close: () => {
      opened = false;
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
            activity = null;
            load();
            host.refresh();
          },
        });
      }
      if (error !== null) items.push({ kind: "note", text: error, tone: "error" });
      const current = activity;
      if (current === null) {
        if (error === null) items.push({ kind: "note", text: "Reading background activity…" });
        return { title: "background activity", items };
      }
      if (choosing) {
        const own = Object.keys(ownIntervals(current)).length > 0;
        /** Another profile leaves the user's own intervals; the one they are based on resets them. */
        const resets = (profile: Selection) => profile === current.baseProfile;
        return {
          title: "background activity · Profile",
          items: PROFILE_ORDER.map((profile) => ({
            kind: "row" as const,
            id: `profile-${profile}`,
            label: PROFILE_LABEL[profile],
            value:
              profile === "custom"
                ? "set each value yourself (advanced)"
                : `git ${intervalLabel(BACKGROUND_PRESETS[profile].automaticGitFetchInterval)} · providers ${intervalLabel(BACKGROUND_PRESETS[profile].providerHealthRefreshInterval)}${own ? (resets(profile) ? " · resets your intervals" : " · keeps your intervals") : ""}`,
            run: () => {
              choosing = false;
              if (profile !== current.profile) {
                const reset = resets(profile);
                write((stored) => {
                  if (profile === "custom") return { ...stored, profile: "custom" };
                  const overrides = reset ? {} : ownIntervals(stored);
                  const plain = Object.keys(overrides).length === 0;
                  return { profile: plain ? profile : "custom", baseProfile: profile, overrides };
                });
              }
              host.refresh();
              host.select("profile");
            },
          })),
        };
      }
      const custom = current.profile === "custom";
      const policy = effectivePolicy(current);
      items.push({
        kind: "row",
        id: "profile",
        label: "Profile",
        value: custom
          ? `Custom (advanced), from ${PROFILE_LABEL[current.baseProfile]}`
          : PROFILE_LABEL[current.profile],
        tone: "accent",
        run: () => {
          choosing = true;
          host.refresh();
          host.select(`profile-${current.profile}`);
        },
      });
      items.push({
        kind: "note",
        text: custom
          ? "Each value below can be set. Intervals take seconds, or 2m, 1h; 0 turns one off."
          : "The profile sets the values below. Choose Custom to set them one by one.",
      });
      for (const { key, label } of INTERVALS) {
        items.push({
          kind: "row",
          id: `interval-${key}`,
          label,
          value: intervalLabel(policy[key]),
          ...(custom
            ? {
                run: () =>
                  host.ask(
                    {
                      label,
                      value: String(Math.round(policy[key] / 1000)),
                      placeholder: "seconds, or 2m, 1h; 0 for never",
                    },
                    (text) => {
                      const ms = parseInterval(text);
                      if (ms === null)
                        host.status("Enter an interval such as 90, 2m or 1h", "warning");
                      else override({ [key]: ms });
                    },
                  ),
              }
            : {}),
        });
      }
      for (const { key, label } of PAUSES) {
        items.push({
          kind: "row",
          id: `pause-${key}`,
          label,
          value: policy[key] ? "on" : "off",
          tone: policy[key] ? "success" : "dim",
          ...(custom ? { run: () => override({ [key]: !policy[key] }) } : {}),
        });
      }
      items.push({
        kind: "row",
        id: "keep-awake",
        label: "Keep the computer awake while agents work",
        value: keepAwake ? "on" : "off",
        tone: keepAwake ? "success" : "dim",
        run: () => setKeepAwake(!keepAwake),
      });
      return { title: "background activity", items };
    },
  };
}
