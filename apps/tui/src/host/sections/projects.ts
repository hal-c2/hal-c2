import type {
  HalC2ProjectFile,
  ProjectScript,
  ProjectScriptIcon,
  ServerProvider,
} from "@hal-c2/contracts";

import { projectLabel, type TuiProjectShell } from "../../orchestrationV2Adapter.ts";
import {
  actionTimes,
  importableProjectActions,
  nextProjectActionId,
  PROJECT_ACTION_ICONS,
  projectActionFromFile,
  readProjectFile,
  validateProjectAction,
  withSettleAction,
} from "../../projectActions.ts";
import {
  checkoutsOf,
  organizeActions,
  organizeCheckouts,
  organizeProjects,
  renameCheckouts,
} from "../projectCheckouts.ts";
import { idOnItsMachine, providerSwitches, withProviderSwitch } from "../../projectProviders.ts";
import { soleProjectScope } from "../../store.ts";
import type { PaletteCommand } from "../paletteState.ts";
import type {
  SectionHost,
  SectionItem,
  SectionPage,
  SettingsSection,
} from "../settingsSections.ts";
import { printable } from "../../controlCharacters.ts";
import { providerName } from "../../models.ts";
import { changeSettings, errorText, type Machine, plural, readSettings } from "./shared.ts";

type ShellProject = NonNullable<
  ReturnType<SectionHost["store"]["getState"]>["shell"]
>["projects"][number];

type View =
  | { readonly kind: "list" }
  | { readonly kind: "project"; readonly projectId: string }
  | { readonly kind: "action"; readonly projectId: string; readonly actionId: string }
  | {
      readonly kind: "newAction";
      readonly projectId: string;
      name: string;
      command: string;
      icon: ProjectScriptIcon;
      problem: string | null;
    };

const ENV_MODE_LABEL = { worktree: "New worktree", local: "Project folder" } as const;

/** Where a project's agent sessions load its environment from (`projectEnvironment`). */
type EnvironmentSource = "off" | "auto" | "dotenv";
const ENVIRONMENT_SOURCES: ReadonlyArray<EnvironmentSource> = ["off", "auto", "dotenv"];
const ENVIRONMENT_LABEL = { off: "Off", auto: "mise and direnv", dotenv: "A dotenv file" } as const;
const DEFAULT_ENVIRONMENT_FILE = ".env";

/** The MC the terminal is connected to. */
const HERE: Machine = {
  id: "local",
  label: "This machine",
  local: true,
  online: true,
  version: null,
  capabilities: null,
  host: null,
};

type Settings = Readonly<Record<string, unknown>>;
const record = (value: unknown): Settings =>
  typeof value === "object" && value !== null && !Array.isArray(value) ? (value as Settings) : {};
const overridesOf = (settings: Settings) => record(settings.projectSettingsOverrides);

/** The project's environment setting: its override, else the environment's; unknown is off. */
function environmentOf(settings: Settings, projectId: string) {
  const own = record(overridesOf(settings)[projectId]);
  const source = own.projectEnvironment ?? settings.projectEnvironment;
  const file = own.projectEnvironmentFile ?? settings.projectEnvironmentFile;
  return {
    source: ENVIRONMENT_SOURCES.find((known) => known === source) ?? "off",
    file: typeof file === "string" && file.trim() !== "" ? file.trim() : DEFAULT_ENVIRONMENT_FILE,
  };
}

const SANDBOX_TIERS = ["off", "os", "microvm"] as const;
const SANDBOX_LABEL = { off: "Off", os: "OS sandbox", microvm: "MicroVM" } as const;
type SandboxTier = (typeof SANDBOX_TIERS)[number];

/** The project's containment tier and the more hosts its agents may reach. */
function sandboxOf(settings: Settings, projectId: string) {
  const own = record(overridesOf(settings)[projectId]);
  const saved = own.agentSandbox ?? settings.agentSandbox;
  const tier: SandboxTier =
    saved === true || saved === "os" ? "os" : saved === "microvm" ? "microvm" : "off";
  const hosts = own.agentSandboxAllowedHosts ?? settings.agentSandboxAllowedHosts;
  return {
    tier,
    hosts: Array.isArray(hosts)
      ? hosts.filter((host): host is string => typeof host === "string")
      : [],
  };
}

