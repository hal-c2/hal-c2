import type { SectionHost, SectionItem, SettingsSection } from "../settingsSections.ts";
import { changeSettings, errorText, type Machine, readSettings } from "./shared.ts";

type Settings = Readonly<Record<string, unknown>>;

const KEY = "threadTitleInstructions";

const record = (value: unknown): Settings =>
  typeof value === "object" && value !== null && !Array.isArray(value) ? (value as Settings) : {};

type ShellProject = NonNullable<
  ReturnType<SectionHost["store"]["getState"]>["shell"]
>["projects"][number];

/** The title instructions at a scope: the project's own, else the environment's, else none. */
export function titleInstructions(settings: Settings, projectId: string | null): string {
  const own =
    projectId === null ? {} : record(record(settings.projectSettingsOverrides)[projectId]);
  const value = KEY in own ? own[KEY] : settings[KEY];
  return typeof value === "string" ? value : "";
}

/** Whether the project sets its own instructions. */
export const titleOverridden = (settings: Settings, projectId: string | null): boolean =>
  projectId !== null && KEY in record(record(settings.projectSettingsOverrides)[projectId]);

/**
 * `settings` with the instructions set (`undefined`: cleared) for the
 * environment or, with a project id, for that project's override.
 */
export function withTitleInstructions(
  settings: Settings,
  projectId: string | null,
  value: string | undefined,
): Record<string, unknown> {
  if (projectId === null) {
    const { [KEY]: _dropped, ...rest } = settings;
    return value === undefined ? rest : { ...rest, [KEY]: value };
  }
  const overrides = record(settings.projectSettingsOverrides);
  const { [KEY]: _dropped, ...own } = record(overrides[projectId]);
  return {
    ...settings,
    projectSettingsOverrides: {
      ...overrides,
      [projectId]: value === undefined ? own : { ...own, [KEY]: value },
    },
  };
}

/**
 * Text generation settings: how the MC's title writer is told to write thread
 * titles (`threadTitleInstructions`), for the machine's environment or one
 * project of it, which overrides the environment. "Restore defaults" clears the
 * instructions at the scope shown, so a project follows the environment again.
 */
export function textGenerationSection(host: SectionHost): SettingsSection {
  const { client, store } = host;
  let machines: Machine[] = [];
  let machineId: string | null = null;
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
  const scope = (): string | null => {
    const target = machine();
    if (!target || scopeId === null) return null;
    const project = projectsOf(target).find((candidate) => candidate.id === scopeId);
    if (!project) return null;
    return !target.local && project.id.startsWith(`${target.id}:`)
      ? project.id.slice(target.id.length + 1)
      : project.id;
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
            // the stored one only once the saves have settled (as autoSettle).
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

  const write = (value: string | undefined, saved: string) => {
    const target = machine();
    if (!target) return;
    const projectId = scope();
    generation += 1;
    settings = withTitleInstructions(settings ?? {}, projectId, value);
    host.refresh();
    pendingSaves += 1;
    // One save behind the other, in press order.
    saves = saves
      .then(() =>
        changeSettings(client, target, (current) =>
          withTitleInstructions(current, projectId, value),
        ).then(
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

  return {
    id: "textGeneration",
    machinesChanged: () => load(),
    commands: () => [
      {
        id: "section.textGeneration",
        title: "Text generation",
        keywords: "text generation thread title instructions titles writer settings",
        action: "section.open",
        payload: { id: "textGeneration" },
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
        if (error === null)
          items.push({ kind: "note", text: "Reading the text generation settings…" });
        return { title: "text generation", items };
      }
      const projects = target ? projectsOf(target) : [];
      if (projects.length > 0) {
        const chosen = projects.find((candidate) => candidate.id === scopeId);
        items.push({
          kind: "row",
          id: "scope",
          label: "Applies to",
          value: chosen ? chosen.title : "Every project",
          run: () => {
            const at = projects.findIndex((candidate) => candidate.id === scopeId);
            scopeId = at + 1 < projects.length ? projects[at + 1]!.id : null;
            if (at === -1) scopeId = projects[0]!.id;
            host.refresh();
          },
        });
      }
      const projectId = scope();
      const current = titleInstructions(settings, projectId);
      items.push({
        kind: "row",
        id: "instructions",
        label: "Thread title instructions",
        value: `${current === "" ? "None" : current}${titleOverridden(settings, projectId) ? " · this project" : ""}`,
        tone: "accent",
        run: () =>
          host.ask({ label: "Thread title instructions", value: current }, (typed) =>
            write(typed, "Thread title instructions"),
          ),
      });
      items.push({
        kind: "note",
        text: "Tell the title writer how to name threads, for new titles and regenerated ones.",
      });
      const set =
        projectId === null
          ? current !== "" || KEY in settings
          : titleOverridden(settings, projectId);
      if (set) {
        items.push({
          kind: "row",
          id: "restore",
          label: "Restore defaults",
          run: () => write(undefined, "Thread title instructions"),
        });
      }
      return { title: "text generation", items };
    },
  };
}
