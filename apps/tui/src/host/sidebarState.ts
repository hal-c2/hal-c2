import { snoozeWakeLabel } from "@hal-c2/client-runtime/state/thread-settled";
import type {
  ShellSidebarDraft,
  ShellSidebarProject,
  ShellSidebarState,
  ShellSidebarThread,
  ShellSidebarThreadStatus,
} from "@hal-c2/contracts/shell";

import type { OrchestrationShellSnapshot } from "../connection.ts";
import { LIST_PANE_WIDTH } from "../layout.ts";
import {
  cardSection,
  isCard,
  type Row,
  type Selection,
  selectionEquals,
  SIDEBAR_SETTLED_PAGE,
  type SidebarSection,
  inScope,
} from "../sidebar.logic.ts";
import { clip, clipMiddle, padClip } from "../format.ts";
import { heavyUseWords } from "../heavyUse.ts";
import {
  isOwnThread,
  mayBeSnoozed,
  projectLabel,
  type TuiThreadShell,
} from "../orchestrationV2Adapter.ts";
import {
  ansi,
  relativeTime,
  resolveProjectStatus,
  isUnseen,
  resolveThreadStatus,
  THEME,
  type ThreadStatus,
  threadStatusChangesAt,
  threadStatusText,
  visibleWokeAt,
  type Palette,
} from "../theme.ts";
import { findAll } from "./findText.ts";
import { scopeNames } from "./projectCheckouts.ts";
import { pullRequestMark } from "./sidebarPullRequest.ts";
import { chunk, styled, type StyledText } from "./styledText.ts";
import { drawnLabel } from "./textDirection.ts";
import type { Worktree, WorktreeState } from "./worktreeStates.ts";

/**
 * The TUI talks to one environment, so every key is scoped to this id. It
 * keeps `thread.open { key }` shaped like the desktop shell's
 * `<environmentId>:<threadId>`.
 */
export const TUI_ENVIRONMENT_ID = "local";

export const threadKey = (threadId: string): string => `${TUI_ENVIRONMENT_ID}:${threadId}`;
export const projectKey = (projectId: string): string => `${TUI_ENVIRONMENT_ID}:${projectId}`;

/** `<environmentId>:<id>` back to the id; a bare id passes through. */
export function idFromKey(key: string): string {
  const prefix = `${TUI_ENVIRONMENT_ID}:`;
  return key.startsWith(prefix) ? key.slice(prefix.length) : key;
}

/** A contract row plus what a terminal row paints without more lookups. */
export interface TuiSidebarThread extends ShellSidebarThread {
  readonly section: SidebarSection;
  /** The key of the project folder it is listed in; absent for one in none. */
  readonly folder?: string;
  readonly projectName: string;
  /** The machine it lives on, when the list spans a cluster. */
  readonly machine: string | null;
  /** The worktree it works in, which the row marks; null for one in its project's own checkout. */
  readonly worktree: (Worktree & { readonly state: WorktreeState | null }) | null;
  /** Relative age of the row's timestamp ("5m", "2d"). */
  readonly age: string;
  /** Single-cell status dot and its ANSI colour name (`Theme.ansi(name)`). */
  readonly glyph: string;
  readonly glyphColor: string;
  /** Milliseconds until the row's own words change ("Working 26s"); absent for one with no time. */
  readonly changesInMs?: number;
}

/** What every list row carries: its painted lines and where it sits in the list. */
interface RowLines {
  /** The row's lines as the sidebar draws them. */
  readonly lines: ReadonlyArray<StyledText>;
  /** Its first line, counted from the top of the list. */
  readonly top: number;
}

/** One sidebar row, in paint order: a thread (a card when active), a project's folder, a shelf header, "Show more". */
export type TuiSidebarRow = RowLines &
  (
    | {
        readonly kind: "thread";
        readonly key: string;
        readonly selected: boolean;
        readonly thread: TuiSidebarThread;
      }
    | {
        readonly kind: "section";
        readonly key: string;
        readonly selected: boolean;
        readonly section: Exclude<SidebarSection, "active">;
        readonly title: string;
        readonly count: number;
        readonly expanded: boolean;
      }
    | {
        /** A project's folder; `selected` while the list's keys rest on it. */
        readonly kind: "folder";
        /** Its first checkout's project key, which `project.folder.*` and `thread.new` take. */
        readonly key: string;
        readonly selected: boolean;
        readonly title: string;
        readonly count: number;
        readonly expanded: boolean;
        /** The most urgent state among its threads ("Approval"); null when all are at rest. */
        readonly statusLabel: string | null;
      }
    | {
        readonly kind: "more";
        readonly key: string;
        readonly selected: boolean;
        readonly hiddenCount: number;
      }
    | {
        readonly kind: "draft";
        readonly key: string;
        readonly selected: boolean;
        readonly draft: ShellSidebarDraft;
        readonly projectName: string;
      }
  );

