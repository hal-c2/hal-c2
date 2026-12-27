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

/** `settings.fallbackModelSelection` as stored; null for none. */
export function readFallback(settings: Readonly<Record<string, unknown>>): ModelSelection | null {
  const stored = settings.fallbackModelSelection as Partial<ModelSelection> | null | undefined;
  return typeof stored?.instanceId === "string" && typeof stored.model === "string"
    ? (stored as ModelSelection)
    : null;
}

/**
 * The model new threads start on while their default is out of usage, and its effort
 * (`settings.fallbackModelSelection`), per machine: each MC falls back by its own setting.
 */
export function fallbackModelSection(host: SectionHost): SettingsSection {
  const { client } = host;
  let machines: Machine[] = [];
  let machineId: string | null = null;
  /** Undefined until the machine's settings are read. */
  let value: ModelSelection | null | undefined;
  /** What the machine's ready accounts run; null until they are listed. */
  let models: ReadonlyArray<ModelOption> | null = null;
  let picking: "model" | "effort" | null = null;
  let error: string | null = null;
  let generation = 0;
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
          value = readFallback(document.settings);
          error = null;
          host.refresh();
        })
        .catch(failed),
    );
  };

  const write = (next: ModelSelection | null) => {
    const target = machine();
    if (!target) return;
    value = next;
    host.refresh();
    pendingSaves += 1;
    // One save behind the other, in press order.
    saves = saves
      .then(() =>
        changeSettings(client, target, (settings) => ({
          ...settings,
          fallbackModelSelection: next,
        })),
      )
      .then(
        () => host.status("Fallback model saved.", "success"),
        (cause: unknown) => {
          host.status(`Could not save the fallback model: ${errorText(cause)}`, "error");
          reloadWhenDrained = true;
        },
      )
      .then(() => {
        pendingSaves -= 1;
        if (pendingSaves > 0 || !reloadWhenDrained) return;
        reloadWhenDrained = false;
        load();
      });
    void host.track(saves);
  };

  const open = (list: "model" | "effort") => {
    picking = list;
    host.refresh();
  };
  const choose = (row: "model" | "effort", next: ModelSelection | null) => {
    picking = null;
    write(next);
    host.select(row);
  };

  const modelList = (listed: ReadonlyArray<ModelOption>): SectionItem[] => [
    { kind: "row", id: "model-none", label: "None", run: () => choose("model", null) },
    ...listed.map((option): SectionItem => ({
      kind: "row",
      id: `model-${option.instanceId}/${option.model}`,
      label: `${option.providerLabel} · ${option.label}`,
      run: () => {
        // Its effort stays when the model is the one already chosen.
        const same = value?.instanceId === option.instanceId && value.model === option.model;
        choose(
          "model",
          same
            ? (value ?? null)
            : ({ instanceId: option.instanceId, model: option.model } as ModelSelection),
        );
      },
    })),
  ];

  return {
    id: "fallbackModel",
    machinesChanged: () => load(),
    commands: () => [
      {
        id: "section.fallbackModel",
        title: "Fallback model",
        keywords: "threads new thread default out of usage limit effort reasoning settings",
        action: "section.open",
        payload: { id: "fallbackModel" },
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
      const effort = value ? reasoningChoicesForSelection(models ?? [], value) : null;
      if (picking === "model" && value !== undefined) {
        return {
          title: "fallback model · Model",
          items: models ? modelList(models) : [{ kind: "note", text: "Loading…" }],
        };
      }
      if (picking === "effort" && value && effort) {
        const current = value;
        return {
          title: "fallback model · Effort",
          items: effort.choices.map((choice) => ({
            kind: "row",
            id: `effort-${choice.id}`,
            label: choice.label,
            run: () =>
              choose("effort", withModelSelectionOption(current, effort.descriptorId, choice.id)),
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
        if (error === null) items.push({ kind: "note", text: "Reading the fallback model…" });
        return { title: "fallback model", items };
      }
      const current = value;
      const option = models?.find(
        (entry) => entry.instanceId === current?.instanceId && entry.model === current.model,
      );
      items.push({
        kind: "row",
        id: "model",
        label: "Fallback model",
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
        text: "Used for new threads when the default model's provider is out of usage.",
      });
      return { title: "fallback model", items };
    },
  };
}
