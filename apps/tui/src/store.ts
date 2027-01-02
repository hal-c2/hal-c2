import {
  DEFAULT_SNOOZE_OPTIONS,
  type GitActionFailureCta,
  type GitRunStackedActionResult,
  type GitStackedAction,
  type OrchestrationThread,
  type SidebarProjectSortOrder,
  type SnoozeOption,
  type VcsStatusResult,
} from "@hal-c2/contracts";

import { machineOfProject } from "./clusterClient.ts";
import type { OrchestrationShellSnapshot, TuiClient, TuiThreadPage } from "./connection.ts";
import { oneLine, plainLines } from "./format.ts";
import { mayShow, NOT_SHOWN, wholeShell } from "./host/hiddenThreads.ts";
import { organizeProjects } from "./host/projectCheckouts.ts";
import { GitActionFailure, gitActionNeedsCommitMessage } from "./gitActions.logic.ts";
import {
  buildRows,
  inScope,
  SIDEBAR_SETTLED_INITIAL_COUNT,
  SIDEBAR_SETTLED_PAGE,
  SIDEBAR_SETTLED_SECTION_ID,
  SIDEBAR_SNOOZED_SECTION_ID,
  SIDEBAR_WORKING_SECTION_ID,
  type Row,
  type SidebarSection,
  type Selection,
  selectionEquals,
  settledLeftOut,
  settledToRead,
} from "./sidebar.logic.ts";
import { memoryProjectFolders, type ProjectFoldersStore } from "./host/projectFoldersSetting.ts";
import { memoryProjectFilter, type ProjectFilterStore } from "./host/projectFilterSetting.ts";
import { sigil } from "./linkNames.ts";
import {
  asRead,
  continueWorkingSince,
  isOwnThread,
  isSideChat,
  listedAs,
} from "./orchestrationV2Adapter.ts";

// The TUI's source of truth lives in this external store, read by the QML shell
// host, at a scale that fits a single-environment terminal client.

/**
 * Tone of a status-line message — drives its glyph + colour, like the web toasts.
 * "warning" is the client declining the user's last input or action before trying
 * it ("Enter a whole number of days", "Open a thread to edit its files."): it reads
 * like an error but is not pinned (host/statusLog.ts), so it does not outlive the
 * correction. "error" is for something that was attempted and failed, or a system
 * state the user cannot fix by typing something else (offline, not connected).
 */
export type StatusKind = "info" | "success" | "warning" | "error" | "busy";

/** Where a git action runs. `key` tells one path on two machines apart. */
interface Checkout {
  readonly key: string;
  readonly cwd: string;
  readonly projectId: OrchestrationThread["projectId"];
}

/** A message a search found: whose it is, when it was written, and the words searched for. */
export interface SaidPlace {
  readonly role: string;
  readonly createdAt: string;
  readonly query: string;
}

export interface StoreState {
  readonly shell: OrchestrationShellSnapshot | null;
  readonly expanded: ReadonlySet<string>;
  /** How many settled threads the shelf lists; "show more" lists another page. */
  readonly settledShown: number;
  /** Whether Settled lists threads a plugin started (`sidebarShowSettledPluginThreads`). */
  readonly showSettledPluginThreads: boolean;
  /** The snooze choices the user keeps (`snoozeOptions`), read when a snooze menu opens. */
  readonly snoozeOptions: ReadonlyArray<SnoozeOption>;
  /** Whether busy threads fold into the Working section (a per-device setting, not synced to the MC; on by default). */
  readonly workingShelf: boolean;
  /** Whether active threads list in a folder per project (per device, off by default). */
  readonly projectFolders: boolean;
  /** How those folders are ordered. */
  readonly projectOrder: SidebarProjectSortOrder;
  /** The projects whose folders are closed, kept while `projectFolders` is off. */
  readonly closedFolders: ReadonlySet<string>;
  /** The folder the list's keys rest on, by its row's id; the open thread stays open. */
  readonly focusedFolder: string | null;
  readonly selection: Selection | null;
  /** A list update made this selection, the row before having left the list; not the user. */
  readonly movedByList: boolean;
  readonly detail: OrchestrationThread | null;
  /** Pagination state for the selected thread's bounded server snapshot. */
  readonly threadPage: TuiThreadPage | null;
  readonly status: string;
  readonly statusKind: StatusKind;
  /** Sidebar filter text; empty = unfiltered. */
  readonly filter: string;
  /** The threads with the words of the filter `query` in a message, each with what it says there. */
  readonly messageMatches: {
    readonly query: string;
    readonly said: ReadonlyMap<string, string>;
    /** Which message of the thread it is, where the MC says. */
    readonly places: ReadonlyMap<string, SaidPlace>;
  };
  /** The projects the thread list is filtered to; none shows every project. */
  readonly projectScopeIds: ReadonlyArray<string>;
  /** Live git status for the selected thread's worktree, or null. */
  readonly vcsStatus: VcsStatusResult | null;
  /** True while a git stacked action is running in the open checkout. */
  readonly gitBusy: boolean;
  /**
   * What the last git action reported as it ran: its phases, hooks and their
   * output, and the error it failed with. Kept until the next run or `dismissGitLog`.
   */
  readonly gitLog: ReadonlyArray<GitLogLine>;
  /**
   * The running git action's stage as the server names it, the phase it is in,
   * and how long the action has run. The time moves when the server reports
   * something, never on a timer. Null with no action running.
   */
  readonly gitProgress: GitProgress | null;
  /** What the MC offers to fix the last action's failure; kept with `gitLog`. */
  readonly gitRemedy: GitActionFailureCta | null;
}