/** A row before it is placed in the list. */
type UnplacedRow = TuiSidebarRow extends infer Placed
  ? Placed extends TuiSidebarRow
    ? Omit<Placed, "top">
    : never
  : never;

/** One screen line of the list viewport, for the list's `Repeater`. */
export interface TuiSidebarLine {
  readonly kind: TuiSidebarRow["kind"];
  /** The row's key: a thread key, a folder's project key, a section id, the more row's or the draft's key. */
  readonly key: string;
  /** The shelf a section header toggles. */
  readonly section: string | null;
  /** Which line of its row this is (an active card has three, and one for each note under its title). */
  readonly part: number;
  readonly text: StyledText;
  /** Inside an active thread's card: padded one cell each side. */
  readonly card: boolean;
  /** The selected card's selection background. */
  readonly highlight: boolean;
}

/** A project plus its most urgent thread status (null glyph when every thread is idle). */
export interface TuiSidebarProject extends ShellSidebarProject {
  readonly glyph: string | null;
  readonly glyphColor: string | null;
  readonly statusLabel: string | null;
}

/**
 * Published under `sidebar`: the desktop shell's contract, so shared bricks
 * keep working, plus the flat `rows` the terminal list paints and the filter.
 */
export interface TuiSidebarState extends ShellSidebarState {
  readonly projects: ReadonlyArray<TuiSidebarProject>;
  /** The threads the Working section lists (none while it is folded), newest user message first. */
  readonly working: ReadonlyArray<TuiSidebarThread>;
  readonly rows: ReadonlyArray<TuiSidebarRow>;
  readonly filter: string;
  /** The rows at least partly inside the list viewport. */
  readonly visibleRows: ReadonlyArray<TuiSidebarRow>;
  /** The viewport's lines, scrolled to keep the selection in view. */
  readonly lines: ReadonlyArray<TuiSidebarLine>;
  /** The first line on screen, counted from the top of the list. */
  readonly scrollTop: number;
  /** The list viewport's height in lines. */
  readonly listRows: number;
  /** The projects the list is filtered to; none means every project. */
  readonly scopeProjectKeys: ReadonlyArray<string>;
  /** "All projects", or the names of the projects the list is filtered to. */
  readonly scopeLabel: string;
  /** The project row: "Project <scope> ▾", clipped to the pane. */
  readonly scopeLine: StyledText;
}

export interface TuiSidebarStateInput {
  readonly shell: OrchestrationShellSnapshot | null;
  /** `buildRows` output: already filtered, bucketed and sorted. */
  readonly rows: ReadonlyArray<Row>;
  readonly selectedThreadId: string | null;
  /** The store's selection, when it rests on a shelf header or "Show more". */
  readonly selection?: Selection | null;
  /** The project folder the list's keys rest on, by its row's id: no other row reads as selected. */
  readonly focusedFolder?: string | null;
  readonly projectScopeIds: ReadonlyArray<string>;
  readonly filter: string;
  readonly now: string;
  /** Now by the MC's clock, which stamps when work began (default: `now`). */
  readonly workNowMs?: number;
  /** The server settles threads (`capabilities.threadSettlement`). */
  readonly settlementSupported?: boolean;
  /**
   * An open new-thread draft: no thread row reads as the open one. Only a
   * draft with content (`listed`, the default) gets a row above the threads.
   */
  readonly draft?: {
    readonly draftId: string;
    readonly projectId: string;
    readonly listed?: boolean;
  } | null;
  /** The new-thread drafts that are not the open one, each with a row under it. */
  readonly waitingDrafts?: ReadonlyArray<{
    readonly draftId: string;
    readonly projectId: string | null;
    readonly label: string;
  }>;
  /** Lines the list can show at once; unbounded when omitted. */
  readonly viewportRows?: number;
  /** The previous scroll offset in lines, kept unless the selection left the view. */
  readonly scrollTop?: number;
  /** Scroll the selection back into view (default); false keeps a wheel-scrolled offset. */
  readonly followSelection?: boolean;
  /** The sidebar's width in cells (the list pane's by default). */
  readonly width?: number;
  readonly palette?: Palette;
  /** The mark a running plugin gives a thread it started, shown before its title. */
  readonly markOf?: (thread: TuiThreadShell) => string | null;
  /** What the MC says of a thread's worktree, when that is not what the thread says. */
  readonly worktreeState?: (worktree: Worktree) => WorktreeState | null;
}

