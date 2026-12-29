// Adding a project (palette → Add project), host side: pick the machine when there are
// several, then a source, then a local folder to register, a repository and the folder to
// clone it into, or just the name of a new project.
// The add-project flow and its rows; the
// AddProject brick paints `addProject` and dispatches `project.add.*`.
import type {
  FilesystemBrowseResult,
  ProjectCreateNewResult,
  SourceControlDiscoveryResult,
} from "@hal-c2/contracts";
import {
  addProjectRemoteSourceLabel,
  buildAddProjectRemoteSourceReadiness,
  getAddProjectInitialQuery,
  getCloneDestinationBrowsePath,
  getCloneDestinationPath,
  getCloneDirectoryName,
  getDefaultCloneUrl,
  newProjectHosts,
  normalizePastedCloneUrl,
  refusedFolderOwner,
  resolveAddProjectPath,
  sortAddProjectProviderSources,
  type AddProjectRemoteSource,
} from "@hal-c2/client-runtime/operations/projects";
import {
  filterFilesystemBrowseEntries,
  getFilesystemBrowsePath,
} from "@hal-c2/client-runtime/state/filesystem";
import {
  appendBrowsePathSegment,
  findProjectByPath,
  hasTrailingPathSeparator,
  inferProjectTitleFromPath,
} from "@hal-c2/client-runtime/state/projects";
import { resolvePastedPath } from "@hal-c2/shared/path";

import type { ProjectAdder, TuiClient } from "../connection.ts";
import { clip, wrapCells } from "../format.ts";
import type { Store } from "../store.ts";
import { THEME } from "../theme.ts";
import { chunk, styled, type StyledText } from "./styledText.ts";

type Step = "machine" | "source" | "local" | "repository" | "destination" | "name";

export interface TuiAddProjectRow {
  /** Position in the whole list, for `project.add.select`. */
  readonly index: number;
  readonly title: string;
  readonly description: string;
  /** A source that needs setup first; choosing it says what to do. */
  readonly disabled: boolean;
  readonly selected: boolean;
  /** The marker and title (and "setup required"), as AddProjectOverlay draws them. */
  readonly line: StyledText;
  /** The indented description row, when there is one. */
  readonly detail: StyledText | null;
}

/** Published under `addProject`. */
export interface TuiAddProjectState {
  readonly open: boolean;
  /** No projects yet: the main area invites the user to add one. */
  readonly invite: boolean;
  readonly step: Step;
  readonly title: string;
  readonly query: string;
  readonly placeholder: string;
  readonly hint: string;
  /**
   * The list has the keys (↑/↓, Enter); otherwise the field does. Tab switches, except while
   * browsing folders: there ↓ goes to the list, ↑ from its top back, and Tab completes or enters.
   */
  readonly listFocused: boolean;
  /** The field's text while the list has the keys: the query, else the placeholder. */
  readonly field: StyledText;
  /** What Enter does to the typed text: Select, Continue, Lookup, Add, Clone… */
  readonly actionLabel: string;
  /** "<title> ▸ <hint>" */
  readonly header: StyledText;
  readonly rows: ReadonlyArray<TuiAddProjectRow>;
  readonly status: "ready" | "loading" | "empty" | "error";
  /** The body line when there are no rows. */
  readonly message: string;
  /** `message`, or in full why the last choice was refused: the status row has room for a few words. */
  readonly messageLine: StyledText | null;
  /** The repository being cloned, while choosing where to clone it. */
  readonly context: {
    readonly title: StyledText;
    readonly description: StyledText;
  } | null;
  readonly pending: boolean;
}

/** A connected machine a project can be added on; `id` is null for an MC on its own. */
export interface AddProjectMachine {
  readonly id: string | null;
  readonly label: string;
}

type NewProjectHost = ReturnType<typeof newProjectHosts>[number];

type Row =
  | { readonly kind: "machine"; readonly machine: AddProjectMachine }
  | { readonly kind: "source"; readonly source: "local" | "new" | AddProjectRemoteSource }
  | { readonly kind: "host"; readonly host: NewProjectHost }
  | { readonly kind: "up"; readonly path: string }
  | { readonly kind: "directory"; readonly name: string };