type GitRun = Pick<StoreState, "gitBusy" | "gitLog" | "gitProgress" | "gitRemedy">;
type Said = Pick<StoreState, "status" | "statusKind">;
const NO_GIT_RUN: GitRun = { gitBusy: false, gitLog: [], gitProgress: null, gitRemedy: null };

/** How long a git action has run, in whole seconds ("7s", "1m 05s"). */
export function gitElapsed(elapsedMs: number): string {
  const seconds = Math.max(0, Math.floor(elapsedMs / 1000));
  return seconds < 60
    ? `${seconds}s`
    : `${Math.floor(seconds / 60)}m ${String(seconds % 60).padStart(2, "0")}s`;
}

/**
 * What a finished git action leaves to read under its phases: the subject the MC's writer
 * gave the commit (one the user typed is not said back), and the pull request the MC opened
 * or found: which branch it targets and what it is called, then its link, which the desktop
 * offers as "View PR". The MC knows no link when its lookup failed after the pull request
 * opened; the branch it is for is named instead.
 */
export function outcomeLines(
  result: GitRunStackedActionResult | null,
  generated: boolean,
): string[] {
  if (!result) return [];
  const { commit, pr, toast } = result;
  const lines = generated && commit.subject ? [`Message: ${commit.subject}`] : [];
  if (toast.cta.kind === "open_pr") {
    const number = pr.number ? ` ${sigil(pr.url ?? toast.cta.url)}${pr.number}` : "";
    if (pr.title && pr.baseBranch) lines.push(`PR${number} → ${pr.baseBranch}: ${pr.title}`);
    lines.push(toast.cta.url);
  } else if (pr.status === "created" && pr.headBranch) {
    lines.push(`PR opened for ${pr.headBranch}; its link could not be looked up.`);
  }
  return lines;
}

export interface GitProgress {
  readonly stage: string;
  readonly phase: string | null;
  readonly startedAtMs: number;
  readonly elapsedMs: number;
}

export interface GitLogLine {
  readonly kind: "phase" | "hook" | "output" | "error";
  readonly text: string;
}

export interface Store {
  readonly getState: () => StoreState;
  readonly subscribe: (listener: () => void) => () => void;
  readonly start: () => void;
  readonly stop: () => void;
  readonly moveSelection: (delta: number) => void;
  /** Move selection to the next/prev THREAD row, skipping project headers. */
  readonly moveThreadSelection: (delta: 1 | -1) => void;
  /** Select the Nth (1-based) visible thread, like the web's thread-jump 1–9. */
  readonly selectThreadByIndex: (index: number) => void;
  readonly select: (selection: Selection) => void;
  /** Open a thread the MC just made, which the list may not hold yet. */
  readonly openMade: (threadId: string) => void;
  /** Leave the open thread, which its MC does not have: for `back`, or the list's first without it. */
  readonly leaveMissing: (back: Selection | null) => void;
  readonly loadMore: (id: string) => void;
  readonly toggleSection: (section: Exclude<SidebarSection, "active" | "messages">) => void;
  /** Set whether busy threads fold into the Working section (per device, not synced to the MC). */
  readonly setWorkingShelf: (on: boolean) => void;
  /** Set whether active threads list in a folder per project, and keep that on this device. */
  readonly setProjectFolders: (on: boolean) => void;
  readonly setProjectOrder: (order: SidebarProjectSortOrder) => void;
  /** Close an open project folder or open a closed one, by its row's id, and keep that. */
  readonly toggleFolder: (id: string) => void;
  /** Move the list's keys a row on or back, over the threads and the project folders. */
  readonly moveListFocus: (delta: 1 | -1) => void;
  /**
   * Go out of a folder's threads to the folder, and close an open one ("out"); open a closed
   * folder, and go to its first thread ("in"). False where the list has no folder to do it with.
   */
  readonly foldList: (way: "in" | "out") => boolean;
  /** The list lost the keys: no folder has them. */
  readonly leaveList: () => void;
  /** Filter the list to these projects (none: every project), and keep that on this device. */
  readonly setProjectScope: (projectIds: ReadonlyArray<string>) => void;
  /** The user follows a thread or project that a filter without its project would hide. */
  readonly followProject: (projectId: string) => void;
  readonly setStatus: (status: string, kind?: StatusKind) => void;
  readonly setFilter: (filter: string) => void;
  /** Follow the MC's `sidebarShowSettledPluginThreads`. */
  readonly setShowSettledPluginThreads: (show: boolean) => void;
  /** Follow the MC's `snoozeOptions` (the defaults when it holds none). */
  readonly setSnoozeOptions: (options: ReadonlyArray<SnoozeOption>) => void;
  /** Run a git stacked action on the selected thread's worktree (commitMessage for commit-bearing actions). */
  readonly runGitAction: (
    action: GitStackedAction,
    commitMessage?: string,
    options?: {
      /** Leave the commit message to the server's writer model. */
      readonly generateMessage?: boolean;
      /** Move the work onto a new branch first. */
      readonly featureBranch?: boolean;
      /** Commit only these paths, as the status lists them; absent commits every change. */
      readonly filePaths?: ReadonlyArray<string>;
      /** The action failed with nothing committed (a hook said no, say). */
      readonly onNotCommitted?: () => void;
    },
  ) => void;
  /** Pull the selected thread's worktree from upstream. */
  readonly pullGit: () => void;
  /** Clear the last git action's log (its error with it). */
  readonly dismissGitLog: () => void;
}