function sidebarStatus(status: ThreadStatus): ShellSidebarThreadStatus {
  switch (status.key) {
    case "pending-approval":
      return "approval";
    case "awaiting-input":
      return "input";
    case "plan-ready":
    case "waiting":
      return "waiting";
    case "working":
    case "connecting":
      return "working";
    case "error":
      return "failed";
    default:
      return "ready";
  }
}

function worktreeOf(
  { worktreePath: cwd, projectId }: TuiThreadShell,
  stateOf: TuiSidebarStateInput["worktreeState"],
): TuiSidebarThread["worktree"] {
  return cwd == null ? null : { cwd, projectId, state: stateOf?.({ cwd, projectId }) ?? null };
}

function toSidebarThread(
  row: Extract<Row, { kind: "thread" }>,
  now: string,
  workNowMs: number,
  canSettle: boolean,
  worktree: TuiSidebarThread["worktree"],
): TuiSidebarThread {
  const { thread } = row;
  const status = resolveThreadStatus(thread, now);
  const changesAt = threadStatusChangesAt(status, workNowMs);
  return {
    key: threadKey(thread.id),
    threadId: thread.id,
    environmentId: TUI_ENVIRONMENT_ID,
    projectKey: projectKey(thread.projectId),
    title: thread.title,
    status: sidebarStatus(status),
    statusLabel: status.key === "idle" ? null : threadStatusText(status, workNowMs) || null,
    unread: isUnseen(thread),
    // The branch of a deleted worktree, or one that is on none now, is only what it was.
    branch: worktree?.state ? null : thread.branch,
    worktree,
    createdAt: thread.createdAt,
    latestUserMessageAt: thread.latestUserMessageAt,
    updatedAt: thread.updatedAt,
    pinned: thread.pinnedAt != null,
    snoozedUntil: thread.snoozedUntil,
    wakeLabel:
      row.section === "snoozed" && thread.snoozedUntil != null
        ? snoozeWakeLabel(thread.snoozedUntil, { now })
        : null,
    wokeAt: visibleWokeAt(thread, now),
    canSettle: canSettle && !thread.offline,
    canSnooze: !thread.offline && mayBeSnoozed(thread, now),
    section: row.section,
    ...(row.folder === undefined ? {} : { folder: projectKey(row.folder) }),
    projectName: row.projectTitle,
    machine: thread.machine ?? null,
    age: relativeTime(row.timestamp, Date.parse(now)),
    glyph: status.glyph,
    glyphColor: status.color,
    ...(changesAt === null || !cardSection(row.section)
      ? {}
      : { changesInMs: changesAt - workNowMs }),
  };
}

/** The part of a message's words that `room` cells hold, with what `query` finds of them in it. */
export function saidAround(said: string, query: string, room: number): string {
  if (Bun.stringWidth(said) <= room) return said;
  const longest = query.split(/\s+/).toSorted((a, b) => b.length - a.length)[0]!;
  const found = [query, longest]
    .map((words) => findAll(said, words))
    .find(({ count }) => count > 0);
  if (!found) return clip(said, room);
  const { from, to } = found.place(0);
  if (Bun.stringWidth(said.slice(0, to)) < room) return clip(said, room);
  // Two words before it say what it is about, where they leave it whole.
  const lead = said.slice(0, from).match(/(?:\S+\s+){0,2}$/)![0];
  const start =
    Bun.stringWidth(lead + said.slice(from, to)) + 2 <= room ? from - lead.length : from;
  return clip(`…${said.slice(start)}`, room);
}