/** The hosts a typed list names: split on commas, spaces and lines, each once. */
export function parseHosts(typed: string): string[] {
  return [...new Set(typed.split(/[,\s]+/).filter((host) => host !== ""))];
}

/** Run the row's project action in the open thread's terminal (`project.action.run`). */
export const RUN_PROJECT_ACTION = "project.action.run";

/**
 * Projects: each one's folder and workspace trust, where its new threads start,
 * where its agent sessions load its environment from and whether they run in
 * the sandbox (its owning MC's settings), its actions (named commands, run in
 * the open thread's terminal after the trust check) with what its hal-c2.json
 * offers to import, and removing it from HAL-C2. Changes go to the MC as
 * `project.update`; the page follows the shell snapshot. Removing a project and
 * the palette's run entries are the workspace feature's (`features/workspace.ts`).
 */
export function projectsSection(
  host: SectionHost,
  options: {
    /** Run an action in the open thread's terminal; false when no thread of the project is open. */
    readonly runAction: (projectId: string, script: ProjectScript) => boolean;
    /** Ask before removing the project, and remove it (the workspace feature's flow). */
    readonly removeProject: (projectId: string) => void;
    /** The MC that has the project keeps its pin and archive: only then are they offered. */
    readonly keepsOrganization: (project: TuiProjectShell) => boolean;
  },
): SettingsSection {
  const { client, store } = host;
  let view: View = { kind: "list" };
  /** The machine whose projects are listed, kept until the user picks another; null is all. */
  let machineId: string | null = null;
  let unsubscribe: (() => void) | null = null;
  // Each project's hal-c2.json as last read (null: none, or not valid).
  const files = new Map<string, HalC2ProjectFile | null>();
  const reading = new Set<string>();
  // The owning MC's settings as last read, for the project environment and sandbox rows
  // (undefined: loading, null: offline or unreadable).
  let settings: Settings | null | undefined;
  let settingsError: string | null = null;
  let settingsMachineKey: string | null = null;
  let settingsOffline = false;
  let settingsGeneration = 0;
  /** The providers of that MC; null until it lists them. */
  let providers: ReadonlyArray<ServerProvider> | null = null;
  let switchSaves: Promise<void> = Promise.resolve();
  let pendingSwitches = 0;

  const projects = (): ReadonlyArray<ShellProject> => store.getState().shell?.projects ?? [];
  const project = (id: string) => projects().find((candidate) => candidate.id === id) ?? null;
  const scriptsOf = (target: ShellProject): ReadonlyArray<ProjectScript> => target.scripts ?? [];

  /**
   * The MC that owns `target`: this machine when alone or matching the cluster's
   * home entry (`shell.machines[0]`), else the peer named by `target.machineId`.
   */
  const machineFor = (target: ShellProject): Machine => {
    const machines = store.getState().shell?.machines;
    const home = machines?.[0]?.id;
    if (target.machineId === undefined || target.machineId === home) return HERE;
    const listed = machines?.find((candidate) => candidate.id === target.machineId);
    return {
      id: target.machineId,
      label: listed?.label ?? target.machine ?? target.machineId,
      local: false,
      online: listed?.online ?? true,
      version: null,
      capabilities: null,
      host: null,
    };
  };

  /** The project the user is in: the open thread's, the list's scope, or the only one. */
  const currentProject = (): ShellProject | null => {
    const state = store.getState();
    const selection = state.selection;
    const threadProject =
      selection?.kind === "thread"
        ? state.shell?.threads.find((thread) => thread.id === selection.id)?.projectId
        : selection?.kind === "project"
          ? selection.id
          : null;
    const id = threadProject ?? soleProjectScope(state);
    if (id) return project(id);
    return projects().length === 1 ? projects()[0]! : null;
  };

  const readFile = (target: ShellProject) => {
    if (reading.has(target.id)) return;
    reading.add(target.id);
    void host.track(
      readProjectFile(client.readFile, target.workspaceRoot).then((file) => {
        reading.delete(target.id);
        files.set(target.id, file);
        host.refresh();
      }),
    );
  };

  const readEnvironment = (target: ShellProject): Promise<void> => {
    const machine = machineFor(target);
    const machineKey = machine.local ? "local" : machine.id;
    const asked = ++settingsGeneration;
    if (settingsMachineKey !== machineKey) {
      settings = undefined;
      settingsError = null;
      settingsMachineKey = machineKey;
      providers = null;
    }
    if (!machine.online) {
      settings = null;
      settingsError = `${machine.label} is offline.`;
      settingsOffline = true;
      host.refresh();
      return Promise.resolve();
    }
    settingsOffline = false;
    void host.track(
      client.getServerConfig(target.workspaceRoot, target.id).then(
        (config) => {
          if (settingsMachineKey !== machineKey) return;
          providers = config.providers ?? [];
          host.refresh();
        },
        () => undefined,
      ),
    );
    return host.track(
      readSettings(client, machine).then(
        (document) => {
          // One read before a switch was saved would show it back for a moment.
          if (asked !== settingsGeneration || pendingSwitches > 0) return;
          settings = document.settings;
          settingsError = null;
          host.refresh();
        },
        (cause: unknown) => {
          if (asked !== settingsGeneration) return;
          settings = null;
          settingsError = errorText(cause);
          host.refresh();
        },
      ),
    );
  };

  const changeEnvironment = (target: ShellProject, change: Record<string, unknown>) => {
    const machine = machineFor(target);
    if (!machine.online) {
      host.status(`${machine.label} is offline.`, "warning");
      return;
    }
    const projectId = idOnItsMachine(target);
    void host.track(
      changeSettings(client, machine, (current) => {
        const overrides = overridesOf(current);
        return {
          ...current,
          projectSettingsOverrides: {
            ...overrides,
            [projectId]: { ...record(overrides[projectId]), ...change },
          },
        };
      }).then(
        () => readEnvironment(target),
        (cause: unknown) => host.status(`Could not save the setting: ${errorText(cause)}`, "error"),
      ),
    );
  };

  // Loading runs the checkout's own configuration, which the page says beside the row.
  const environmentRows = (target: ShellProject): SectionItem[] => {
    const machine = machineFor(target);
    if (!machine.online || settings === null) {
      return [
        { kind: "row", id: "environment", label: "Project environment", value: "Unavailable" },
      ];
    }
    if (settings === undefined) {
      return [{ kind: "row", id: "environment", label: "Project environment", value: "…" }];
    }
    const { source, file } = environmentOf(settings, idOnItsMachine(target));
    const rows: SectionItem[] = [
      {
        kind: "row",
        id: "environment",
        label: "Project environment",
        value: ENVIRONMENT_LABEL[source],
        run: () =>
          changeEnvironment(target, {
            projectEnvironment: ENVIRONMENT_SOURCES[(ENVIRONMENT_SOURCES.indexOf(source) + 1) % 3]!,
          }),
      },
    ];
    if (source === "dotenv") {
      rows.push({
        kind: "row",
        id: "environment-file",
        label: "Dotenv file",
        value: file,
        run: () =>
          host.ask(
            { label: "Dotenv file", value: file, placeholder: DEFAULT_ENVIRONMENT_FILE },
            (text) => {
              const next = text.trim() === "" ? DEFAULT_ENVIRONMENT_FILE : text.trim();
              if (next !== file) changeEnvironment(target, { projectEnvironmentFile: next });
            },
          ),
      });
    }
    rows.push({
      kind: "note",
      text: "Gives agents the variables a terminal in the thread's checkout would have. Loading runs the checkout's own mise, direnv or dotenv configuration, so turn it on only for a checkout you trust.",
    });
    return rows;
  };

  // The owning MC's row decides what is active, including on another machine;
  // its settings are the fallback for an older MC and while edits land.
  const sandboxRows = (target: ShellProject): SectionItem[] => {
    const machine = machineFor(target);
    const state = target.agentSandbox;
    const stateTier: SandboxTier | null =
      state?.on === undefined ? null : state.on ? (state.tier ?? "os") : "off";

    if (!machine.online || settings === null) {
      if (machine.local && stateTier === null) return [];
      const reason = stateTier === "off" || stateTier === null ? "" : (state?.reason ?? "");
      const unavailableNote = !machine.online
        ? `${machine.label} is offline. Reconnect it to change this project's sandbox settings.`
        : `Could not read ${machine.local ? "this machine's" : `${machine.label}'s`} settings${
            settingsError ? ` (${settingsError})` : ""
          }. Sandbox settings cannot be changed right now.`;
      const rows: SectionItem[] = [
        {
          kind: "row",
          id: "sandbox",
          label: "Agent sandbox",
          value: stateTier === null ? "Unavailable" : SANDBOX_LABEL[stateTier],
          tone: "dim",
        },
        { kind: "note", text: unavailableNote, tone: "dim" },
      ];
      if (reason !== "") {
        rows.push({ kind: "note", text: `${reason} Its turns fail until it can.` });
      }
      return rows;
    }

    if (settings === undefined) return [];
    const own = sandboxOf(settings, idOnItsMachine(target));
    const tier: SandboxTier = stateTier ?? own.tier;
    const reason = tier === "off" ? "" : (state?.reason ?? "");
    const { hosts } = own;
    const listed = hosts.join(", ");
    const rows: SectionItem[] = [
      {
        kind: "row",
        id: "sandbox",
        label: "Agent sandbox",
        value: SANDBOX_LABEL[tier],
        run: () =>
          changeEnvironment(target, {
            agentSandbox: SANDBOX_TIERS[(SANDBOX_TIERS.indexOf(tier) + 1) % SANDBOX_TIERS.length]!,
          }),
      },
    ];
    if (tier !== "off") {
      rows.push({
        kind: "row",
        id: "sandbox-hosts",
        label: "Allowed hosts",
        value: listed === "" ? "None" : listed,
        run: () =>
          host.ask(
            {
              label: "Allowed hosts",
              value: listed,
              placeholder: "example.com, *.example.com, host:8443",
            },
            (text) => {
              const next = parseHosts(text);
              if (next.join(", ") !== listed) {
                changeEnvironment(target, { agentSandboxAllowedHosts: next });
              }
            },
          ),
      });
    }
    rows.push({
      kind: "note",
      text:
        reason !== ""
          ? `${reason} Its turns fail until it can.`
          : "Agents write only to the thread's checkout and reach only their provider, the git forges over HTTPS and the hosts you allow. A machine that cannot sandbox fails the turn and says why.",
    });
    return rows;
  };

  /**
   * Switch `instance` for every checkout the project has on this machine, or hand it back to
   * the environment (null). Shown at once; the presses are saved in their order, and what the
   * MC then holds is read once the last is done.
   */
  const switchProvider = (target: ShellProject, instance: string, enabled: boolean | null) => {
    const machine = machineFor(target);
    const ids = checkoutsOf(projects(), target)
      .filter((row) => row.machineId === target.machineId)
      .map(idOnItsMachine);
    const change = (current: Settings) => withProviderSwitch(current, ids, instance, enabled);
    if (settings) settings = change(settings);
    pendingSwitches += 1;
    host.refresh();
    switchSaves = switchSaves
      .then(() => changeSettings(client, machine, change))
      .then(
        () => undefined,
        (cause: unknown) =>
          host.status(`Could not save the provider switch: ${errorText(cause)}`, "error"),
      )
      .then(() => {
        pendingSwitches -= 1;
        const shown = view.kind === "list" ? null : project(view.projectId);
        if (pendingSwitches === 0 && shown) return readEnvironment(shown);
      });
    void host.track(switchSaves);
  };

  const providerRows = (target: ShellProject): SectionItem[] => {
    if (!settings || !providers?.length || !machineFor(target).online) return [];
    const switches = providerSwitches(settings, idOnItsMachine(target));
    return [
      { kind: "blank" },
      { kind: "heading", text: "Providers" },
      ...providers.flatMap((provider): SectionItem[] => {
        const id = provider.instanceId;
        const own = switches[id];
        const enabled = own ?? provider.enabled !== false;
        const name = printable(providerName(provider));
        const row: SectionItem = {
          kind: "row",
          id: `provider-${id}`,
          label: name,
          value: `${enabled ? "On" : "Off"}${own === undefined ? "" : " · this project"}`,
          run: () => switchProvider(target, id, !enabled),
        };
        if (own === undefined) return [row];
        return [
          row,
          {
            kind: "row",
            id: `provider-clear-${id}`,
            label: `Clear project override: ${name}`,
            run: () => switchProvider(target, id, null),
          },
        ];
      }),
    ];
  };

  const saveScripts = (
    target: ShellProject,
    scripts: ReadonlyArray<ProjectScript>,
    done: string,
  ) => {
    void host.track(client.updateProject(target.id as never, { scripts })).then(
      () => {
        host.status(done, "success");
        host.refresh();
      },
      (cause: unknown) => host.status(`Could not save the action: ${errorText(cause)}`, "error"),
    );
  };

  const changeTrust = (target: ShellProject, trusted: boolean) => {
    void host.track(client.updateProject(target.id as never, { trusted })).then(
      () => {
        host.status(
          trusted ? `Trusted ${target.title}.` : `${target.title} is untrusted.`,
          "success",
        );
        host.refresh();
      },
      (cause: unknown) => host.status(`Could not save project trust: ${errorText(cause)}`, "error"),
    );
  };

  const askToTrust = (target: ShellProject) => {
    host.confirm(
      `Trust ${target.title}? Repository-supplied setup scripts, project actions and environment commands may run.`,
      () => changeTrust(target, true),
    );
  };

  const run = (target: ShellProject, script: ProjectScript) => {
    if (target.trusted === false) {
      askToTrust(target);
      return;
    }
    if (!options.runAction(target.id, script)) {
      host.status(`Open a thread in ${target.title} to run its actions.`, "warning");
    }
  };

  const importActions = (target: ShellProject, names: ReadonlyArray<string> | null) => {
    const offered = importableProjectActions(
      files.get(target.id)?.scripts ?? [],
      scriptsOf(target),
    );
    const chosen = names === null ? offered : offered.filter((entry) => names.includes(entry.name));
    if (chosen.length === 0) return;
    const scripts = [...scriptsOf(target)];
    const had = scripts.length;
    for (const entry of chosen) {
      scripts.push(
        projectActionFromFile(
          nextProjectActionId(
            entry.name,
            scripts.map((script) => script.id),
          ),
          entry,
        ),
      );
    }
    // As the MC does: the first that comes with the mark takes it.
    const onSettle = scripts.slice(had).find((script) => script.runOnSettle);
    saveScripts(
      target,
      onSettle ? withSettleAction(scripts, onSettle.id, true) : scripts,
      chosen.length === 1
        ? `Imported ${chosen[0]!.name}.`
        : `Imported ${plural(chosen.length, "action")}.`,
    );
  };

  const listPage = (): SectionPage => {
    const items: SectionItem[] = [];
    if (projects().length === 0) {
      items.push({ kind: "note", text: "No projects yet. Add one from the command palette." });
    }
    const machines = store.getState().shell?.machines ?? [];
    // A chosen machine that has left the cluster: every machine's again.
    const only = machines.find((machine) => machine.id === machineId) ?? null;
    if (machines.length > 1) {
      items.push({
        kind: "row",
        id: "machine",
        label: "Machine",
        value: only?.label ?? "All machines",
        run: () => {
          machineId = machines[only ? machines.indexOf(only) + 1 : 0]?.id ?? null;
          host.refresh();
        },
      });
    }
    const { pickable, pinned, archived } = organizeProjects(projects());
    const listed = [...pickable, ...archived].filter(
      (entry) => only === null || (entry.machineId ?? machines[0]!.id) === only.id,
    );
    if (only && listed.length === 0) {
      items.push({ kind: "note", text: `No projects on ${only.label}.` });
    }
    for (const entry of listed) {
      items.push({
        kind: "row",
        id: `project-${entry.id}`,
        label: projectLabel(entry),
        value: [
          ...(pinned.has(entry.id) ? ["Pinned"] : []),
          ...(archived.includes(entry) ? ["Archived"] : []),
          ...(entry.trusted === false ? ["Untrusted"] : []),
          entry.workspaceRoot,
        ].join(" · "),
        clip: true,
        run: () => {
          view = { kind: "project", projectId: entry.id };
          readFile(entry);
          void readEnvironment(entry);
          host.refresh();
        },
      });
    }
    return { title: "projects", items };
  };

  const workspaceRow = (target: ShellProject): SectionItem => {
    const own = target.defaultThreadEnvMode ?? null;
    const fromFile = files.get(target.id)?.defaultThreadEnvMode ?? null;
    const order = [null, "worktree", "local"] as const;
    return {
      kind: "row",
      id: "workspace",
      label: "New threads start in",
      value:
        own !== null
          ? ENV_MODE_LABEL[own]
          : fromFile !== null
            ? `${ENV_MODE_LABEL[fromFile]} (from hal-c2.json)`
            : "The environment's default",
      run: () => {
        const next = order[(order.indexOf(own) + 1) % order.length] ?? null;
        void host
          .track(client.updateProject(target.id as never, { defaultThreadEnvMode: next }))
          .then(
            () => host.refresh(),
            (cause: unknown) =>
              host.status(`Could not save the setting: ${errorText(cause)}`, "error"),
          );
      },
    };
  };

  /** The model new threads here start on, as the project's MC says it; an older one does not. */
  const modelRow = (target: ShellProject): SectionItem[] => {
    const model = target.newThreadFallback?.defaultModelSelection ?? target.newThreadModelSelection;
    if (!model) return [];
    const provider = providers?.find(({ instanceId }) => instanceId === model.instanceId);
    const name = provider?.models.find(({ slug }) => slug === model.model)?.name ?? model.model;
    const account = provider ? providerName(provider) : model.instanceId;
    return [
      {
        kind: "row",
        id: "model",
        label: "Default model",
        value: printable(`${account} · ${name}`),
      },
    ];
  };

  const organizeRows = (target: ShellProject): SectionItem[] =>
    organizeActions(checkoutsOf(projects(), target), options.keepsOrganization).map((action) => ({
      kind: "row",
      id: action.id,
      label: action.label,
      value: {
        Pin: "Lists it before the other projects",
        Unpin: "Pinned · listed before the other projects",
        Archive: "Leaves the project pickers; keeps its threads, settings and files",
        Unarchive: "Archived · not offered in the project pickers",
      }[action.label],
      run: () => void host.track(organizeCheckouts(host, action, target.title, errorText)),
    }));

  const projectPage = (target: ShellProject): SectionPage => {
    const items: SectionItem[] = [
      {
        kind: "row",
        id: "name",
        label: "Name",
        value: target.title,
        run: () =>
          host.ask({ label: "Project name", value: target.title }, (title) => {
            if (title !== "" && title === target.title) return;
            void host.track(
              renameCheckouts(host, checkoutsOf(projects(), target), title, errorText),
            );
          }),
      },
      { kind: "row", id: "folder", label: "Folder", value: target.workspaceRoot },
      {
        kind: "row",
        id: "trust",
        label: "Workspace trust",
        value:
          target.trusted === false
            ? "Untrusted · repository commands deferred"
            : "Trusted · repository commands may run",
        tone: target.trusted === false ? "warning" : "text",
        run: () => (target.trusted === false ? askToTrust(target) : changeTrust(target, false)),
      },
      ...organizeRows(target),
      workspaceRow(target),
      ...modelRow(target),
      ...environmentRows(target),
      ...sandboxRows(target),
      ...providerRows(target),
      { kind: "blank" },
      { kind: "heading", text: "Actions" },
    ];
    const scripts = scriptsOf(target);
    if (scripts.length === 0) {
      items.push({
        kind: "note",
        text: "No actions. An action is a named command, such as starting the dev server.",
      });
    }
    for (const script of scripts) {
      items.push({
        kind: "row",
        id: `action-${script.id}`,
        label: script.name,
        value: `${script.command}${actionTimes(script)}`,
        run: () => {
          view = { kind: "action", projectId: target.id, actionId: script.id };
          host.refresh();
        },
      });
    }
    items.push({
      kind: "row",
      id: "add-action",
      label: "+ Add an action",
      tone: "accent",
      run: () => {
        view = {
          kind: "newAction",
          projectId: target.id,
          name: "",
          command: "",
          icon: "play",
          problem: null,
        };
        host.refresh();
        host.select("new-name");
      },
    });
    const offered = importableProjectActions(files.get(target.id)?.scripts ?? [], scripts);
    if (offered.length > 0) {
      items.push({ kind: "blank" });
      items.push({ kind: "heading", text: "From hal-c2.json" });
      for (const entry of offered) {
        items.push({
          kind: "row",
          id: `import-${entry.name}`,
          label: `Import ${entry.name}`,
          value: entry.command,
          run: () => importActions(target, [entry.name]),
        });
      }
      if (offered.length > 1) {
        items.push({
          kind: "row",
          id: "import-all",
          label: `Import all ${offered.length} actions`,
          tone: "accent",
          run: () => importActions(target, null),
        });
      }
    }
    items.push({ kind: "blank" });
    items.push({
      kind: "row",
      id: "remove",
      label: "Remove project…",
      tone: "error",
      run: () => options.removeProject(target.id),
    });
    return { title: `project · ${projectLabel(target)}`, items };
  };

  const actionPage = (target: ShellProject, script: ProjectScript): SectionPage => {
    const change = (patch: Partial<ProjectScript>, done: string) =>
      saveScripts(
        target,
        scriptsOf(target).map((entry) => (entry.id === script.id ? { ...entry, ...patch } : entry)),
        done,
      );
    const settler = scriptsOf(target).find(
      (entry) => entry.runOnSettle && entry.id !== script.id,
    )?.name;
    const edit = (field: "name" | "command", label: string) =>
      host.ask({ label, value: script[field] }, (text) => {
        const problem = validateProjectAction({ ...script, [field]: text });
        if (problem) {
          host.status(problem, "warning");
          return;
        }
        if (text !== script[field]) change({ [field]: text }, "Action saved.");
      });
    return {
      title: `project · ${projectLabel(target)} · ${script.name}`,
      items: [
        {
          kind: "row",
          id: "run",
          label: "Run",
          tone: "accent",
          value: "in the open thread's terminal",
          run: () => run(target, script),
        },
        { kind: "blank" },
        {
          kind: "row",
          id: "name",
          label: "Name",
          value: script.name,
          run: () => edit("name", "Name"),
        },
        {
          kind: "row",
          id: "command",
          label: "Command",
          value: script.command,
          run: () => edit("command", "Command"),
        },
        {
          kind: "row",
          id: "icon",
          label: "Icon",
          value: script.icon,
          run: () =>
            change(
              {
                icon: PROJECT_ACTION_ICONS[
                  (PROJECT_ACTION_ICONS.indexOf(script.icon) + 1) % PROJECT_ACTION_ICONS.length
                ]!,
              },
              "Action saved.",
            ),
        },
        {
          kind: "row",
          id: "run-on-settle",
          label: "Run when a thread settles",
          value: script.runOnSettle
            ? "On · in the thread's worktree"
            : settler
              ? `Off · ${printable(settler)} runs then`
              : "Off",
          run: () => {
            const runs = !script.runOnSettle;
            saveScripts(
              target,
              withSettleAction(scriptsOf(target), script.id, runs),
              !runs
                ? `${script.name} no longer runs when a thread settles.`
                : `${script.name} runs when a thread settles${settler ? `; ${settler} no longer does` : ""}.`,
            );
          },
        },
        {
          kind: "row",
          id: "stop-on-settle",
          label: "Stop when its thread settles",
          value: script.stopOnSettle ? "On · in a terminal of its own" : "Off",
          run: () =>
            change(
              { stopOnSettle: !script.stopOnSettle },
              script.stopOnSettle
                ? `${script.name} keeps running when its thread settles.`
                : `${script.name} stops when its thread settles, from its next run.`,
            ),
        },
        { kind: "blank" },
        {
          kind: "row",
          id: "delete",
          label: "Delete action…",
          tone: "error",
          run: () =>
            host.confirm(`Delete action "${script.name}"? This cannot be undone.`, () => {
              view = { kind: "project", projectId: target.id };
              saveScripts(
                target,
                scriptsOf(target).filter((entry) => entry.id !== script.id),
                `Deleted ${script.name}.`,
              );
            }),
        },
      ],
    };
  };

  const newActionPage = (
    target: ShellProject,
    form: Extract<View, { kind: "newAction" }>,
  ): SectionPage => {
    const text = (field: "name" | "command", label: string, placeholder: string): SectionItem => ({
      kind: "row",
      id: `new-${field}`,
      label,
      value: form[field] === "" ? "—" : form[field],
      run: () =>
        host.ask({ label, value: form[field], placeholder }, (next) => {
          form[field] = next;
          form.problem = null;
          host.refresh();
        }),
    });
    return {
      title: `project · ${projectLabel(target)} · new action`,
      items: [
        ...(form.problem ? [{ kind: "note", text: form.problem, tone: "error" } as const] : []),
        text("name", "Name", "Dev"),
        text("command", "Command", "bun dev"),
        {
          kind: "row",
          id: "new-icon",
          label: "Icon",
          value: form.icon,
          run: () => {
            form.icon =
              PROJECT_ACTION_ICONS[
                (PROJECT_ACTION_ICONS.indexOf(form.icon) + 1) % PROJECT_ACTION_ICONS.length
              ]!;
            host.refresh();
          },
        },
        { kind: "blank" },
        {
          kind: "row",
          id: "new-add",
          label: "Add action",
          tone: "accent",
          run: () => {
            const problem = validateProjectAction(form);
            if (problem) {
              form.problem = problem;
              host.status(problem, "warning");
              host.refresh();
              return;
            }
            const scripts = scriptsOf(target);
            view = { kind: "project", projectId: target.id };
            saveScripts(
              target,
              [
                ...scripts,
                {
                  id: nextProjectActionId(
                    form.name,
                    scripts.map((script) => script.id),
                  ),
                  name: form.name.trim(),
                  command: form.command.trim(),
                  icon: form.icon,
                  runOnWorktreeCreate: false,
                } as ProjectScript,
              ],
              `Added ${form.name.trim()}.`,
            );
            host.refresh();
          },
        },
      ],
    };
  };

  const commands = (): PaletteCommand[] => {
    const list: PaletteCommand[] = [
      {
        id: "section.projects",
        title: "Projects",
        keywords:
          "project settings providers actions scripts remove folder pin archive unarchive environment dotenv mise direnv",
        action: "section.open",
        payload: { id: "projects" },
      },
    ];
    const current = currentProject();
    if (!current) return list;
    list.push({
      id: "section.projects.current",
      title: "Project settings",
      keywords: `${current.title} actions scripts commands hal-c2.json import`,
      action: "section.open",
      payload: { id: "projects", projectId: current.id },
    });
    return list;
  };

  return {
    id: "projects",
    commands,
    open: (payload) => {
      const wanted = payload as { readonly projectId?: unknown };
      const target = typeof wanted?.projectId === "string" ? project(wanted.projectId) : null;
      view = target ? { kind: "project", projectId: target.id } : { kind: "list" };
      unsubscribe ??= store.subscribe(() => {
        if (view.kind === "project") {
          const current = project(view.projectId);
          if (current) {
            const online = machineFor(current).online;
            if (!online) {
              settingsOffline = true;
            } else if (settingsOffline) {
              void readEnvironment(current);
              return;
            }
          }
        }
        host.refresh();
      });
      if (target) {
        files.delete(target.id);
        readFile(target);
        void readEnvironment(target);
      }
    },
    close: () => {
      unsubscribe?.();
      unsubscribe = null;
      files.clear();
      settings = undefined;
      settingsError = null;
      settingsMachineKey = null;
      providers = null;
      settingsOffline = false;
      settingsGeneration += 1;
    },
    back: () => {
      if (view.kind === "list") return false;
      view =
        view.kind === "project" ? { kind: "list" } : { kind: "project", projectId: view.projectId };
      return true;
    },
    page: () => {
      if (view.kind === "list") return listPage();
      const target = project(view.projectId);
      // The project went away (removed here or by another client).
      if (!target) {
        view = { kind: "list" };
        return listPage();
      }
      if (view.kind === "newAction") return newActionPage(target, view);
      if (view.kind === "action") {
        const actionId = view.actionId;
        const script = scriptsOf(target).find((entry) => entry.id === actionId);
        if (script) return actionPage(target, script);
        view = { kind: "project", projectId: target.id };
      }
      return projectPage(target);
    },
    dispatch: (action, payload) => {
      if (action !== RUN_PROJECT_ACTION) return false;
      const wanted = payload as { readonly projectId?: unknown; readonly actionId?: unknown };
      const target = typeof wanted?.projectId === "string" ? project(wanted.projectId) : null;
      const script = target
        ? scriptsOf(target).find((entry) => entry.id === wanted.actionId)
        : undefined;
      if (target && script) run(target, script);
      return true;
    },
  };
}
