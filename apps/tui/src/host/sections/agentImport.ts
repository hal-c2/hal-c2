// @effect-diagnostics nodeBuiltinImport:off
import * as NodeCrypto from "node:crypto";

import type {
  AgentSessionImportResult,
  AgentSessionProjectCandidate,
  AgentSessionScanResult,
} from "@hal-c2/contracts";

import type { PaletteCommand } from "../paletteState.ts";
import type {
  SectionHost,
  SectionItem,
  SectionPage,
  SettingsSection,
} from "../settingsSections.ts";
import { effectiveScopes } from "./secrets.ts";
import { environmentOf, errorText, type Machine, plural } from "./shared.ts";

// Settings → Import agent sessions: the Claude Code, Codex and Pi projects a machine has
// (`agentSessions.scan`), the ones the user picks, and what importing them did
// (`agentSessions.import`), as the desktop's welcome wizard does it. What a machine's
// page holds outlives leaving it, so coming back never starts a second scan or import.

/** The desktop's default selection: recently used git repositories with real work in them. */
const RECENT_MS = 30 * 24 * 60 * 60 * 1000;
const MIN_THREADS = 3;

const AGENTS: Readonly<Record<string, string>> = {
  claudeAgent: "Claude Code",
  codex: "Codex",
  pi: "Pi",
};

interface Project {
  readonly path: string;
  readonly title: string;
}

interface Failure extends Project {
  readonly reason: string;
}

interface Run {
  /** `lost`: a call got no answer, so how it and the rest went is not known. */
  status: "running" | "done" | "lost";
  /** The projects being imported, in the order they are. */
  readonly projects: ReadonlyArray<Project>;
  /** Ones it was to import that its scan did not return, and whether that scan was cut short. */
  readonly missing: ReadonlyArray<Project>;
  readonly truncated: boolean;
  done: number;
  title: string;
  /** Threads the import made, sessions that were threads already, and ones it could not read. */
  created: number;
  /** How many of the projects those threads came from. */
  createdIn: number;
  existing: number;
  /** Threads an MC that does not say which of them it created answered with. */
  uncounted: number;
  skipped: number;
  readonly failures: Failure[];
}

interface MachineState {
  scanning: boolean;
  scanError: string | null;
  candidates: ReadonlyArray<AgentSessionProjectCandidate> | null;
  truncated: boolean;
  readonly selected: Set<string>;
  /** Settles with the scan under way, and at once when there is none. */
  scanned: Promise<unknown>;
  run: Run | null;
  /** What a retried run has left, kept until the scan it needs first gets through. */
  unfinished: ReadonlyArray<Project> | null;
}

/** The MC gave up waiting on a call it forwarded, which may still be at work. */
const timedOut = (reason: string): boolean =>
  /^(projects\.mutate|agentSessions\.import) timed out$/.test(reason);

/** A call that got no answer: the MC may or may not have done it. */
const outcomeUnknown = (reason: string): boolean =>
  /^(Error: )?(disconnected|not connected)$|noconnection/.test(reason) || timedOut(reason);

export function selectedByDefault(candidate: AgentSessionProjectCandidate, now: number): boolean {
  if (candidate.git === null || candidate.threadCount < MIN_THREADS) return false;
  const last = Date.parse(String(candidate.lastActiveAt ?? ""));
  return last <= now && now - last <= RECENT_MS;
}

/** How an import went, in the page's words; `projects` says how many it came from too. */
export function runSummary(
  run: {
    readonly created: number;
    readonly existing: number;
    readonly uncounted: number;
    readonly skipped: number;
  },
  projects?: number,
): string[] {
  const words: string[] = [];
  const from = projects === undefined ? "" : ` from ${plural(projects, "project")}`;
  if (run.created > 0) words.push(`Imported ${plural(run.created, "new thread")}${from}.`);
  if (run.existing > 0) {
    words.push(
      run.created === 0 && run.uncounted === 0 && run.skipped === 0
        ? `Everything was already imported: ${plural(run.existing, "session")}.`
        : `${plural(run.existing, "session was", "sessions were")} already imported.`,
    );
  }
  if (run.uncounted > 0) {
    const other = run.created + run.existing > 0 ? "other " : "";
    words.push(
      `${plural(run.uncounted, `${other}session is a thread`, `${other}sessions are threads`)} in HAL-C2.`,
    );
  }
  if (run.skipped > 0) {
    words.push(`${plural(run.skipped, "session")} could not be imported.`);
  }
  return words;
}