/** The lines of one list row, as the sidebar draws them at `innerWidth` cells. */
function rowLines(
  row: Row,
  selected: boolean,
  innerWidth: number,
  now: string,
  workNowMs: number,
  palette: Palette,
  markOf: (thread: TuiThreadShell) => string | null,
  worktree: TuiSidebarThread["worktree"],
  query: string,
): StyledText[] {
  const nowMs = Date.parse(now);
  const hidesHeavy =
    (row.kind === "section" || row.kind === "folder") && row.heavy
      ? `${row.heavy} ${row.heavy === 1 ? "uses" : "use"} a lot`
      : null;
  if (row.kind === "section") {
    const fg = row.section === "snoozed" || selected ? palette.accent : palette.dim;
    // Only a filter lists it, and nothing folds it.
    if (row.section === "messages")
      return [styled(chunk(`${selected ? "▌" : " "}   ${row.title} ─`, { fg }))];
    const count = row.expanded ? "" : ` (${row.count})`;
    return [
      styled(
        chunk(`${selected ? "▌" : " "} ${row.expanded ? "▾" : "▸"} ${row.title}${count}`, { fg }),
        ...(hidesHeavy ? [chunk(` ${hidesHeavy}`, { fg: palette.warning })] : []),
        chunk(" ─", { fg }),
      ),
    ];
  }
  if (row.kind === "more") {
    return [
      styled(
        chunk(
          `  ${selected ? "▶" : "+"} Show ${Math.min(row.hiddenCount, SIDEBAR_SETTLED_PAGE)} more`,
          {
            fg: selected ? palette.accent : palette.dim,
          },
        ),
      ),
    ];
  }
  if (row.kind === "folder") {
    // A closed folder says what it hides; the last two cells are its "+" (SidebarThreadRow).
    const status = row.expanded || !row.status?.label ? null : row.status;
    const width = Math.max(1, innerWidth - 2);
    const count = row.expanded ? "" : ` (${row.count})`;
    // The state keeps its words: it drops its mark first, then a long title is cut, to 4 cells.
    const space = width - 5 - count.length;
    const titled = Bun.stringWidth(row.title);
    const marked = status ? `${status.glyph} ${status.label}` : "";
    const words = titled + Bun.stringWidth(marked) <= space ? marked : (status?.label ?? "");
    const state = status ? ` ${clip(words, Math.max(1, space - Math.min(4, titled)))}` : "";
    const room = Math.max(1, width - 4 - count.length - Bun.stringWidth(state));
    const title = drawnLabel(row.title, room);
    return [
      styled(
        chunk(`${selected ? "▌" : " "} `, { fg: palette.accent }),
        chunk(`${row.expanded ? "▾" : "▸"} `, { fg: selected ? palette.accent : palette.dim }),
        chunk(title, { fg: selected ? palette.accent : palette.text, bold: true }),
        chunk(count, { fg: palette.dim }),
        chunk(" ".repeat(room - Bun.stringWidth(title))),
        chunk(state, { fg: status ? ansi(status.color) : palette.dim }),
      ),
      ...(hidesHeavy
        ? [styled(chunk(`    ${padClip(hidesHeavy, width - 4)}`, { fg: palette.warning }))]
        : []),
    ];
  }
  const status = resolveThreadStatus(row.thread, now);
  const time = relativeTime(row.timestamp, nowMs);
  const marker = chunk(selected ? "▌ " : "  ", { fg: palette.accent });
  const dot = chunk(status.glyph, { fg: ansi(status.color) });
  const mark = markOf(row.thread);
  const markText = mark === null ? "" : `[${mark}] `;
  const idle = status.key === "idle";
  // The status word is the marker's spoken name: a terminal screen reader reads text, not glyphs.
  const trailing = idle ? time : threadStatusText(status, workNowMs);
  const trailingFg = idle ? palette.dim : ansi(status.color);
  const titleFg = row.thread.offline ? palette.dim : palette.text;
  const threadTitle = (room: number) => padClip(drawnLabel(row.thread.title, room), room);
  const pullRequest = pullRequestMark(row.thread.pullRequests, palette);
  /** The title in `room` cells, with the pull request at the end of what a short one leaves. */
  const titleLine = (room: number) => {
    const ending = pullRequest === null ? "" : ` ${pullRequest.text}`;
    if (!pullRequest || Bun.stringWidth(row.thread.title) + ending.length > room) {
      return [chunk(threadTitle(room), { fg: titleFg })];
    }
    return [
      chunk(threadTitle(room - ending.length), { fg: titleFg }),
      chunk(ending, { fg: pullRequest.fg }),
    ];
  };
  // Under the title, in words: a mark alone would not say what the machine is short of, or that
  // it is a side chat that waits and not the thread.
  const asks = row.thread.sideChatRequest;
  const notes = [
    heavyUseWords(row.thread.heavyUse),
    asks ? `Side chat needs ${asks.kind === "approval" ? "approval" : "an answer"}` : null,
  ].filter((note) => note !== null);
  const noteLines = (indent: number, width = innerWidth) =>
    notes.map((note) =>
      styled(
        chunk(" ".repeat(indent)),
        chunk(padClip(note, Math.max(1, width - indent)), { fg: palette.warning }),
      ),
    );
  if (row.folder !== undefined) {
    // One line under its folder, two cells in; the folder names the project.
    const room = innerWidth - 7 - markText.length - Bun.stringWidth(trailing);
    return [
      styled(
        marker,
        chunk("  "),
        dot,
        chunk(` ${markText}`, { fg: palette.dim }),
        ...titleLine(Math.max(1, room)),
        chunk(` ${trailing}`, { fg: trailingFg }),
      ),
      ...noteLines(6),
    ];
  }
  if (!cardSection(row.section)) {
    const ending = row.thread.offline ? trailing : time;
    const room = Math.max(1, innerWidth - 4);
    const titleBudget = Math.max(1, innerWidth - 4 - ending.length - 1 - markText.length);
    return [
      styled(
        marker,
        dot,
        chunk(` ${markText}`, { fg: palette.dim }),
        ...titleLine(titleBudget),
        chunk(` ${ending}`, { fg: palette.dim }),
      ),
      ...(row.said === undefined
        ? []
        : [styled(chunk(`    ${saidAround(row.said, query, room)}`, { fg: palette.dim }))]),
      ...noteLines(4),
    ];
  }
  const contentWidth = Math.max(6, innerWidth - 2);
  const textBudget = Math.max(1, contentWidth - 5 - markText.length - Bun.stringWidth(trailing));
  const { projectTitle } = row;
  const branch = branchLabel(row.thread.branch, worktree);
  // "project · branch" sits under the title, two cells past the dot. The project keeps at most
  // half the line and the branch takes the rest, losing its middle as the desktop's does. The
  // thread's pull request ends the line.
  const ending = pullRequest === null ? "" : ` ${clip(pullRequest.text, contentWidth - 5)}`;
  const detailWidth = Math.max(1, contentWidth - 4 - ending.length);
  const project = branch ? clip(projectTitle, Math.floor(detailWidth / 2)) : projectTitle;
  const branchBudget = detailWidth - Bun.stringWidth(project) - 3;
  const detail = branch
    ? branchBudget >= 1
      ? `${project} · ${clipMiddle(branch, branchBudget)}`
      : project
    : projectTitle;
  return [
    styled(
      marker,
      dot,
      chunk(` ${markText}`, { fg: palette.dim }),
      chunk(threadTitle(textBudget), { fg: titleFg, bold: true }),
      chunk(` ${trailing}`, { fg: trailingFg }),
    ),
    styled(
      chunk(`    ${padClip(detail, detailWidth)}`, { fg: palette.dim }),
      ...(pullRequest ? [chunk(ending, { fg: pullRequest.fg })] : []),
    ),
    ...noteLines(4, contentWidth),
    styled(),
  ];
}

