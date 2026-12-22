import type { SectionHost, SectionItem, SettingsSection } from "../settingsSections.ts";
import { changeSettings, errorText, type Machine, readSettings } from "./shared.ts";

export type IdleCompaction = "onReturn" | "beforeCacheExpires" | "off";

const MODES: ReadonlyArray<IdleCompaction> = ["onReturn", "beforeCacheExpires", "off"];

/**
 * `settings.idleCompaction` as the MC reads it (`HalC2.Claude.IdleCompaction.global/1`):
 * the choice, else the on/off switch it replaced (on is "beforeCacheExpires"), else
 * "onReturn".
 */
export function readIdleCompaction(settings: Readonly<Record<string, unknown>>): IdleCompaction {
  const mode = settings.idleCompaction;
  if (MODES.includes(mode as IdleCompaction)) return mode as IdleCompaction;
  return settings.compactIdleThreads === true ? "beforeCacheExpires" : "onReturn";
}

export const IDLE_COMPACTION_LABEL: Record<IdleCompaction, string> = {
  onReturn: "When you return",
  beforeCacheExpires: "Before the cache expires (beta)",
  off: "Never",
};

const OVERRIDE = "A Claude instance's own Compact idle threads choice in Providers overrides this.";

const NOTE: Record<IdleCompaction, string> = {
  onReturn: "A long Claude conversation you leave idle is offered compaction when you next send.",
  beforeCacheExpires:
    "A long idle Claude conversation is compacted shortly before Claude's prompt cache runs out, so your next message reprocesses a short summary instead of the whole history.",
  off: "A long idle Claude conversation keeps its full history and continues without asking.",
};

/**
 * When a long idle Claude thread compacts, for every Claude instance that does not
 * choose for itself (`settings.idleCompaction`).
 */
export function idleCompactionSection(host: SectionHost): SettingsSection {
  const { client } = host;
  let machines: Machine[] = [];
  let machineId: string | null = null;
  let value: IdleCompaction | null = null;
  let error: string | null = null;
  let generation = 0;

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
            value = readIdleCompaction(document.settings);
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

  const write = (next: IdleCompaction) => {
    const target = machine();
    if (!target) return;
    value = next;
    host.refresh();
    void host.track(
      changeSettings(client, target, (settings) => ({ ...settings, idleCompaction: next })).then(
        () => host.status("Idle compaction saved.", "success"),
        (cause: unknown) => {
          host.status(`Could not save idle compaction: ${errorText(cause)}`, "error");
          load();
        },
      ),
    );
  };

  return {
    id: "idleCompaction",
    machinesChanged: () => load(),
    commands: () => [
      {
        id: "section.idleCompaction",
        title: "Compact idle Claude threads",
        keywords: "idle compaction compact prompt cache claude summary settings",
        action: "section.open",
        payload: { id: "idleCompaction" },
      },
    ],
    open: () => {
      value = null;
      error = null;
      machineId = null;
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
            value = null;
            load();
            host.refresh();
          },
        });
      }
      if (error !== null) items.push({ kind: "note", text: error, tone: "error" });
      const current = value;
      if (current === null) {
        if (error === null) items.push({ kind: "note", text: "Reading idle compaction…" });
        return { title: "idle compaction", items };
      }
      items.push({
        kind: "row",
        id: "idleCompaction",
        label: "Compact idle Claude threads",
        value: IDLE_COMPACTION_LABEL[current],
        tone: "accent",
        run: () => write(MODES[(MODES.indexOf(current) + 1) % MODES.length]!),
      });
      items.push({ kind: "note", text: `${NOTE[current]} ${OVERRIDE}` });
      return { title: "idle compaction", items };
    },
  };
}