/** How a run went where it is told in one line: what came in, and what did not. */
function runInOneLine(run: Run, on: Machine): { readonly text: string; readonly ok: boolean } {
  if (run.status === "lost") {
    return {
      text: `Importing from ${on.label} did not finish; open Import agent sessions.`,
      ok: false,
    };
  }
  const words = runSummary(run, run.createdIn);
  const left = run.failures.length + run.missing.length;
  if (left > 0) {
    words.push(`${plural(left, "project")} could not be imported; open Import agent sessions.`);
  } else if (words.length === 0) words.push("There were no sessions to import.");
  return { text: words.join(" "), ok: left === 0 };
}

/**
 * The import of a machine's recent projects, for a page that offers it whole. It is the
 * section's own: one scan, one selection and one run, wherever the user looks at them.
 */
export interface RecentImport {
  /** Reads what this computer has, unless that is known; a run that is over is put away. */
  readonly look: () => void;
  /** Where it stands, in one line; null while nobody asked what there is. */
  readonly state: () => {
    readonly text: string;
    readonly tone: "dim" | "success" | "error";
  } | null;
  /** Imports what is selected, once the scan has said what that is. A run is never repeated. */
  readonly start: () => void;
  /** Hears of every change; the last one to ask does. */
  readonly follow: (changed: () => void) => void;
}

export const agentImportSection = (host: SectionHost): SettingsSection =>
  createAgentImport(host).section;