/** What a card says of its branch, marked when a worktree has it; null for nothing. */
function branchLabel(branch: string | null, worktree: TuiSidebarThread["worktree"]) {
  if (!worktree) return branch;
  if (worktree.state === "gone") return null;
  return `⎇ ${worktree.state === "detached" ? "detached" : (branch ?? "")}`.trimEnd();
}

/** Port of the web's `buildShellSidebarState` onto the TUI's `buildRows`. */
export function buildTuiSidebarState(input: TuiSidebarStateInput): TuiSidebarState {
  const { shell, now } = input;
  const palette = input.palette ?? THEME;
  const workNowMs = input.workNowMs ?? Date.parse(now);
  const innerWidth = Math.max(8, (input.width ?? LIST_PANE_WIDTH) - 4);
  const draft = input.draft ?? null;
  const selection = input.selection ?? null;
  const byBucket: Record<SidebarSection, TuiSidebarThread[]> = {
    working: [],
    active: [],
    snoozed: [],
    settled: [],
    messages: [],
  };
  let settledTotal = 0;
  const focusedFolder = input.rows.find(
    (row) => row.kind === "folder" && row.id === input.focusedFolder,
  );
  // With a draft open, no thread row reads as the open one.
  const isSelected = (row: Row) =>
    focusedFolder
      ? row === focusedFolder
      : row.kind === "thread"
        ? !draft && row.id === input.selectedThreadId
        : selectionEquals(selection, row);
  const listed = input.rows.map((row): UnplacedRow => {
    const selected = isSelected(row);
    const worktree = row.kind === "thread" ? worktreeOf(row.thread, input.worktreeState) : null;
    const lines = rowLines(
      row,
      selected,
      innerWidth,
      now,
      workNowMs,
      palette,
      input.markOf ?? (() => null),
      worktree,
      input.filter,
    );
    switch (row.kind) {
      case "thread": {
        const thread = toSidebarThread(
          row,
          now,
          workNowMs,
          input.settlementSupported ?? true,
          worktree,
        );
        byBucket[row.section].push(thread);
        return { kind: "thread", key: thread.key, selected, thread, lines };
      }
      case "section":
        if (row.section === "settled") settledTotal = row.count;
        return {
          kind: "section",
          key: row.id,
          selected,
          section: row.section,
          title: row.title,
          count: row.count,
          expanded: row.expanded,
          lines,
        };
      case "folder":
        return {
          kind: "folder",
          key: projectKey(row.id),
          selected,
          title: row.title,
          count: row.count,
          expanded: row.expanded,
          statusLabel: row.status?.label || null,
          lines,
        };
      case "more":
        return {
          kind: "more",
          key: `${row.id}:more`,
          selected,
          hiddenCount: row.hiddenCount,
          lines,
        };
    }
  });

  const listedDrafts = [
    ...(draft && draft.listed !== false ? [{ ...draft, label: "New thread" }] : []),
    ...(input.waitingDrafts ?? []),
  ].filter(({ projectId }) => projectId === null || inScope(input.projectScopeIds, projectId));
  const drafts = listedDrafts.map(({ draftId, projectId, label }): ShellSidebarDraft => ({
    draftId,
    projectKey: projectId === null ? "" : projectKey(projectId),
    label,
  }));
  const projectTitle = (id: string) =>
    projectLabel(shell?.projects.find((project) => project.id === id) ?? { title: id });
  const unplaced: UnplacedRow[] = [
    ...drafts.map((entry, at): UnplacedRow => {
      const { projectId, label } = listedDrafts[at]!;
      const projectName = projectId === null ? "" : projectTitle(projectId);
      const selected = entry.draftId === draft?.draftId;
      const place = projectName && ` · ${projectName}`;
      const room = Math.max(8, innerWidth - 3 - Bun.stringWidth(place));
      return {
        kind: "draft",
        key: `draft:${entry.draftId}`,
        selected,
        draft: entry,
        projectName,
        lines: [
          styled(
            chunk(
              padClip(
                `${selected ? "▌" : " "}+ ${padClip(label, room).trimEnd()}${place}`,
                innerWidth,
              ),
              { fg: selected ? palette.accent : palette.dim },
            ),
          ),
        ],
      };
    }),
    ...listed,
  ];
  let top = 0;
  const rows = unplaced.map((row): TuiSidebarRow => {
    const placed = { ...row, top };
    top += row.lines.length;
    return placed;
  });
  const window = scrollWindow(
    rows,
    input.viewportRows,
    input.scrollTop ?? 0,
    input.followSelection ?? true,
  );

  const scope = input.projectScopeIds;
  const scopeTitles =
    scope.length === 0 ? ["All projects"] : scopeNames(shell?.projects ?? [], scope);
  const scopeRoom = Math.max(1, innerWidth - 12);
  const ownThreads = (shell?.threads ?? []).filter(isOwnThread);
  const threadCount = new Map<string, number>();
  for (const thread of ownThreads) {
    threadCount.set(thread.projectId, (threadCount.get(thread.projectId) ?? 0) + 1);
  }
  const projects = (shell?.projects ?? []).map((project): TuiSidebarProject => {
    const status = resolveProjectStatus(
      ownThreads.filter((thread) => thread.projectId === project.id),
      now,
    );
    return {
      key: projectKey(project.id),
      displayName: project.title,
      environmentId: TUI_ENVIRONMENT_ID,
      projectId: project.id as string,
      workspaceRoot: project.workspaceRoot,
      threadCount: threadCount.get(project.id) ?? 0,
      glyph: status?.glyph ?? null,
      glyphColor: status?.color ?? null,
      statusLabel: status?.label || null,
    };
  });

  return {
    projects,
    localEnvironmentId: TUI_ENVIRONMENT_ID,
    localProjects: projects.map((project) => ({
      key: project.key,
      logicalProjectKey: project.key,
      displayName: project.displayName,
      environmentId: project.environmentId,
      projectId: project.projectId,
      workspaceRoot: project.workspaceRoot,
    })),
    scopeProjectKey: scope.length === 1 ? projectKey(scope[0]!) : null,
    scopeProjectKeys: scope.map(projectKey),
    // Pinned threads are in the active list: sorted with it, or first while folders are on.
    pinned: [],
    working: byBucket.working,
    active: byBucket.active,
    snoozed: byBucket.snoozed,
    settled: byBucket.settled,
    settledTotal,
    settledPage: SIDEBAR_SETTLED_PAGE,
    drafts,
    activeThreadKey:
      draft || input.selectedThreadId === null ? null : threadKey(input.selectedThreadId),
    activeDraftId: draft?.draftId ?? null,
    rows,
    filter: input.filter,
    ...window,
    scopeLabel: scopeTitles.join(", "),
    scopeLine: styled(
      chunk("Project ", { fg: palette.dim }),
      chunk(padClip(fitNames(scopeTitles, scopeRoom), scopeRoom), {
        fg: scope.length === 0 ? palette.text : palette.accent,
      }),
      chunk(" ▾", { fg: palette.dim }),
    ),
  };
}