export interface StoreOptions {
  /** Clock for snooze partitioning; tests pin it. */
  readonly now?: () => string;
  /** Where this device keeps the project filter (default: this run only). */
  readonly projectFilter?: ProjectFilterStore;
  /** Where this device keeps the project folders (default: off, and this run only). */
  readonly projectFolders?: ProjectFoldersStore;
}

/** The lengths of a query the MC takes (`OrchestrationSearchThreadsInput`). */
const MESSAGE_QUERY = { min: 2, max: 200 };
const NO_MATCHES: StoreState["messageMatches"] = { query: "", said: new Map(), places: new Map() };

/** What the messages the filter finds say, by thread: none while they are another filter's. */
export const saidFor = ({
  filter,
  messageMatches: { query, said },
}: Pick<StoreState, "filter" | "messageMatches">): ReadonlyMap<string, string> =>
  query === filter.trim() ? said : NO_MATCHES.said;

/** The project the list is filtered to, when it is exactly one. */
export const soleProjectScope = (state: Pick<StoreState, "projectScopeIds">): string | null =>
  state.projectScopeIds.length === 1 ? state.projectScopeIds[0]! : null;

/**
 * What the status row says after a shell snapshot, until something else is said: the user's own
 * projects and threads, of the projects the list is filtered to (none: every project).
 */
export const shellSummary = (
  shell: OrchestrationShellSnapshot,
  projectScopeIds: ReadonlyArray<string>,
): string => {
  const projects = shell.projects.filter((project) => inScope(projectScopeIds, project.id));
  const threads = shell.threads.filter(
    (thread) => isOwnThread(thread) && inScope(projectScopeIds, thread.projectId),
  );
  const count = threads.length + settledLeftOut(shell, (id) => inScope(projectScopeIds, id));
  return `${projects.length} project(s) · ${count} thread(s)`;
};

