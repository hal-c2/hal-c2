import type { ModelSelection, ServerProvider } from "@hal-c2/contracts";

import {
  flattenModelOptions,
  type ModelOption,
  providerReady,
  reasoningChoicesForSelection,
  withModelSelectionOption,
} from "../../models.ts";
import type { SectionHost, SectionItem, SettingsSection } from "../settingsSections.ts";
import { changeSettings, errorText, type Machine, readSettings } from "./shared.ts";

/** A setting that names a model, and how its page calls it. */
interface ModelSetting {
  readonly key: "fallbackModelSelection" | "defaultModelSelection";
  /** The section's id, and the page's name in a sentence. */
  readonly id: string;
  readonly name: string;
  readonly label: string;
  readonly keywords: string;
  readonly note: string;
}

/** The model a setting names, as stored; null for none. */
function readModel(
  settings: Readonly<Record<string, unknown>>,
  key: ModelSetting["key"],
): ModelSelection | null {
  const stored = settings[key] as Partial<ModelSelection> | null | undefined;
  return typeof stored?.instanceId === "string" && typeof stored.model === "string"
    ? (stored as ModelSelection)
    : null;
}

const sameModel = (left: ModelSelection | null | undefined, right: ModelSelection): boolean =>
  left?.instanceId === right.instanceId && left.model === right.model;

/**
 * The model new threads start on while their default is out of usage, and its effort
 * (`settings.fallbackModelSelection`), per machine: each MC falls back by its own setting.
 */
export const fallbackModelSection = (host: SectionHost): SettingsSection =>
  modelSettingSection(host, {
    key: "fallbackModelSelection",
    id: "fallbackModel",
    name: "fallback model",
    label: "Fallback model",
    keywords: "threads new thread default out of usage limit effort reasoning settings",
    note: "Used for new threads when the default model's provider is out of usage.",
  });

/** The model a machine's new threads start on, and its effort (`settings.defaultModelSelection`). */
export const defaultModelSection = (host: SectionHost): SettingsSection =>
  modelSettingSection(host, {
    key: "defaultModelSelection",
    id: "defaultModel",
    name: "default model",
    label: "Default model",
    keywords: "threads new thread provider effort reasoning settings",
    note: "New threads start on this model, unless their project has its own.",
  });