/** As many names as fit, then how many more there are ("docs, infra +2"); the first always shows. */
export function fitNames(names: ReadonlyArray<string>, width: number): string {
  for (let shown = names.length; shown > 1; shown -= 1) {
    const more = names.length - shown;
    const text = names.slice(0, shown).join(", ") + (more > 0 ? ` +${more}` : "");
    if (Bun.stringWidth(text) <= width) return text;
  }
  if (names.length <= 1) return names[0] ?? "";
  const more = ` +${names.length - 1}`;
  return clip(names[0]!, Math.max(1, width - more.length)) + more;
}

/**
 * The list viewport, scrolled like the OpenTUI client's scrollbox: only when
 * the selected row would leave it (to its top edge going up, its bottom edge
 * going down), and never past the end of the list.
 */
export function scrollWindow(
  rows: ReadonlyArray<TuiSidebarRow>,
  viewportRows: number | undefined,
  previousTop: number,
  followSelection = true,
): Pick<TuiSidebarState, "visibleRows" | "lines" | "scrollTop" | "listRows"> {
  const total = rows.reduce((sum, row) => sum + row.lines.length, 0);
  const viewport = viewportRows === undefined ? Math.max(1, total) : Math.max(1, viewportRows);
  let scrollTop = Math.max(0, Math.min(previousTop, total - viewport));
  const selected = followSelection ? rows.find((row) => row.selected) : undefined;
  if (selected) {
    const bottom = selected.top + selected.lines.length;
    if (selected.top < scrollTop) scrollTop = selected.top;
    else if (bottom > scrollTop + viewport) scrollTop = bottom - viewport;
  }
  const end = scrollTop + viewport;
  const visibleRows = rows.filter((row) => row.top < end && row.top + row.lines.length > scrollTop);
  const lines: TuiSidebarLine[] = [];
  for (const row of visibleRows) {
    const card = row.kind === "thread" && isCard(row.thread);
    row.lines.forEach((text, part) => {
      const at = row.top + part;
      if (at < scrollTop || at >= end) return;
      // The card's padded box is all but its last line, which is a gap.
      const inCard = card && part < row.lines.length - 1;
      lines.push({
        kind: row.kind,
        key: row.key,
        section: row.kind === "section" ? row.section : null,
        part,
        text,
        card: inCard,
        highlight: inCard && row.selected,
      });
    });
  }
  return { visibleRows, lines, scrollTop, listRows: viewport };
}