type Flow =
  | { readonly step: "machine" | "source" | "local" | "name" }
  | { readonly step: "repository"; readonly source: AddProjectRemoteSource }
  | {
      readonly step: "destination";
      readonly source: AddProjectRemoteSource;
      readonly repositoryInput: string;
      readonly repository: { readonly title: string; readonly description: string } | null;
      readonly remoteUrl: string;
    };

export interface AddProjectControllerOptions {
  readonly client: ProjectAdder &
    Pick<TuiClient, "hostPlatform" | "onMachine" | "publishRepository">;
  readonly store: Store;
  /** The connected machines, this client's own first. */
  readonly machines: () => ReadonlyArray<AddProjectMachine>;
  /** Shows where machines are connected; asked for when none is. */
  readonly openConnections: () => void;
  /** Relative paths resolve against the active project's folder, on its own machine. */
  readonly currentProject: () => {
    readonly workspaceRoot: string;
    readonly machineId?: string;
  } | null;
  /** The environment's file system takes "Shop" and "shop" for one folder. */
  readonly foldsCase: () => boolean;
  /** The popover's inner width and the rows its content may take. */
  readonly viewport: () => { readonly width: number; readonly maxRows: number };
  readonly setOpen: (open: boolean) => void;
  /** Start a draft thread in the project that was just added or found. */
  readonly openDraft: (projectId: string) => void;
  readonly publish: (state: TuiAddProjectState) => void;
}

const errorText = (error: unknown) => (error instanceof Error ? error.message : String(error));

