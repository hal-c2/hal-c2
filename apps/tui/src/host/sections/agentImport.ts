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

// Settings → Import agent sessions: the Claude Code and Codex projects a machine has
// (`agentSessions.scan`), the ones the user picks, and what importing them did
// (`agentSessions.import`), as the desktop's welcome wizard does it. What a machine's
// page holds outlives leaving it, so coming back never starts a second scan or import.

/** The desktop's default selection: recently used git repositories with real work in them. */
const RECENT_MS = 30 * 24 * 60 * 60 * 1000;
const MIN_THREADS = 3;

const AGENTS: Readonly<Record<string, string>> = { claudeAgent: "Claude Code", codex: "Codex" };

interface Failure {
  readonly path: string;
  readonly title: string;
  readonly reason: string;
}

interface Run {
  /** `lost`: the connection dropped mid-call, so how the rest went is not known. */
  status: "running" | "done" | "lost";
  /** The projects being imported, in the order they are. */
  readonly paths: ReadonlyArray<string>;
  done: number;
  title: string;
  /** Threads the import made, sessions that were threads already, and ones it could not read. */
  created: number;
  existing: number;
  skipped: number;
  readonly failures: Failure[];
}

interface MachineState {
  scanning: boolean;
  scanError: string | null;
  candidates: ReadonlyArray<AgentSessionProjectCandidate> | null;
  truncated: boolean;
  readonly selected: Set<string>;
  run: Run | null;
  /** What a retried run has left, kept until the scan it needs first gets through. */
  unfinished: ReadonlyArray<string> | null;
}

/** The connection went while a call was out: the MC may or may not have done it. */
export const connectionLost = (reason: string): boolean =>
  /^(Error: )?(disconnected|not connected)$|noconnection/.test(reason);

export function selectedByDefault(candidate: AgentSessionProjectCandidate, now: number): boolean {
  if (candidate.git === null || candidate.threadCount < MIN_THREADS) return false;
  const last = Date.parse(String(candidate.lastActiveAt ?? ""));
  return last <= now && now - last <= RECENT_MS;
}

/** How an import went, in the page's words. */
export function runSummary(run: {
  readonly created: number;
  readonly existing: number;
  readonly skipped: number;
}): string[] {
  const words: string[] = [];
  if (run.created > 0) words.push(`Imported ${plural(run.created, "new thread")}.`);
  if (run.existing > 0) {
    words.push(
      run.created === 0 && run.skipped === 0
        ? `Everything was already imported: ${plural(run.existing, "session")}.`
        : `${plural(run.existing, "session was", "sessions were")} already imported.`,
    );
  }
  if (run.skipped > 0) {
    words.push(`${plural(run.skipped, "session")} could not be imported.`);
  }
  return words;
}