function modelSettingSection(host: SectionHost, setting: ModelSetting): SettingsSection {
  const { client } = host;
  let machines: Machine[] = [];
  let machineId: string | null = null;
  /** Undefined until the machine's settings are read. */
  let value: ModelSelection | null | undefined;
  /** What the machine's ready accounts run; null until they are listed. */
  let models: ReadonlyArray<ModelOption> | null = null;
  let picking: "model" | "effort" | null = null;
  /** The model the open effort list is for. */
  let effortFor: ModelSelection | null = null;
  let error: string | null = null;
  let generation = 0;
  /** The load a save has landed over, so what it reads of the setting may be older. */
  let overtaken = 0;
  let saves: Promise<void> = Promise.resolve();
  let pendingSaves = 0;
  let reloadWhenDrained = false;

  const machine = () =>
    machines.find((candidate) => candidate.id === machineId) ??
    machines.find((candidate) => candidate.local) ??
    null;

  /** The connected MC has its list at hand; another machine is asked to read its own. */
  const readProviders = (target: Machine): Promise<ReadonlyArray<ServerProvider>> =>
    (target.local
      ? client.getServerConfig()
      : client.mcCall<{ readonly providers: ReadonlyArray<ServerProvider> }>(
          "server.refreshProviders",
          {},
          target.id,
        )
    ).then((answer) => answer.providers);

  const load = () => {
    const asked = ++generation;
    const failed = (cause: unknown) => {
      if (asked !== generation) return;
      error = errorText(cause);
      host.refresh();
    };
    void host.track(
      host
        .machines()
        .then(async (next) => {
          if (asked !== generation) return;
          machines = next;
          const target = machine();
          if (!target) return;
          // Not waited on: another machine can take a while to read its accounts.
          void host.track(
            readProviders(target).then(
              (providers) => {
                if (asked !== generation) return;
                models = flattenModelOptions(providers.filter(providerReady));
                host.refresh();
              },
              (cause: unknown) => {
                if (asked !== generation) return;
                models = [];
                host.status(`Could not list the models: ${errorText(cause)}`, "error");
                host.refresh();
              },
            ),
          );
          const document = await readSettings(client, target);
          if (asked !== generation) return;
          // Read before a save that is still out: the stored value shows once they are done.
          if (pendingSaves > 0) {
            reloadWhenDrained = true;
            return;
          }
          if (overtaken !== asked) value = readModel(document.settings, setting.key);
          error = null;
          host.refresh();
        })
        .catch(failed),
    );
  };

  /**
   * `change` is applied to the selection as the machine holds it when the save lands, which
   * the page then shows. It throws when it does not fit that one, and nothing is saved.
   */
  const write = (change: (stored: ModelSelection | null) => ModelSelection | null) => {
    const target = machine();
    if (!target) return;
    const failed = (cause: unknown) =>
      host.status(`Could not save the ${setting.name}: ${errorText(cause)}`, "error");
    try {
      value = change(value ?? null);
    } catch (cause) {
      failed(cause);
      host.refresh();
      return;
    }
    host.refresh();
    pendingSaves += 1;
    // One save behind the other, in press order.
    saves = saves
      .then(() =>
        changeSettings(client, target, (settings) => ({
          ...settings,
          [setting.key]: change(readModel(settings, setting.key)),
        })),
      )
      .then(
        (settings) => {
          host.status(`${setting.label} saved.`, "success");
          return readModel(settings, setting.key);
        },
        (cause: unknown) => {
          failed(cause);
          reloadWhenDrained = true;
          return null;
        },
      )
      .then((stored) => {
        pendingSaves -= 1;
        if (pendingSaves > 0) return;
        if (reloadWhenDrained) {
          reloadWhenDrained = false;
          load();
        } else if (machine()?.id === target.id) {
          overtaken = generation;
          value = stored;
          host.refresh();
        }
      });
    void host.track(saves);
  };

  const open = (list: "model" | "effort") => {
    picking = list;
    effortFor = value ?? null;
    host.refresh();
  };
  const choose = (row: "model" | "effort", change: Parameters<typeof write>[0]) => {
    picking = null;
    write(change);
    host.select(row);
  };

  const modelList = (listed: ReadonlyArray<ModelOption>): SectionItem[] => [
    { kind: "row", id: "model-none", label: "None", run: () => choose("model", () => null) },
    ...listed.map((option): SectionItem => ({
      kind: "row",
      id: `model-${option.instanceId}/${option.model}`,
      label: `${option.providerLabel} · ${option.label}`,
      run: () => {
        const picked = { instanceId: option.instanceId, model: option.model } as ModelSelection;
        // Its effort stays when the model is the one already chosen.
        choose("model", (stored) => (sameModel(stored, picked) ? stored : picked));
      },
    })),
  ];

  return {
    id: setting.id,
    machinesChanged: () => load(),
    commands: () => [
      {
        id: `section.${setting.id}`,
        title: setting.label,
        keywords: setting.keywords,
        action: "section.open",
        payload: { id: setting.id },
      },
    ],
    open: () => {
      value = undefined;
      models = null;
      picking = null;
      error = null;
      machineId = null;
      load();
    },
    close: () => {
      generation += 1;
      picking = null;
    },
    back: () => {
      if (picking === null) return false;
      picking = null;
      return true;
    },
    page: () => {
      const target = machine();
      const effortOf = (model: ModelSelection | null | undefined) =>
        model ? reasoningChoicesForSelection(models ?? [], model) : null;
      if (picking === "model" && value !== undefined) {
        return {
          title: `${setting.name} · Model`,
          items: models ? modelList(models) : [{ kind: "note", text: "Loading…" }],
        };
      }
      const listed = picking === "effort" ? effortOf(effortFor) : null;
      if (listed && effortFor && value !== undefined) {
        const current = effortFor;
        return {
          title: `${setting.name} · Effort`,
          items: listed.choices.map((choice) => ({
            kind: "row",
            id: `effort-${choice.id}`,
            label: choice.label,
            run: () =>
              choose("effort", (stored) => {
                if (!stored || !sameModel(stored, current)) {
                  throw new Error("it is another model by now, which this effort was not for.");
                }
                return withModelSelectionOption(stored, listed.descriptorId, choice.id);
              }),
          })),
        };
      }
      const items: SectionItem[] = [];
      if (machines.length > 1 && target) {
        items.push({
          kind: "row",
          id: "machine",
          label: "Machine",
          value: target.label,
          run: () => {
            machineId = machines[(machines.indexOf(target) + 1) % machines.length]!.id;
            value = undefined;
            models = null;
            error = null;
            load();
            host.refresh();
          },
        });
      }
      if (error !== null) items.push({ kind: "note", text: error, tone: "error" });
      if (value === undefined) {
        if (error === null) items.push({ kind: "note", text: `Reading the ${setting.name}…` });
        return { title: setting.name, items };
      }
      const current = value;
      const effort = effortOf(current);
      const option = models?.find(
        (entry) => entry.instanceId === current?.instanceId && entry.model === current.model,
      );
      items.push({
        kind: "row",
        id: "model",
        label: setting.label,
        value: !current
          ? "None"
          : option
            ? `${option.providerLabel} · ${option.label}`
            : `${current.instanceId} · ${current.model}`,
        tone: "accent",
        run: () => open("model"),
      });
      if (effort) {
        items.push({
          kind: "row",
          id: "effort",
          label: "Effort",
          value:
            effort.choices.find((choice) => choice.id === effort.selectedId)?.label ?? "Default",
          tone: "accent",
          run: () => open("effort"),
        });
      }
      items.push({
        kind: "note",
        text: setting.note,
      });
      return { title: setting.name, items };
    },
  };
}