export function createAddProjectController(options: AddProjectControllerOptions) {
  const { client, store } = options;
  let flow: Flow | null = null;
  /** The machine the project is added on: a copy of the listed one, so one chosen again is new. */
  let target: AddProjectMachine = { id: null, label: "" };
  /** The host a new project is also published to, privately. */
  let publishTo: NewProjectHost | null = null;
  let query = "";
  let index = 0;
  let listFocused = true;
  let discovery: SourceControlDiscoveryResult | null = null;
  /** The folder new paths start in on the target machine (its `addProjectBaseDirectory`). */
  let baseDirectory: string | null = null;
  let browse: {
    readonly directoryPath: string;
    readonly status: TuiAddProjectState["status"];
    readonly result: FilesystemBrowseResult | null;
  } = { directoryPath: "", status: "empty", result: null };
  let generation = 0;
  let refusal: { readonly text: string; readonly kind: "warning" | "error" } | null = null;
  let pending = false;
  let pendingProjectId: string | null = null;
  const inFlight = new Set<Promise<unknown>>();
  const track = (promise: Promise<unknown>) => {
    inFlight.add(promise);
    void promise.finally(() => inFlight.delete(promise));
  };

  const projects = () => store.getState().shell?.projects ?? [];
  const adder = (): ProjectAdder =>
    (target.id === null ? undefined : client.onMachine?.(target.id)) ?? client;
  /** Whether a project is on the machine `target`: one that names none is on this client's own. */
  const onTarget = (project: { readonly machineId?: string }) =>
    project.machineId === undefined
      ? target.id === null || target.id === options.machines()[0]?.id
      : project.machineId === target.id;
  const currentProjectCwd = () => {
    const current = options.currentProject();
    return current && onTarget(current) ? current.workspaceRoot : null;
  };
  const isBrowseStep = () => flow?.step === "local" || flow?.step === "destination";
  const browsePath = () => getFilesystemBrowsePath(query, client.hostPlatform, isBrowseStep());
  const filtered = () =>
    filterFilesystemBrowseEntries(browse.result?.entries ?? [], browsePath().filterQuery);

  /** The folder `git clone` would make, while choosing where to clone; else empty. */
  const cloneName = () =>
    flow?.step === "destination"
      ? getCloneDirectoryName(flow.repository?.title ?? flow.remoteUrl)
      : "";
  /** The folders offered. The folder a clone will make ends the path without narrowing them. */
  const listedEntries = () => {
    const { filterQuery } = browsePath();
    const name = cloneName();
    const proposed =
      name !== "" &&
      (options.foldsCase()
        ? filterQuery.toLowerCase() === name.toLowerCase()
        : filterQuery === name);
    return proposed
      ? filterFilesystemBrowseEntries(browse.result?.entries ?? [], "").visibleEntries
      : filtered().visibleEntries;
  };
  /** The typed path with the rest of the folder's name, as far as the listed folders agree on it. */
  const completedPath = () => {
    const { visibleEntries, leading } = filtered();
    if (leading.length === 0 && visibleEntries.length > 1) return query;
    const names = (leading.length > 0 ? leading : visibleEntries).map((entry) => entry.name);
    const [first] = names;
    if (first === undefined) return query;
    if (names.length === 1) return appendBrowsePathSegment(query, first);
    let shared = first.length;
    for (const name of names) while (!name.startsWith(first.slice(0, shared))) shared -= 1;
    const { directoryPath, filterQuery } = browsePath();
    return shared > filterQuery.length ? `${directoryPath}${first.slice(0, shared)}` : query;
  };

  type ListedRow = Row & { title: string; description: string; disabled: boolean };
  const matching = <Listed extends ListedRow>(list: ReadonlyArray<Listed>) => {
    const needle = query.trim().toLowerCase();
    return list.filter(
      (row) =>
        row.title.toLowerCase().includes(needle) || row.description.toLowerCase().includes(needle),
    );
  };
  const machineRows = () =>
    options.machines().map((machine) => ({
      kind: "machine" as const,
      machine,
      title: machine.label,
      description: "",
      disabled: false,
    }));
  /** The new project's choices: the machine it is made on, and the host it is published to. */
  const nameRows = (): ReadonlyArray<ListedRow> => {
    const machines = machineRows();
    const mark = (on: boolean) => (on ? "[x]" : "[ ]");
    return [
      ...(machines.length > 1
        ? machines.map((row) => ({
            ...row,
            title: `${mark(row.machine.id === target.id)} On ${row.title}`,
          }))
        : []),
      ...newProjectHosts(discovery).map((host) => ({
        kind: "host" as const,
        host,
        title: `${mark(host.kind === publishTo?.kind)} Create private repository on ${host.label}`,
        description: "",
        disabled: false,
      })),
    ];
  };
  const sourceRows = (): ReadonlyArray<ListedRow> => {
    const readiness = buildAddProjectRemoteSourceReadiness(discovery);
    return matching([
      {
        kind: "source" as const,
        source: "local" as const,
        title: "Local folder",
        description: "Browse a folder on disk",
        disabled: false,
      },
      {
        kind: "source" as const,
        source: "url" as const,
        title: "Git URL",
        description: "Clone from a remote URL",
        disabled: false,
      },
      {
        kind: "source" as const,
        source: "new" as const,
        title: "New project",
        description: "Start from just a name",
        disabled: false,
      },
      ...sortAddProjectProviderSources(readiness).map((source) => ({
        kind: "source" as const,
        source,
        title: `${addProjectRemoteSourceLabel(source)} repository`,
        description: readiness[source].ready
          ? `Clone ${addProjectRemoteSourceLabel(source)} owner/repository`
          : (readiness[source].hint ?? "Provider setup required"),
        disabled: !readiness[source].ready,
      })),
    ]);
  };
  const browseRows = () => {
    const path = browsePath();
    return [
      ...(path.canBrowseUp && path.parentPath
        ? [
            {
              kind: "up" as const,
              path: path.parentPath,
              title: "..",
              description: "",
              disabled: false,
            },
          ]
        : []),
      ...listedEntries().map((entry) => ({
        kind: "directory" as const,
        name: entry.name,
        title: entry.name,
        description: entry.fullPath,
        disabled: false,
      })),
    ];
  };
  const rows = (): ReadonlyArray<ListedRow> => {
    if (flow?.step === "machine") return matching(machineRows());
    if (flow?.step === "source") return sourceRows();
    if (flow?.step === "name") return nameRows();
    return isBrowseStep() ? browseRows() : [];
  };
  /** A list to choose from, which has the keys first; the other steps start in the field. */
  const isListStep = (step = flow?.step) => step === "machine" || step === "source";

  /** The typed folder: the listed folder it names, or the text itself. */
  const resolvedPath = () =>
    hasTrailingPathSeparator(query)
      ? (browse.result?.parentPath ?? query)
      : (filtered().exactEntry?.fullPath ?? query);

  const invite = () => store.getState().shell !== null && projects().length === 0;

  /** The highlighted row, or -1 (the typed text) when there is none. */
  const safeIndex = (count: number) =>
    count === 0 ? -1 : Math.min(Math.max(-1, index), count - 1);

  /** Where a new project goes. Its folder's exact name is the MC's to pick. */
  const newProjectPlace = () =>
    `Made in a new folder of ${target.label === "" ? "this environment" : target.label}, named after the project.`;

  /** A folder that does not exist yet: Enter creates it (ChatView's projectWillCreatePath). */
  const willCreatePath = () =>
    isBrowseStep() &&
    browse.status !== "loading" &&
    query.trim().length > 0 &&
    (hasTrailingPathSeparator(query) ? browse.result === null : filtered().exactEntry === null);

  const publish = () => {
    const current = flow;
    const list = rows();
    const step = current?.step ?? "source";
    const source =
      current?.step === "repository" || current?.step === "destination" ? current.source : "url";
    const label = addProjectRemoteSourceLabel(source);
    const palette = THEME;
    const viewport = options.viewport();
    const labelRoom = Math.max(8, viewport.width - 8);
    const selected = safeIndex(list.length);
    const title = `New project · ${
      {
        machine: "Machine",
        source: "Source",
        local: "Local folder",
        repository: label,
        destination: "Clone destination",
        name: "Name",
      }[step]
    }`;
    const placeholder = {
      machine: "Search machines…",
      source: "Search project sources…",
      local: "Enter or browse a project directory",
      repository: source === "url" ? "Enter Git clone URL" : `Enter ${label} owner/repository`,
      destination: "Enter or browse the clone destination",
      name: "Enter a project name",
    }[step];
    const createsPath = willCreatePath();
    const actionLabel = isListStep(step)
      ? "Select"
      : step === "name"
        ? listFocused
          ? "Create ⌃↵"
          : "Create"
        : step === "repository"
          ? source === "url"
            ? "Continue"
            : "Lookup"
          : step === "destination"
            ? createsPath
              ? "Create & Clone"
              : "Clone"
            : createsPath
              ? "Create & Add"
              : "Add";
    const status: TuiAddProjectState["status"] =
      isListStep(step) || step === "name"
        ? list.length > 0
          ? "ready"
          : "empty"
        : step === "repository"
          ? "empty"
          : browse.status;
    const emptyMessage =
      step === "source"
        ? "No matching project source."
        : step === "machine"
          ? "No matching machine."
          : step === "name"
            ? ""
            : step === "repository"
              ? source === "url"
                ? "Enter a Git clone URL and press Enter to continue."
                : "Enter a repository path and press Enter to look it up."
              : createsPath
                ? "Press Enter to create this folder and continue."
                : "No matching folders.";
    const message =
      status === "loading"
        ? "loading…"
        : status === "error"
          ? "failed to load"
          : status === "empty" || list.length === 0
            ? emptyMessage
            : "";
    const context =
      current?.step === "destination"
        ? {
            title: current.repository?.title ?? current.repositoryInput,
            description: current.repository?.description ?? current.remoteUrl,
          }
        : null;
    const browsing = isBrowseStep();
    const hint = listFocused
      ? browsing
        ? "↑/↓ navigate · Enter/Tab open · ↑ at the top edit · Esc back"
        : step === "name"
          ? "↑/↓ navigate · Enter choose · Tab edit · Esc back"
          : "↑/↓ navigate · Enter select · Tab edit · Esc back"
      : step === "name"
        ? list.length > 0
          ? "Enter create · Tab options · Esc back"
          : "Enter create · Esc back"
        : browsing
          ? "Enter action · Tab complete · ↓ browse · Esc back"
          : "Enter action · Tab browse · Esc back";
    // Two rows per entry, under the field, the header, a note and (cloning) the repository.
    const note =
      refusal ?? (step === "name" ? { text: newProjectPlace(), kind: "dim" as const } : null);
    const noteRows = note ? wrapCells(note.text, viewport.width).length : 0;
    const windowSize = Math.max(
      1,
      Math.floor((viewport.maxRows - (context ? 3 : 0) - 3 - noteRows) / 2),
    );
    const start = Math.min(
      Math.max(0, selected - Math.floor(windowSize / 2)),
      Math.max(0, list.length - windowSize),
    );
    options.publish({
      open: current !== null,
      invite: invite(),
      step,
      title,
      query,
      placeholder,
      hint,
      listFocused,
      field: styled(
        chunk(clip(query.length > 0 ? query : placeholder, labelRoom), {
          fg: query.length > 0 ? palette.text : palette.dim,
        }),
      ),
      actionLabel,
      header: styled(
        chunk(`${title} ▸ `, { fg: palette.accent }),
        chunk(hint, { fg: palette.dim }),
      ),
      rows:
        message !== ""
          ? []
          : list.slice(start, start + windowSize).map((row, offset) => {
              const rowIndex = start + offset;
              const active = rowIndex === selected;
              return {
                index: rowIndex,
                title: row.title,
                description: row.description,
                disabled: row.disabled,
                selected: active,
                line: styled(
                  chunk(active ? "▸ " : "  ", { fg: active ? palette.accent : palette.dim }),
                  chunk(clip(row.title, labelRoom), {
                    fg: row.disabled ? palette.faint : active ? palette.text : palette.dim,
                  }),
                  ...(row.disabled ? [chunk("  setup required", { fg: palette.warning })] : []),
                ),
                detail: row.description
                  ? styled(
                      chunk(`    ${clip(row.description, labelRoom)}`, {
                        fg: active ? palette.bg : palette.dim,
                      }),
                    )
                  : null,
              };
            }),
      status,
      message,
      messageLine: note
        ? styled(chunk(note.text, { fg: palette[note.kind] }))
        : message === ""
          ? null
          : styled(chunk(message, { fg: status === "error" ? palette.error : palette.dim })),
      context: context
        ? {
            title: styled(chunk(clip(context.title, labelRoom), { fg: palette.text })),
            description: styled(chunk(clip(context.description, labelRoom), { fg: palette.dim })),
          }
        : null,
      pending,
    });
  };

  /** List the typed path's folder when it changed. */
  const refreshBrowse = () => {
    const directoryPath = isBrowseStep() ? browsePath().directoryPath : "";
    if (directoryPath === browse.directoryPath) return;
    const token = ++generation;
    if (directoryPath.length === 0) {
      browse = { directoryPath, status: "empty", result: null };
      return;
    }
    browse = { directoryPath, status: "loading", result: null };
    track(
      adder()
        .browseFilesystem(directoryPath, currentProjectCwd() ?? undefined)
        .then(
          (result) => {
            if (token !== generation) return;
            browse = {
              directoryPath,
              status: result.entries.length > 0 ? "ready" : "empty",
              result,
            };
            publish();
          },
          (error: unknown) => {
            if (token !== generation) return;
            browse = { directoryPath, status: "error", result: null };
            store.setStatus(`browse failed: ${errorText(error)}`, "error");
            publish();
          },
        ),
    );
  };

  /** Says why a choice was refused, until the user types or goes elsewhere. */
  const refuse = (text: string, reason: string, kind: "warning" | "error") => {
    refusal = { text: reason, kind };
    store.setStatus(text, kind);
    publish();
  };
  const setQuery = (next: string, nextIndex: number) => {
    refusal = null;
    query = next;
    index = nextIndex;
    refreshBrowse();
    publish();
  };
  /** Whether the list has the keys, from its first row (the field keeps the typed text chosen). */
  const focusList = (list: boolean) => {
    listFocused = list;
    index = (list && rows().length > 0) || isListStep() ? 0 : -1;
    publish();
  };
  const go = (next: Flow, nextQuery: string) => {
    flow = next;
    listFocused = isListStep(next.step);
    setQuery(nextQuery, listFocused ? 0 : -1);
  };

  /** Adds the project on `machine`: what it is signed in to is read anew. */
  const aim = (machine: AddProjectMachine) => {
    target = { ...machine };
    discovery = null;
    baseDirectory = null;
    publishTo = null;
    const asked = target;
    track(
      adder()
        .getServerConfig()
        .then(
          ({ settings }) => {
            if (!flow || target !== asked) return;
            const offered = getAddProjectInitialQuery(baseDirectory);
            baseDirectory = settings.addProjectBaseDirectory;
            // The folder list is open already, on the home folder nobody chose.
            if (flow.step === "local" && query === offered)
              setQuery(getAddProjectInitialQuery(baseDirectory), index);
          },
          // Paths start in the home folder.
          () => {},
        ),
    );
    track(
      adder()
        .discoverSourceControl()
        .then(
          (result) => {
            if (!flow || target !== asked) return;
            discovery = result;
            publish();
          },
          // Local folders and Git URLs work without provider discovery.
          () => {},
        ),
    );
  };

  const open = () => {
    if (flow) return;
    const machines = options.machines();
    const [only] = machines;
    if (only === undefined) {
      options.openConnections();
      store.setStatus("No machine is connected. Connect one to add a project.", "warning");
      return;
    }
    if (machines.length > 1) go({ step: "machine" }, "");
    else {
      go({ step: "source" }, "");
      aim(only);
    }
    options.setOpen(true);
  };

  const close = () => {
    if (!flow) return;
    flow = null;
    query = "";
    generation += 1;
    browse = { directoryPath: "", status: "empty", result: null };
    options.setOpen(false);
    publish();
  };

  /** Selects the project and starts a draft there; false until it is listed. */
  const activate = (projectId: string): boolean => {
    if (!projects().some((project) => project.id === projectId)) return false;
    pendingProjectId = null;
    store.followProject(projectId);
    close();
    options.openDraft(projectId);
    store.setStatus("Project added. What should we build?", "success");
    return true;
  };

  const busy = (promise: Promise<unknown>) => {
    pending = true;
    publish();
    track(
      promise.finally(() => {
        pending = false;
        publish();
      }),
    );
  };

  /** Opens the project the MC just added, once it is listed. */
  const added = (projectId: string) => {
    if (activate(projectId)) return;
    pendingProjectId = projectId;
    close();
    store.setStatus("Project added. Waiting for it to appear…", "busy");
  };

  /** Puts a new project on the host the user chose; the messages say which. */
  const publishNew = (created: ProjectCreateNewResult, host: NewProjectHost) => {
    const { projectId, workspaceRoot: cwd } = created;
    const repository = `${host.account}/${inferProjectTitleFromPath(cwd)}` as never;
    store.setStatus(`Publishing to ${host.label}…`, "busy");
    track(
      client
        .publishRepository(
          { cwd, provider: host.kind, repository, visibility: "private", protocol: "auto" },
          projectId,
        )
        .then(
          (result) =>
            store.setStatus(`Published to ${host.label}: ${result.repository.url}`, "success"),
          (error: unknown) =>
            store.setStatus(
              `Project created, but publishing to ${host.label} failed: ${errorText(error)}`,
              "error",
            ),
        ),
    );
  };

  const createNew = () => {
    const name = query.trim();
    if (name === "") {
      store.setStatus("Enter a project name.", "warning");
      return;
    }
    const host = publishTo;
    store.setStatus("Creating project…", "busy");
    busy(
      adder()
        .createNewProject(name)
        .then(
          (created) => {
            added(created.projectId);
            if (created.commitError !== undefined) {
              // A repository with no commit has nothing to publish.
              store.setStatus(
                `Project created${host ? `, not published to ${host.label}` : ""}: its first commit failed: ${created.commitError}`,
                "warning",
              );
            } else if (host) publishNew(created, host);
          },
          (error: unknown) =>
            refuse(`create project failed: ${errorText(error)}`, errorText(error), "error"),
        ),
    );
  };

  const register = (rawPath: string) => {
    const resolution = resolveAddProjectPath({
      rawPath,
      currentProjectCwd: currentProjectCwd(),
      platform: client.hostPlatform,
    });
    if (!resolution.ok) {
      store.setStatus(resolution.error, "warning");
      return;
    }
    const openExisting = (projectId: string) => {
      const opened = activate(projectId);
      if (opened) store.setStatus("Project already added. What should we build?", "info");
      return opened;
    };
    const existing = findProjectByPath(projects().filter(onTarget), resolution.path);
    // Adding an archived project's folder again unarchives it, which its MC does.
    if (existing && !existing.archivedAt && openExisting(existing.id)) return;
    store.setStatus("Adding project…", "busy");
    busy(
      adder()
        .createProject(resolution.path)
        .then(added, (error: unknown) => {
          // Named by the machine that refused, as it knows the project.
          const owner = refusedFolderOwner(error);
          if (owner !== null && (openExisting(owner) || openExisting(`${target.id}:${owner}`)))
            return;
          refuse(`add project failed: ${errorText(error)}`, errorText(error), "error");
        }),
    );
  };

  const destinationFor = (repository: string) =>
    getCloneDestinationPath(
      getAddProjectInitialQuery(baseDirectory),
      getCloneDirectoryName(repository),
    );

  const submitRepository = (current: Extract<Flow, { step: "repository" }>) => {
    const repositoryInput = query.trim();
    if (repositoryInput.length === 0) {
      store.setStatus("Enter a repository or Git URL.", "warning");
      return;
    }
    if (current.source === "url") {
      const remoteUrl = normalizePastedCloneUrl(repositoryInput);
      go(
        { step: "destination", source: "url", repositoryInput, repository: null, remoteUrl },
        destinationFor(remoteUrl),
      );
      store.setStatus("Choose where to clone the repository.", "info");
      return;
    }
    store.setStatus("Looking up repository…", "busy");
    busy(
      adder()
        .lookupRepository(current.source, repositoryInput)
        .then(
          (repository) => {
            if (flow !== current) return;
            go(
              {
                step: "destination",
                source: current.source,
                repositoryInput,
                repository: {
                  title: repository.nameWithOwner,
                  description: getDefaultCloneUrl(repository),
                },
                remoteUrl: getDefaultCloneUrl(repository),
              },
              destinationFor(repository.nameWithOwner),
            );
            store.setStatus("Choose where to clone the repository.", "info");
          },
          (error: unknown) =>
            store.setStatus(`repository lookup failed: ${errorText(error)}`, "error"),
        ),
    );
  };

  const submitDestination = (current: Extract<Flow, { step: "destination" }>) => {
    const resolution = resolveAddProjectPath({
      rawPath: resolvedPath(),
      currentProjectCwd: currentProjectCwd(),
      platform: client.hostPlatform,
    });
    if (!resolution.ok) {
      store.setStatus(resolution.error, "warning");
      return;
    }
    store.setStatus("Cloning repository…", "busy");
    busy(
      adder()
        .cloneRepository(current.remoteUrl, resolution.path)
        .then(
          (result) => register(result.cwd),
          (error: unknown) => store.setStatus(`clone failed: ${errorText(error)}`, "error"),
        ),
    );
  };

  /** Enter: choose the selected row, or act on the typed text (always, when forced). */
  const activateRow = (forceAction = false) => {
    const current = flow;
    if (!current || pending) return;
    const list = rows();
    const row = list[safeIndex(list.length)];
    if (current.step === "machine") {
      if (row?.kind !== "machine") return;
      go({ step: "source" }, "");
      aim(row.machine);
      return;
    }
    if (current.step === "name") {
      if (forceAction || row === undefined) createNew();
      else {
        if (row.kind === "machine" && row.machine.id !== target.id) aim(row.machine);
        if (row.kind === "host") publishTo = row.host.kind === publishTo?.kind ? null : row.host;
        publish();
      }
      return;
    }
    if (current.step === "source") {
      if (row?.kind !== "source") return;
      if (row.disabled) {
        refuse(row.description, row.description, "warning");
        return;
      }
      if (row.source === "local") {
        go({ step: "local" }, getAddProjectInitialQuery(baseDirectory));
      } else if (row.source === "new") {
        go({ step: "name" }, "");
      } else {
        go({ step: "repository", source: row.source }, "");
      }
      return;
    }
    if (current.step === "repository") {
      submitRepository(current);
      return;
    }
    if (!forceAction && (row?.kind === "up" || row?.kind === "directory")) {
      // Into the folder, with the list keeping the keys.
      listFocused = true;
      const name = cloneName();
      setQuery(
        row.kind === "up"
          ? getCloneDestinationPath(row.path, name)
          : name === ""
            ? appendBrowsePathSegment(query, row.name)
            : getCloneDestinationBrowsePath({
                browseDirectoryPath: browsePath().directoryPath,
                selectedDirectoryName: row.name,
                cloneDirectoryName: name,
                caseSensitive: !options.foldsCase(),
              }),
        0,
      );
      return;
    }
    if (current.step === "destination") submitDestination(current);
    else register(resolvedPath());
  };

  const back = () => {
    const current = flow;
    if (!current || pending) return;
    if (current.step === "machine") close();
    else if (current.step === "source") {
      if (options.machines().length > 1) go({ step: "machine" }, "");
      else close();
    } else if (current.step === "destination") {
      go({ step: "repository", source: current.source }, current.repositoryInput);
    } else go({ step: "source" }, "");
  };

  publish();

  return {
    /** Handles `project.add` and `project.add.*`; false for anything else. */
    dispatch: (action: string, payload: unknown): boolean => {
      const field = (name: string) =>
        typeof payload === "object" && payload !== null
          ? (payload as Record<string, unknown>)[name]
          : undefined;
      switch (action) {
        case "project.add":
          open();
          return true;
        case "project.add.input": {
          const text = field("text");
          if (flow && typeof text === "string" && text !== query) {
            setQuery(isBrowseStep() ? resolvePastedPath(query, text) : text, isListStep() ? 0 : -1);
          }
          return true;
        }
        case "project.add.move": {
          // ↑/↓ walk the list while it has the keys, wrapping at either end.
          const delta = field("delta");
          if (!flow || typeof delta !== "number") return true;
          const count = rows().length;
          // Below a field that is typed in, ↓ goes to the list and ↑ from its top back.
          if (!isListStep()) {
            if (!listFocused) {
              if (delta > 0 && count > 0) focusList(true);
              return true;
            }
            if (delta < 0 && index <= 0) {
              focusList(false);
              return true;
            }
          }
          if (!listFocused) return true;
          index =
            count === 0
              ? 0
              : index < 0
                ? delta < 0
                  ? count - 1
                  : 0
                : (index + (delta < 0 ? -1 : 1) + count) % count;
          publish();
          return true;
        }
        case "project.add.toggleFocus":
          if (!flow || (!isListStep() && !isBrowseStep() && rows().length === 0)) return true;
          if (!isBrowseStep()) focusList(!listFocused);
          else if (!listFocused) setQuery(completedPath(), -1);
          else if (rows().length > 0) activateRow();
          else focusList(false);
          return true;
        case "project.add.focusInput":
          if (!flow) return true;
          focusList(false);
          return true;
        case "project.add.action":
          activateRow(true);
          return true;
        case "project.add.select": {
          const rowIndex = field("index");
          if (!flow || typeof rowIndex !== "number") return true;
          index = rowIndex;
          activateRow();
          return true;
        }
        case "project.add.activate":
          activateRow();
          return true;
        case "project.add.back":
          back();
          return true;
        case "project.add.close":
          if (!pending) close();
          return true;
        default:
          return false;
      }
    },
    isOpen: () => flow !== null,
    /** The popover's size changed: re-window the rows. */
    relayout: () => publish(),
    /** The shell changed: the invite follows it, and a new project is picked up. */
    sync: () => {
      if (pendingProjectId !== null && activate(pendingProjectId)) return;
      publish();
    },
    commands: () => [{ title: "Add project", action: "project.add" }],
    settled: async () => {
      while (inFlight.size > 0) await Promise.all([...inFlight]);
    },
  };
}