export function agentImportSection(host: SectionHost): SettingsSection {
  const { client } = host;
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

  const scan = async (on: Machine): Promise<boolean> => {
    const state = stateOf(on.id);
    state.scanning = true;
    state.scanError = null;
    host.refresh();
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
      host.refresh();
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

  const importAll = async (on: Machine, paths: ReadonlyArray<string>) => {
    const state = stateOf(on.id);
    const candidates = (state.candidates ?? []).filter((each) => paths.includes(each.path));
    const run: Run = {
      status: "running",
      paths: candidates.map((each) => each.path),
      done: 0,
      title: "",
      created: 0,
      existing: 0,
      skipped: 0,
      failures: [],
    };
    state.run = run;
    for (const candidate of candidates) {
      run.title = candidate.title;
      host.refresh();
      try {
        const projectId = await projectFor(on, candidate);
        const result = await call<AgentSessionImportResult>(on, "agentSessions.import", {
          projectId,
          expectedWorkspaceRoot: candidate.path,
        });
        const created = result.createdCount ?? result.importedCount;
        run.created += created;
        run.existing += result.importedCount - created;
        run.skipped += result.skippedCount;
      } catch (cause) {
        const reason = errorText(cause);
        run.failures.push({ path: candidate.path, title: candidate.title, reason });
        if (connectionLost(reason)) {
          run.status = "lost";
          break;
        }
      }
      run.done += 1;
    }
    if (run.status === "running") run.status = "done";
    host.status(
      run.status === "done" && run.failures.length === 0
        ? runSummary(run).join(" ") || "There were no sessions to import."
        : `Importing from ${on.label} did not finish; open Import agent sessions.`,
      run.status === "done" && run.failures.length === 0 ? "success" : "error",
    );
    host.refresh();
  };

  const start = (on: Machine, paths: ReadonlyArray<string>) => {
    if (stateOf(on.id).run?.status === "running") return;
    void host.track(importAll(on, paths));
  };

  // What did not finish is scanned again first: a project made before the failure
  // shows with its id, and a session that landed is not imported twice.
  const resume = (on: Machine) => {
    const state = stateOf(on.id);
    void host.track(
      scan(on).then((read) => {
        const paths = state.unfinished;
        if (!read || !paths) return;
        state.unfinished = null;
        state.selected.clear();
        for (const path of paths) state.selected.add(path);
        return importAll(on, paths);
      }),
    );
  };

  const retry = (on: Machine, run: Run) => {
    const state = stateOf(on.id);
    const paths = new Set(run.failures.map((failure) => failure.path));
    if (run.status === "lost") {
      for (const path of run.paths.slice(run.done)) paths.add(path);
    }
    state.unfinished = [...paths];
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
    if (!on || !on.online) return host.refresh();
    const state = stateOf(on.id);
    const shown = state.candidates !== null && state.scanError === null;
    if (state.scanning || state.run !== null || state.unfinished !== null || shown) {
      return host.refresh();
    }
    void host.track(scan(on));
  };

  const load = () => {
    void host.track(
      Promise.all([
        host.machines(),
        client.getSessionScopes?.().catch(() => null) ?? Promise.resolve(null),
      ]).then(([next, granted]) => {
        machines = next;
        scopes = granted ? effectiveScopes(granted) : null;
        look();
      }),
    );
  };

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
      items.push(
        note(`Importing ${run.done + 1} of ${run.paths.length} from ${on.label}: ${run.title}…`),
        note("You can leave this page; the import goes on."),
      );
    } else if (run.status === "lost") {
      items.push(
        note(
          `The connection to ${on.label} dropped while importing ${run.title}. HAL-C2 does not know whether that import finished; importing it again adds nothing twice.`,
          "warning",
        ),
      );
    }
    const words = runSummary(run);
    if (run.status === "done" && words.length === 0 && run.failures.length === 0) {
      words.push("There were no sessions to import.");
    }
    items.push(
      ...words.map((text) =>
        note(text, run.skipped > 0 || run.failures.length > 0 ? "warning" : "success"),
      ),
    );
    if (run.status === "running") return items;
    if (run.skipped > 0) {
      items.push(note("One run reads at most 100 transcripts; importing again may reach more."));
    }
    // The failure that cut a lost run off is its last, and the warning above covers it.
    for (const failure of run.failures.slice(0, run.status === "lost" ? -1 : undefined)) {
      items.push(note(`${failure.title}: ${failure.reason}`, "error"));
    }
    items.push({ kind: "blank" });
    if (run.failures.length > 0) items.push(row("retry", "Try again", () => retry(on, run)));
    items.push(row("rescan", "Scan again", () => scanAgain(on)));
    return items;
  };

  const listItems = (on: Machine, state: MachineState): SectionItem[] => {
    const candidates = state.candidates ?? [];
    const rescan = row("rescan", "Scan again", () => scanAgain(on));
    if (candidates.length === 0) {
      return [note(`No Claude Code or Codex projects found on ${on.label}.`), rescan];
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
          count === 0 ? undefined : () => start(on, [...state.selected]),
        ),
        row("all", "Select all", () => {
          for (const each of candidates) if (importable(each)) state.selected.add(each.path);
          host.refresh();
        }),
        row("none", "Select none", () => {
          state.selected.clear();
          host.refresh();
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
                host.refresh();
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
      note("Bring the Claude Code and Codex conversations on a machine into HAL-C2."),
      machineItem(on),
      { kind: "blank" },
    ];
    const state = stateOf(on.id);
    if (!on.online) {
      items.push(note(`${on.label} is offline.`, "warning"));
    } else if (state.run !== null) {
      items.push(...runItems(on, state.run));
    } else if (state.scanning) {
      items.push(note(`Looking for Claude Code and Codex projects on ${on.label}…`));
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

  return {
    id: "agentImport",
    commands,
    open: load,
    page,
    machinesChanged: () => {
      void host.track(
        host.machines().then((next) => {
          machines = next;
          look();
        }),
      );
    },
  };
}