export function createAgentImport(host: SectionHost): {
  readonly section: SettingsSection;
  readonly recent: RecentImport;
} {
  const { client } = host;
  let changed = () => {};
  const refresh = () => {
    host.refresh();
    changed();
  };
  let machines: Machine[] = [];
  let machineId: string | null = null;
  // Why this session may not import, and whether it may add projects; null when not known.
  let scopes: Set<string> | null = null;
  const states = new Map<string, MachineState>();
  // Project ids this page made, by machine and folder, so a second try does not make two.
  const made = new Map<string, string>();

  const machine = () =>
    machines.find((candidate) => candidate.id === machineId) ??
    machines.find((candidate) => candidate.local) ??
    null;

  const stateOf = (id: string): MachineState => {
    let state = states.get(id);
    if (!state) {
      state = {
        scanning: false,
        scanError: null,
        candidates: null,
        truncated: false,
        selected: new Set(),
        scanned: Promise.resolve(),
        run: null,
        unfinished: null,
      };
      states.set(id, state);
    }
    return state;
  };

  const mayImport = () => scopes === null || scopes.has("orchestration:operate");
  const mayAddProjects = () => scopes === null || scopes.has("terminal:operate");
  const importable = (candidate: AgentSessionProjectCandidate) =>
    candidate.projectId !== undefined || mayAddProjects();

  const call = <T>(on: Machine, method: string, payload: unknown) =>
    client.mcCall<T>(method, payload, environmentOf(on));

  const scan = (on: Machine): Promise<boolean> => {
    const read = readSessions(on);
    stateOf(on.id).scanned = read;
    return read;
  };
  const readSessions = async (on: Machine): Promise<boolean> => {
    const state = stateOf(on.id);
    state.scanning = true;
    state.scanError = null;
    refresh();
    try {
      const result = await call<AgentSessionScanResult>(on, "agentSessions.scan", {});
      state.candidates = result.candidates;
      state.truncated = result.truncated === true;
      state.selected.clear();
      for (const candidate of result.candidates) {
        if (importable(candidate) && selectedByDefault(candidate, host.now())) {
          state.selected.add(candidate.path);
        }
      }
      return true;
    } catch (cause) {
      state.scanError = errorText(cause);
      return false;
    } finally {
      state.scanning = false;
      refresh();
    }
  };

  const projectFor = async (on: Machine, candidate: AgentSessionProjectCandidate) => {
    if (candidate.projectId !== undefined) return candidate.projectId;
    const key = `${on.id}\n${candidate.path}`;
    const projectId = made.get(key) ?? NodeCrypto.randomUUID();
    await call(on, "projects.mutate", {
      type: "project.create",
      projectId,
      title: candidate.title,
      workspaceRoot: candidate.path,
      createWorkspaceRootIfMissing: false,
    });
    made.set(key, projectId);
    return projectId;
  };

  const importAll = async (on: Machine, wanted: ReadonlyArray<Project>) => {
    const state = stateOf(on.id);
    const paths = new Set(wanted.map((each) => each.path));
    const candidates = (state.candidates ?? []).filter((each) => paths.has(each.path));
    const found = new Set(candidates.map((each) => each.path));
    const run: Run = {
      status: "running",
      projects: candidates,
      missing: wanted.filter((each) => !found.has(each.path)),
      truncated: state.truncated,
      done: 0,
      title: "",
      created: 0,
      createdIn: 0,
      existing: 0,
      uncounted: 0,
      skipped: 0,
      failures: [],
    };
    state.run = run;
    for (const candidate of candidates) {
      run.title = candidate.title;
      refresh();
      try {
        const projectId = await projectFor(on, candidate);
        const result = await call<AgentSessionImportResult>(on, "agentSessions.import", {
          projectId,
          expectedWorkspaceRoot: candidate.path,
        });
        const created = result.createdCount;
        if (created === undefined) run.uncounted += result.importedCount;
        else {
          run.created += created;
          if (created > 0) run.createdIn += 1;
          run.existing += result.importedCount - created;
        }
        run.skipped += result.skippedCount;
      } catch (cause) {
        const reason = errorText(cause);
        run.failures.push({ path: candidate.path, title: candidate.title, reason });
        if (outcomeUnknown(reason)) {
          run.status = "lost";
          break;
        }
      }
      run.done += 1;
    }
    if (run.status === "running") run.status = "done";
    const { text, ok } = runInOneLine(run, on);
    host.status(text, ok ? "success" : "error");
    refresh();
  };

  const start = (on: Machine, projects: ReadonlyArray<Project>) => {
    if (stateOf(on.id).run?.status === "running") return;
    void host.track(importAll(on, projects));
  };

  // What did not finish is scanned again first: a project made before the failure
  // shows with its id, and a session that landed is not imported twice.
  const resume = (on: Machine) => {
    const state = stateOf(on.id);
    void host.track(
      scan(on).then((read) => {
        const left = state.unfinished;
        if (!read || !left) return;
        state.unfinished = null;
        state.selected.clear();
        for (const project of left) state.selected.add(project.path);
        return importAll(on, left);
      }),
    );
  };

  const retry = (on: Machine, run: Run) => {
    const state = stateOf(on.id);
    const left = new Map<string, Project>();
    for (const project of [
      ...run.failures,
      ...(run.status === "lost" ? run.projects.slice(run.done) : []),
      // A complete scan that left one out is the answer; a cut short one is not.
      ...(run.truncated ? run.missing : []),
    ]) {
      left.set(project.path, project);
    }
    state.unfinished = [...left.values()];
    state.run = null;
    resume(on);
  };

  const scanAgain = (on: Machine) => {
    const state = stateOf(on.id);
    state.run = null;
    state.unfinished = null;
    void host.track(scan(on));
  };

  /**
   * Show the chosen machine, scanning it only when there is nothing of it to show: a
   * scan puts the default ticks back, and a retry waits for the user.
   */
  const look = () => {
    const on = machine();
    if (!on || !on.online) return refresh();
    const state = stateOf(on.id);
    const shown = state.candidates !== null && state.scanError === null;
    if (state.scanning || state.run !== null || state.unfinished !== null || shown) {
      return refresh();
    }
    void host.track(scan(on));
  };

  /** Reads whose answers can arrive out of order: one older than the last taken is dropped. */
  const newest = <T>(read: () => Promise<T>, take: (value: T) => void) => {
    let asked = 0;
    let taken = 0;
    return () => {
      const at = ++asked;
      return host.track(
        read().then((value) => {
          if (at <= taken) return;
          taken = at;
          take(value);
        }),
      );
    };
  };

  const readMachines = newest(
    () => host.machines(),
    (next) => {
      machines = next;
      look();
    },
  );

  // Apart from the machines: an MC can be slow to describe the session.
  const readScopes = newest(
    () => client.getSessionScopes?.().catch(() => null) ?? Promise.resolve(null),
    (granted) => {
      scopes = granted ? effectiveScopes(granted) : null;
      // A scan that got in first ticked what this session may not import.
      for (const state of states.values()) {
        for (const candidate of state.candidates ?? []) {
          if (!importable(candidate)) state.selected.delete(candidate.path);
        }
      }
      refresh();
    },
  );

  const machineItem = (on: Machine): SectionItem => ({
    kind: "row",
    id: "machine",
    label: "Machine",
    value: `${on.label}${on.online ? "" : " (offline)"}${machines.length > 1 ? " · Enter for the next" : ""}`,
    ...(machines.length > 1
      ? {
          run: () => {
            const at = machines.findIndex((each) => each.id === on.id);
            machineId = machines[(at + 1) % machines.length]!.id;
            look();
          },
        }
      : {}),
  });

  const note = (text: string, tone?: "error" | "warning" | "success"): SectionItem => ({
    kind: "note",
    text,
    ...(tone ? { tone } : {}),
  });

  const row = (id: string, label: string, run?: () => void): SectionItem => ({
    kind: "row",
    id,
    label,
    ...(run ? { run } : {}),
  });

  const runItems = (on: Machine, run: Run): SectionItem[] => {
    const items: SectionItem[] = [];
    if (run.status === "running") {
      const of = `${run.done + 1} of ${run.projects.length}`;
      if (on.online) {
        items.push(
          note(`Importing ${of} from ${on.label}: ${run.title}…`),
          note("You can leave this page; the import goes on."),
        );
      } else {
        items.push(note(`Still waiting to hear about ${run.title}, ${of}.`));
      }
    } else if (run.status === "lost") {
      const cut = timedOut(run.failures.at(-1)!.reason)
        ? `${on.label} did not answer in time`
        : `The connection to ${on.label} dropped`;
      items.push(
        note(
          `${cut} while importing ${run.title}. HAL-C2 does not know whether that import finished; importing it again adds nothing twice.`,
          "warning",
        ),
      );
    }
    const words = runSummary(run);
    const short = run.failures.length > 0 || run.missing.length > 0;
    if (run.status === "done" && words.length === 0 && !short) {
      words.push("There were no sessions to import.");
    }
    items.push(
      ...words.map((text) => note(text, run.skipped > 0 || short ? "warning" : "success")),
    );
    if (run.status === "running") return items;
    if (run.skipped > 0) {
      items.push(note("One run reads at most 100 transcripts; importing again may reach more."));
    }
    // The failure that cut a lost run off is its last, and the warning above covers it.
    for (const failure of run.failures.slice(0, run.status === "lost" ? -1 : undefined)) {
      items.push(note(`${failure.title}: ${failure.reason}`, "error"));
    }
    for (const project of run.missing) {
      items.push(
        run.truncated
          ? note(`${project.title}: not found, and the scan stopped at its limit.`, "warning")
          : note(`${project.title}: not found on ${on.label}.`, "error"),
      );
    }
    items.push({ kind: "blank" });
    // An offline machine keeps the report, with nothing to run against it.
    const act = (id: string, label: string, run: () => void) =>
      row(id, label, on.online ? run : undefined);
    if (run.failures.length > 0 || (run.truncated && run.missing.length > 0)) {
      items.push(act("retry", "Try again", () => retry(on, run)));
    }
    items.push(act("rescan", "Scan again", () => scanAgain(on)));
    return items;
  };

  const listItems = (on: Machine, state: MachineState): SectionItem[] => {
    const candidates = state.candidates ?? [];
    const rescan = row("rescan", "Scan again", () => scanAgain(on));
    if (candidates.length === 0) {
      return [note(`No Claude Code, Codex or Pi projects found on ${on.label}.`), rescan];
    }
    const items: SectionItem[] = [];
    const count = state.selected.size;
    if (!mayImport()) {
      items.push(
        note(
          `Read only: importing needs a session that may change ${on.label}'s threads (orchestration:operate).`,
          "warning",
        ),
      );
    } else {
      if (!mayAddProjects() && candidates.some((each) => each.projectId === undefined)) {
        items.push(
          note(
            `Folders that are not projects yet cannot be imported: adding one needs terminal:operate on ${on.label}.`,
            "warning",
          ),
        );
      }
      items.push(
        row(
          "import",
          count === 0 ? "Select projects to import" : `Import ${plural(count, "project")}`,
          count === 0
            ? undefined
            : () =>
                start(
                  on,
                  candidates.filter((each) => state.selected.has(each.path)),
                ),
        ),
        row("all", "Select all", () => {
          for (const each of candidates) if (importable(each)) state.selected.add(each.path);
          refresh();
        }),
        row("none", "Select none", () => {
          state.selected.clear();
          refresh();
        }),
      );
    }
    items.push(rescan);
    if (state.truncated) {
      items.push(note("Scan limit reached. Some projects or conversations may be missing."));
    }
    items.push({
      kind: "heading",
      text: `Projects on ${on.label} · ${count} of ${candidates.length} selected`,
    });
    for (const candidate of candidates) {
      const agents = candidate.sources.map((source) => AGENTS[source] ?? source).join(", ");
      const can = mayImport() && importable(candidate);
      items.push({
        kind: "row",
        id: `project:${candidate.path}`,
        label: `${can ? (state.selected.has(candidate.path) ? "[x] " : "[ ] ") : ""}${candidate.title}`,
        value: `${plural(candidate.threadCount, "session")} · ${agents}${candidate.projectId === undefined ? "" : " · a project already"} · ${candidate.path}`,
        clip: true,
        ...(can
          ? {
              run: () => {
                if (!state.selected.delete(candidate.path)) state.selected.add(candidate.path);
                refresh();
              },
            }
          : {}),
      });
    }
    return items;
  };

  const page = (): SectionPage => {
    const on = machine();
    const title = "Import agent sessions";
    if (!on) return { title, items: [note("Reading the machines…")] };
    const items: SectionItem[] = [
      note("Bring the Claude Code, Codex and Pi conversations on a machine into HAL-C2."),
      machineItem(on),
      { kind: "blank" },
    ];
    const state = stateOf(on.id);
    if (!on.online) items.push(note(`${on.label} is offline.`, "warning"));
    if (state.run !== null) {
      items.push(...runItems(on, state.run));
    } else if (!on.online) {
      // Nothing else of it is worth showing until it is back.
    } else if (state.scanning) {
      items.push(note(`Looking for Claude Code, Codex and Pi projects on ${on.label}…`));
    } else if (state.scanError !== null) {
      items.push(note(`Could not check ${on.label}: ${state.scanError}`, "error"));
      if (state.unfinished === null) {
        items.push(row("retry", "Try again", () => scanAgain(on)));
      } else {
        items.push(
          note(`${plural(state.unfinished.length, "project is", "projects are")} still to import.`),
          row("retry", "Try again", () => resume(on)),
          row("rescan", "Scan again", () => scanAgain(on)),
        );
      }
    } else {
      items.push(...listItems(on, state));
    }
    return { title, items };
  };

  const commands = (): PaletteCommand[] => [
    {
      id: "section.agentImport",
      title: "Import agent sessions",
      keywords: "import agent sessions claude code codex conversations history projects settings",
      action: "section.open",
      payload: { id: "agentImport" },
    },
  ];

  let looked: Promise<unknown> = Promise.resolve();
  let asked = false;
  const here = () => machines.find((candidate) => candidate.local) ?? null;
  const recent: RecentImport = {
    follow: (next) => {
      changed = next;
    },
    look: () => {
      asked = true;
      machineId = null;
      const known = here();
      const run = known && stateOf(known.id).run;
      if (known && run && run.status !== "running") {
        scanAgain(known);
        looked = readScopes();
      } else looked = Promise.all([readScopes(), readMachines()]);
    },
    state: () => {
      const on = here();
      const state = on && stateOf(on.id);
      if (on && state?.run) {
        const { run } = state;
        if (run.status === "running") {
          return { text: `Importing ${run.done + 1} of ${run.projects.length}…`, tone: "dim" };
        }
        const { text, ok } = runInOneLine(run, on);
        return { text, tone: ok ? "success" : "error" };
      }
      if (state && state.scanError !== null) {
        return { text: `Could not look for them: ${state.scanError}`, tone: "error" };
      }
      if (!asked && !state?.candidates && state?.scanning !== true) return null;
      if (!mayImport()) return { text: "This session may not import threads", tone: "error" };
      if (!state?.candidates || state.scanning) return { text: "Looking for them…", tone: "dim" };
      const chosen = state.candidates.filter((each) => state.selected.has(each.path));
      if (chosen.length === 0) return { text: "None found that are recent", tone: "dim" };
      const sessions = chosen.reduce((sum, each) => sum + each.threadCount, 0);
      return {
        text: `${plural(chosen.length, "project")} · ${plural(sessions, "session")}`,
        tone: "dim",
      };
    },
    start: () => {
      const begin = async () => {
        await looked;
        const on = here();
        if (!on || stateOf(on.id).run !== null) return;
        const state = stateOf(on.id);
        await state.scanned;
        // Started from its own page while the scan ran.
        if (state.run !== null) return;
        const wanted = (state.candidates ?? []).filter((each) => state.selected.has(each.path));
        if (state.scanError !== null) {
          host.status(
            `Could not look for projects to import: ${state.scanError}. Open Import agent sessions to try again.`,
            "error",
          );
        } else if (!mayImport()) host.status("This session may not import threads.", "error");
        else if (wanted.length === 0) host.status("There were no recent projects to import.");
        else {
          host.status(`Importing ${plural(wanted.length, "project")}…`, "busy");
          await importAll(on, wanted);
        }
      };
      void host.track(begin());
    },
  };

  const section: SettingsSection = {
    id: "agentImport",
    commands,
    open: () => {
      void readScopes();
      void readMachines();
    },
    page,
    machinesChanged: () => void readMachines(),
  };
  return { section, recent };
}