export function createStore(client: TuiClient, options: StoreOptions = {}): Store {
  const now = options.now ?? (() => new Date().toISOString());
  const projectFilter = options.projectFilter ?? memoryProjectFilter();
  // As the user chose it: a project the MC does not list (yet) filters nothing.
  let chosenScope = projectFilter.load();
  const foldersKept = options.projectFolders ?? memoryProjectFolders();
  const folders = foldersKept.load();
  let state: StoreState = {
    shell: null,
    expanded: new Set<string>([SIDEBAR_SETTLED_SECTION_ID]),
    settledShown: SIDEBAR_SETTLED_INITIAL_COUNT,
    showSettledPluginThreads: false,
    snoozeOptions: DEFAULT_SNOOZE_OPTIONS,
    workingShelf: true,
    projectFolders: folders.on,
    projectOrder: folders.order,
    closedFolders: new Set(folders.closed),
    focusedFolder: null,
    selection: null,
    movedByList: false,
    detail: null,
    threadPage: null,
    status: "Connecting…",
    statusKind: "busy",
    filter: "",
    messageMatches: NO_MATCHES,
    projectScopeIds: [],
    vcsStatus: null,
    ...NO_GIT_RUN,
  };
  const listeners = new Set<() => void>();
  let unsubShell: (() => void) | null = null;
  let unsubThread: (() => void) | null = null;
  let unsubVcs: (() => void) | null = null;
  // The checkout (by key) currently subscribed for git status, so we only resubscribe on change.
  let vcsKey: string | null = null;

  const selectedThreadId = () => (state.selection?.kind === "thread" ? state.selection.id : null);
  /** The selection as the list has it: a side chat is its thread's row. */
  const listedSelection = (): Selection | null =>
    state.selection?.kind === "thread"
      ? { kind: "thread", id: listedAs(state.shell?.threads, state.selection.id) }
      : state.selection;
  const listedThreadId = () => {
    const listed = listedSelection();
    return listed?.kind === "thread" ? listed.id : null;
  };
  const rowsNow = (filter = state.filter, selectedId = listedThreadId()) =>
    buildRows(
      state.shell,
      state.expanded,
      state.settledShown,
      selectedId,
      filter,
      state.projectScopeIds,
      now(),
      state.showSettledPluginThreads,
      undefined,
      state.workingShelf,
      state.projectFolders ? state.closedFolders : null,
      state.projectOrder,
      saidFor({ ...state, filter }),
    );

  const emit = () => {
    for (const listener of listeners) listener();
  };
  const set = (patch: Partial<StoreState>) => {
    // Every status passes here, and many carry an MC's or a provider's words.
    const safe =
      patch.status === undefined ? patch : { ...patch, status: plainLines(patch.status) };
    state = { ...state, ...safe };
    emit();
  };

  /**
   * The chosen projects this shell lists: a deleted one drops out, and one on a
   * machine that joins later comes back in. Kept as it is while nothing changed.
   */
  const listedScope = (shell: OrchestrationShellSnapshot): ReadonlyArray<string> => {
    const listed = chosenScope.filter((id) => shell.projects.some((project) => project.id === id));
    return listed.join("\n") === state.projectScopeIds.join("\n") ? state.projectScopeIds : listed;
  };

  /** The checkout git works on: the open thread's worktree, else its project's root. */
  const currentCheckout = (): Checkout | null => {
    const detail = state.detail;
    if (!detail) return null;
    const project = state.shell?.projects.find((p) => p.id === detail.projectId);
    const cwd = detail.worktreePath || project?.workspaceRoot;
    if (!cwd) return null;
    const { projectId } = detail;
    return { key: `${machineOfProject(projectId)}\n${cwd}`, cwd, projectId };
  };

  /**
   * What each checkout's last git action reported, by the checkout's key: an action belongs
   * to the checkout it was started in, and runs on there when the user opens another thread.
   */
  const gitRuns = new Map<string, GitRun>();
  /** What an action said while another checkout was open, for the status line on return. */
  const gitUnheard = new Map<string, Said>();
  /** Note what a checkout's action reports; it is shown only while that checkout is open. */
  const setGit = ({ key }: Checkout, patch: Partial<GitRun>, said?: Said) => {
    const run = { ...(gitRuns.get(key) ?? NO_GIT_RUN), ...patch };
    gitRuns.set(key, run);
    if (currentCheckout()?.key === key) set({ ...run, ...said });
    else if (said) gitUnheard.set(key, said);
  };

  /** (Re)subscribe the git-status stream when the selected checkout changes. */
  const syncVcs = () => {
    const checkout = currentCheckout();
    const key = checkout?.key ?? null;
    if (key === vcsKey) return;
    // A running action's words are the checkout's that is left, not the next one's.
    const left = state.gitBusy && state.statusKind === "busy";
    if (left && vcsKey) gitUnheard.set(vcsKey, { status: state.status, statusKind: "busy" });
    vcsKey = key;
    unsubVcs?.();
    unsubVcs = null;
    const said = key ? gitUnheard.get(key) : undefined;
    if (key) gitUnheard.delete(key);
    set({
      vcsStatus: null,
      ...((key && gitRuns.get(key)) || NO_GIT_RUN),
      ...(said ?? (left ? { status: "", statusKind: "info" } : {})),
    });
    if (!checkout) return;
    unsubVcs = client.subscribeVcsStatus(
      checkout.cwd,
      (status) => set({ vcsStatus: status }),
      checkout.projectId,
    );
  };

  /** `shell` with the open side chat's row as its thread reads: its MC sends no row for one. */
  const withRead = (
    shell: OrchestrationShellSnapshot | null,
    thread: OrchestrationThread | null,
  ) => {
    const at = shell?.threads.findIndex(({ id }) => id === thread?.id) ?? -1;
    const row = shell?.threads[at];
    if (!shell || !thread || !row || !isSideChat(row)) return shell;
    const read = asRead(row, thread);
    return read === row ? shell : { ...shell, threads: shell.threads.with(at, read) };
  };

  const subscribeDetail = (threadId: string | null) => {
    unsubThread?.();
    unsubThread = null;
    if (!threadId) return;
    unsubThread = client.subscribeThread(threadId as never, (thread, page) => {
      if (state.selection?.kind === "thread" && state.selection.id === thread.id) {
        const shell = withRead(state.shell, thread);
        set({ ...(shell === state.shell ? {} : { shell }), detail: thread, threadPage: page });
        syncVcs();
      }
    });
  };

  /** The rows the selection can rest on; a folder only ever has the list's keys. */
  const selectable = (rows: Row[]) => rows.filter((row) => row.kind !== "folder");
  const selectionFromRow = (row: ReturnType<typeof selectable>[number]): Selection => ({
    kind: row.kind,
    id: row.id,
  });

  const applySelection = (selection: Selection | null, movedByList = false) => {
    const threadId = selection?.kind === "thread" ? selection.id : null;
    subscribeDetail(threadId);
    // Seed from the warm cache so re-selecting a thread paints instantly; the
    // live value streams in immediately after (no refetch, no blank).
    const cached = threadId ? client.peekThread(threadId as never) : null;
    set({ selection, movedByList, focusedFolder: null, detail: cached, threadPage: null });
    syncVcs();
  };

  // A thread just made stays open until the list has had it once: until then its
  // absence says nothing, least of all that it was deleted.
  let unlisted: string | null = null;

  /** `leftFrom` is the project of an open thread the list just lost, whose others come first. */
  const ensureValidSelection = (
    listed: Row[],
    movedByList = false,
    leftFrom: string | null = null,
  ) => {
    const rows = selectable(listed);
    if (unlisted !== null) {
      // One the user hides has come too, and is not kept open.
      if (wholeShell(state.shell)?.threads.some(({ id }) => id === unlisted)) unlisted = null;
      else if (state.selection?.kind === "thread" && state.selection.id === unlisted) return;
      else unlisted = null;
    }
    // Archiving the open thread keeps it open (unlisted) so it can be unarchived.
    if (
      state.selection?.kind === "thread" &&
      state.shell?.threads.some(
        (thread) => thread.id === listedThreadId() && thread.archivedAt != null,
      )
    ) {
      return;
    }
    if (rows.length === 0) {
      const hasThreadInScope = (state.shell?.threads ?? []).some(
        (thread) => thread.archivedAt == null && inScope(state.projectScopeIds, thread.projectId),
      );
      const fallbackProject =
        state.filter.length === 0 && !hasThreadInScope
          ? (state.shell?.projects.find((project) => project.id === state.projectScopeIds[0]) ??
            organizeProjects(state.shell?.projects ?? []).pickable[0])
          : null;
      applySelection(
        fallbackProject ? { kind: "project", id: fallbackProject.id as string } : null,
        movedByList,
      );
      return;
    }
    const listing = listedSelection();
    if (listing && rows.some((row) => selectionEquals(listing, row))) {
      return;
    }
    const threads = rows.filter((row) => row.kind === "thread");
    const fallback =
      threads.find((row) => row.thread.projectId === leftFrom) ?? threads[0] ?? rows[0];
    applySelection(fallback ? selectionFromRow(fallback) : null, movedByList);
  };

  const setProjectScope = (projectIds: ReadonlyArray<string>) => {
    chosenScope = projectIds;
    projectFilter.save(projectIds);
    const { shell, status, projectScopeIds } = state;
    // The summary follows the filter; anything else said since stays.
    const summarized = shell !== null && status === shellSummary(shell, projectScopeIds);
    state = {
      ...state,
      projectScopeIds: projectIds,
      status: summarized ? shellSummary(shell, projectIds) : status,
    };
    ensureValidSelection(rowsNow());
    emit();
  };

  const saveFolders = () =>
    foldersKept.save({
      on: state.projectFolders,
      order: state.projectOrder,
      closed: [...state.closedFolders],
    });
  const folderRow = (id: string | null) =>
    rowsNow().find(
      (row): row is Extract<Row, { kind: "folder" }> => row.kind === "folder" && row.id === id,
    );
  const toggleFolder = (id: string) => {
    const row = folderRow(id);
    // A search opens every folder; what the user closed holds again after it.
    if (!row || state.filter.trim() !== "") return;
    const closedFolders = new Set(state.closedFolders);
    for (const project of row.projectIds) {
      if (row.expanded) closedFolders.add(project);
      else closedFolders.delete(project);
    }
    state = { ...state, closedFolders };
    saveFolders();
    ensureValidSelection(rowsNow());
    emit();
  };
  const moveThreadSelection = (delta: 1 | -1) => {
    const threads = rowsNow().filter((row) => row.kind === "thread");
    if (threads.length === 0) return;
    const currentId = listedThreadId();
    let index = threads.findIndex((row) => row.id === currentId);
    // Not on a thread yet: step into the first (next) or last (prev) one.
    if (index < 0) index = delta > 0 ? -1 : threads.length;
    const nextIndex = Math.min(threads.length - 1, Math.max(0, index + delta));
    const next = threads[nextIndex];
    if (next) applySelection(selectionFromRow(next));
  };

  /** Reads settled threads the shell left out into it; the list has them once this ends. */
  const readSettled = (ask: Parameters<TuiClient["readSettledThreads"]>[0]) =>
    client.readSettledThreads(ask).catch((error: unknown) => {
      const why = error instanceof Error ? error.message : String(error);
      set({ status: `Older settled threads could not be read: ${why}`, statusKind: "error" });
    });
  let searching = false;
  /** Finds what the filter names among them: one search at a time, the last word typed wins. */
  const searchSettled = async () => {
    const query = state.filter.trim();
    if (searching || query === "" || !state.shell?.settledLeftOut?.length) return;
    searching = true;
    await readSettled({ query });
    searching = false;
    if (state.filter.trim() !== query) await searchSettled();
  };

  let searchingMessages = false;
  /** Finds the threads with the filter's words in a message: like `searchSettled`, one at a time. */
  const searchMessages = async () => {
    const query = state.filter.trim();
    if (searchingMessages || state.messageMatches.query === query) return;
    if (query.length < MESSAGE_QUERY.min || query.length > MESSAGE_QUERY.max) {
      if (state.messageMatches !== NO_MATCHES) set({ messageMatches: NO_MATCHES });
      return;
    }
    searchingMessages = true;
    const answer = await client
      .searchMessages(query)
      .catch((error: unknown) => (error instanceof Error ? error.message : String(error)));
    searchingMessages = false;
    if (state.filter.trim() !== query) return searchMessages();
    if (typeof answer === "string") {
      set({ status: `Messages could not be searched: ${answer}`, statusKind: "warning" });
      return;
    }
    const { matches, unasked } = answer;
    const said = new Map(
      matches.map(({ threadId, snippet }) => [threadId, oneLine(plainLines(snippet))]),
    );
    const places = new Map(
      matches.flatMap(({ threadId, source, messageCreatedAt: at }) =>
        source && at ? [[threadId, { role: source, createdAt: at, query }] as const] : [],
      ),
    );
    state = { ...state, messageMatches: { query, said, places } };
    ensureValidSelection(rowsNow(), true);
    if (unasked.length > 0) {
      const status = `The messages on ${unasked.join(", ")} could not be searched.`;
      set({ status, statusKind: "warning" });
    } else emit();
    const listed = new Set<string>(state.shell?.threads.map(({ id }) => id));
    const threadIds = [...said.keys()].filter((id) => !listed.has(id));
    if (threadIds.length > 0 && state.shell?.settledLeftOut?.length)
      await readSettled({ threadIds });
  };

  return {
    getState: () => state,
    subscribe: (listener) => {
      listeners.add(listener);
      return () => listeners.delete(listener);
    },
    start: () => {
      unsubShell = client.subscribeShell((shell) => {
        const open = state.shell?.threads.find((thread) => thread.id === selectedThreadId());
        // A side chat that is gone leaves the user in its thread.
        const has = (threadId: string | null) => shell.threads.some(({ id }) => id === threadId);
        if (open && isSideChat(open) && !has(open.id) && has(open.lineage.parentThreadId))
          applySelection({ kind: "thread", id: open.lineage.parentThreadId! });
        // Tags are hidden from now on: a thread on screen that no list has may be one of them.
        if (shell.whole && !state.shell?.whole) unlisted = null;
        const nextShell = withRead(continueWorkingSince(state.shell, shell), state.detail)!;
        const projectScopeIds = listedScope(nextShell);
        state = {
          ...state,
          shell: nextShell,
          projectScopeIds,
          status: shellSummary(nextShell, projectScopeIds),
          statusKind: "info",
        };
        ensureValidSelection(rowsNow(), true, open?.projectId ?? null);
        emit();
      });
    },
    stop: () => {
      unsubShell?.();
      unsubThread?.();
      unsubVcs?.();
    },
    moveSelection: (delta) => {
      const rows = selectable(rowsNow());
      if (rows.length === 0) return;
      const listing = listedSelection();
      let index = rows.findIndex((row) => selectionEquals(listing, row));
      if (index < 0) index = 0;
      const nextIndex = Math.min(rows.length - 1, Math.max(0, index + delta));
      const next = rows[nextIndex];
      if (next) applySelection(selectionFromRow(next));
    },
    moveThreadSelection,
    moveListFocus: (delta) => {
      if (!state.projectFolders) return moveThreadSelection(delta);
      const rows = rowsNow().filter((row) => row.kind === "thread" || row.kind === "folder");
      const focused = rows.findIndex(
        (row) => row.kind === "folder" && row.id === state.focusedFolder,
      );
      const at =
        focused >= 0 ? focused : rows.findIndex((row) => selectionEquals(listedSelection(), row));
      const next = rows[at < 0 ? (delta > 0 ? 0 : rows.length - 1) : at + delta];
      if (next?.kind === "folder") set({ focusedFolder: next.id });
      else if (next?.kind === "thread") applySelection(selectionFromRow(next));
    },
    foldList: (way) => {
      if (!state.projectFolders) return false;
      const folder = folderRow(state.focusedFolder);
      const rows = rowsNow();
      if (!folder) {
        const open = rows.find((row) => selectionEquals(listedSelection(), row));
        const inside = open?.kind === "thread" ? open.folder : undefined;
        if (way === "in" || inside === undefined) return false;
        set({ focusedFolder: inside });
        return true;
      }
      if (folder.expanded !== (way === "in")) {
        toggleFolder(folder.id);
        return true;
      }
      const first = rows.find((row) => row.kind === "thread" && row.folder === folder.id);
      if (way === "out" || first?.kind !== "thread") return false;
      applySelection(selectionFromRow(first));
      return true;
    },
    leaveList: () => {
      if (state.focusedFolder !== null) set({ focusedFolder: null });
    },
    selectThreadByIndex: (index) => {
      const target = rowsNow().filter((row) => row.kind === "thread")[index - 1];
      if (target) applySelection(selectionFromRow(target));
    },
    select: (selection) => {
      if (selection?.kind === "thread" && !mayShow(state.shell, selection.id))
        return set({ status: NOT_SHOWN, statusKind: "warning" });
      // A thread opened from outside the list (a worker from the agents panel, a
      // page's link) clears a filter that hides it; the next update would
      // otherwise move the selection to a listed row.
      if (selection?.kind === "thread" && state.filter !== "") {
        const listed = (filter: string) =>
          rowsNow(filter, selection.id).some((row) => selectionEquals(selection, row));
        if (!listed(state.filter) && listed("")) state = { ...state, filter: "" };
      }
      if (
        selection?.kind === "thread" &&
        state.shell?.settledLeftOut?.length &&
        !state.shell.threads.some((thread) => thread.id === selection.id)
      ) {
        unlisted = selection.id;
        void readSettled({ threadIds: [selection.id] });
      }
      applySelection(selection);
    },
    openMade: (threadId) => {
      unlisted = threadId;
      applySelection({ kind: "thread", id: threadId });
    },
    leaveMissing: (back) => {
      unlisted = null;
      applySelection(back);
      ensureValidSelection(rowsNow());
    },
    loadMore: (id) => {
      if (id !== SIDEBAR_SETTLED_SECTION_ID) return;
      set({ settledShown: state.settledShown + SIDEBAR_SETTLED_PAGE });
      if (!state.shell) return;
      const { projectScopeIds, showSettledPluginThreads, filter } = state;
      const toRead = settledToRead(state.shell, projectScopeIds, showSettledPluginThreads, filter);
      for (const [plugin, left] of Map.groupBy(toRead, (entry) => entry.plugin)) {
        const projectIds = left.map(({ projectId }) => projectId);
        void readSettled({ projectIds, plugin, limit: SIDEBAR_SETTLED_PAGE });
      }
    },
    toggleSection: (section) => {
      const id =
        section === "working"
          ? SIDEBAR_WORKING_SECTION_ID
          : section === "snoozed"
            ? SIDEBAR_SNOOZED_SECTION_ID
            : SIDEBAR_SETTLED_SECTION_ID;
      const expanded = new Set(state.expanded);
      if (expanded.has(id)) expanded.delete(id);
      else expanded.add(id);
      state = { ...state, expanded };
      ensureValidSelection(rowsNow());
      emit();
    },
    setProjectScope,
    followProject: (projectId) => {
      const scope = state.projectScopeIds;
      if (inScope(scope, projectId)) return;
      setProjectScope(scope.length === 1 ? [projectId] : [...scope, projectId]);
    },
    setStatus: (status, kind = "info") => set({ status, statusKind: kind }),
    setFilter: (filter) => {
      state = { ...state, filter };
      ensureValidSelection(rowsNow());
      emit();
      void searchSettled();
      void searchMessages();
    },
    setWorkingShelf: (workingShelf) => {
      if (workingShelf === state.workingShelf) return;
      state = { ...state, workingShelf };
      ensureValidSelection(rowsNow());
      emit();
    },
    setProjectFolders: (projectFolders) => {
      if (projectFolders === state.projectFolders) return;
      state = { ...state, projectFolders, focusedFolder: null };
      saveFolders();
      ensureValidSelection(rowsNow());
      emit();
    },
    setProjectOrder: (projectOrder) => {
      state = { ...state, projectOrder };
      saveFolders();
      emit();
    },
    toggleFolder,
    setShowSettledPluginThreads: (showSettledPluginThreads) => {
      if (showSettledPluginThreads === state.showSettledPluginThreads) return;
      state = { ...state, showSettledPluginThreads };
      ensureValidSelection(rowsNow());
      emit();
    },
    // Nothing on screen shows them until a snooze menu opens, so no emit.
    setSnoozeOptions: (snoozeOptions) => {
      state = { ...state, snoozeOptions };
    },
    runGitAction: (action, commitMessage, runOptions = {}) => {
      if (state.gitBusy) {
        runOptions.onNotCommitted?.();
        return;
      }
      const message = commitMessage?.trim();
      if (gitActionNeedsCommitMessage(action) && !message && !runOptions.generateMessage) {
        set({ status: "Commit needs a message.", statusKind: "warning" });
        return;
      }
      const checkout = currentCheckout();
      if (!checkout) {
        runOptions.onNotCommitted?.();
        set({ status: "No worktree for git actions.", statusKind: "warning" });
        return;
      }
      const { key, cwd, projectId } = checkout;
      const startedAtMs = Date.parse(now());
      const run = (patch: Partial<GitRun>, said?: Said) => setGit(checkout, patch, said);
      const logged = (...lines: GitLogLine[]) => [...gitRuns.get(key)!.gitLog, ...lines].slice(-50);
      run(
        {
          gitBusy: true,
          gitLog: [],
          gitRemedy: null,
          gitProgress: { stage: `Running ${action}…`, phase: null, startedAtMs, elapsedMs: 0 },
        },
        { status: `Running ${action}…`, statusKind: "busy" },
      );
      const log = (line: GitLogLine) => run({ gitLog: logged(line) });
      /** Each report from the server moves the stage's clock on. */
      const progress = (patch: Partial<GitProgress> = {}) => {
        const current = gitRuns.get(key)?.gitProgress;
        if (!current) return;
        const next = { ...current, ...patch, elapsedMs: Date.parse(now()) - startedAtMs };
        run(
          { gitProgress: next },
          { status: `${next.stage} ${gitElapsed(next.elapsedMs)}`, statusKind: "busy" },
        );
      };
      void client
        .runGitStackedAction(
          {
            cwd,
            action,
            ...(message ? { commitMessage: message } : {}),
            ...(runOptions.featureBranch ? { featureBranch: true } : {}),
            ...(runOptions.filePaths ? { filePaths: runOptions.filePaths } : {}),
          },
          (event) => {
            if (event.kind === "phase_started") {
              progress({ stage: event.label, phase: event.phase });
            } else if (event.kind !== "action_started") progress();
            if (event.kind === "phase_started") log({ kind: "phase", text: event.label });
            else if (event.kind === "hook_started") {
              log({ kind: "hook", text: `hook ${event.hookName}` });
            } else if (event.kind === "hook_output") log({ kind: "output", text: event.text });
          },
          projectId,
        )
        .then((result) =>
          run(
            {
              gitBusy: false,
              gitProgress: null,
              gitLog: logged(
                ...outcomeLines(result, runOptions.generateMessage === true).map((text) => ({
                  kind: "output" as const,
                  text,
                })),
              ),
            },
            // The server's own summary ("Committed 1a2b3c4", "Pushed to origin/x").
            { status: result?.toast.title ?? "Git action complete.", statusKind: "success" },
          ),
        )
        .catch((error: unknown) => {
          // The phase it stopped in stays with the error.
          const phase = gitRuns.get(key)?.gitProgress?.phase;
          if (phase !== "push" && phase !== "pr") runOptions.onNotCommitted?.();
          const reason = error instanceof Error ? error.message : String(error);
          run(
            {
              gitBusy: false,
              gitProgress: null,
              gitLog: logged({
                kind: "error",
                text: phase ? `${phase} failed: ${reason}` : reason,
              }),
              gitRemedy: error instanceof GitActionFailure ? error.remedy : null,
            },
            { status: `Git failed: ${String(error)}`, statusKind: "error" },
          );
          // A failed action may have got part of the way (a commit made before the
          // push was refused): read the checkout again rather than wait for the stream.
          void client.refreshVcsStatus(cwd, projectId).then(
            (status) => {
              if (currentCheckout()?.key === key) set({ vcsStatus: status });
            },
            () => {},
          );
        });
    },
    dismissGitLog: () => {
      const checkout = currentCheckout();
      if (checkout && state.gitLog.length > 0) setGit(checkout, { gitLog: [], gitRemedy: null });
    },
    pullGit: () => {
      if (state.gitBusy) return;
      const checkout = currentCheckout();
      if (!checkout) {
        set({ status: "No worktree for git actions.", statusKind: "warning" });
        return;
      }
      setGit(checkout, { gitBusy: true }, { status: "Pulling…", statusKind: "busy" });
      void client
        .runGitPull(checkout.cwd, checkout.projectId)
        .then(() =>
          setGit(checkout, { gitBusy: false }, { status: "Pulled.", statusKind: "success" }),
        )
        .catch((error: unknown) =>
          setGit(
            checkout,
            { gitBusy: false },
            { status: `Pull failed: ${String(error)}`, statusKind: "error" },
          ),
        );
    },
  };
}
