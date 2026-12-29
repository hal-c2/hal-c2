import type { SidebarProjectSortOrder } from "@hal-c2/contracts";

import {
  isOwnThread,
  projectLabel,
  type TuiThreadShell as OrchestrationThreadShell,
} from "./orchestrationV2Adapter.ts";
import {
  effectiveSnoozed,
  QUEUED_TURN_START_GRACE_MS,
} from "@hal-c2/client-runtime/state/thread-settled";

import type { OrchestrationShellSnapshot } from "./connection.ts";
import { projectFolders } from "./host/projectCheckouts.ts";
import { resolveProjectStatus, resolveThreadStatus, type ThreadStatus } from "./theme.ts";

export const SIDEBAR_WORKING_SECTION_ID = "sidebar-v2:working";
export const SIDEBAR_SNOOZED_SECTION_ID = "sidebar-v2:snoozed";
export const SIDEBAR_SETTLED_SECTION_ID = "sidebar-v2:settled";
export const SIDEBAR_MESSAGES_SECTION_ID = "sidebar-v2:messages";
export const SIDEBAR_SETTLED_INITIAL_COUNT = 10;
/** How many more settled threads each "show more" lists. */
export const SIDEBAR_SETTLED_PAGE = 25;
const NOTHING_SAID: ReadonlyMap<string, string> = new Map();
const MINUTE_MS = 60 * 1_000;

/** `messages` is the threads a filter finds by what was said in them, below the ones it names. */
export type SidebarSection = "working" | "active" | "snoozed" | "settled" | "messages";

export type Selection =
  | { readonly kind: "project"; readonly id: string }
  | { readonly kind: "thread"; readonly id: string }
  | { readonly kind: "section"; readonly id: string }
  | { readonly kind: "more"; readonly id: string };

export type Row =
  | {
      readonly kind: "thread";
      readonly id: string;
      readonly thread: OrchestrationThreadShell;
      readonly section: SidebarSection;
      readonly projectTitle: string;
      readonly timestamp: string;
      /** The project folder it is listed in, by the folder's id; absent for one in none. */
      readonly folder?: string;
      /** The words around what the filter found in one of its messages. */
      readonly said?: string;
    }
  | {
      /** A project's folder, while the list is grouped by project. */
      readonly kind: "folder";
      /** Its first project's id. */
      readonly id: string;
      readonly title: string;
      /** The project's checkouts, one per machine. */
      readonly projectIds: ReadonlyArray<string>;
      readonly count: number;
      readonly expanded: boolean;
      /** The most urgent state among its threads; null when all are at rest. */
      readonly status: ThreadStatus | null;
      /** How many of the threads it hides use a lot (`heavyUse`); absent for none. */
      readonly heavy?: number;
    }
  | {
      readonly kind: "section";
      readonly id: string;
      readonly section: Exclude<SidebarSection, "active">;
      readonly title: string;
      readonly count: number;
      readonly expanded: boolean;
      /** As a folder's. */
      readonly heavy?: number;
    }
  | {
      readonly kind: "more";
      readonly id: string;
      readonly section: "settled";
      readonly hiddenCount: number;
    };

export function selectionEquals(selection: Selection | null, row: Row): boolean {
  return selection !== null && selection.kind === row.kind && selection.id === row.id;
}

function timestampMs(value: string | null | undefined): number {
  if (!value) return 0;
  const parsed = Date.parse(value);
  return Number.isNaN(parsed) ? 0 : parsed;
}

/**
 * Whether the Working section holds the thread: its run is going or the MC says background
 * work does, including work that only waits on another thread (its dot reads Waiting).
 */
export function isWorking(thread: OrchestrationThreadShell): boolean {
  const key = resolveThreadStatus(thread).key;
  return key === "working" || key === "waiting" || key === "connecting";
}

/** The name the MC gives a new worktree's branch until it is renamed (`t3` is what T3 Code gave). */
const TEMPORARY_BRANCH = /^(?:hal-c2|t3)[/-]([0-9a-f]{8}(?:-[0-9a-f-]{27})?)$/;

/**
 * Whether the searched word names the branch. Every temporary branch begins alike, so one is
 * found by the hex after that beginning only, with or without the beginning typed before it.
 */
export function onBranch(branch: string | null, word: string): boolean {
  const name = branch?.toLowerCase() ?? "";
  const hex = TEMPORARY_BRANCH.exec(name)?.[1];
  if (hex === undefined) return name.includes(word);
  const typed = word.replace(/^(?:hal-c2|t3)[/-]/, "");
  return typed !== "" && hex.startsWith(typed);
}

/** The desktop's order of pinned threads: the user's own, then the rest with the newest first. */
function pinnedOrder(left: OrchestrationThreadShell, right: OrchestrationThreadShell): number {
  const [a, b] = [left.pinOrderKey, right.pinOrderKey];
  if (a != null && b != null && a !== b) return a < b ? -1 : 1;
  if ((a == null) !== (b == null)) return a == null ? 1 : -1;
  return newestFirst(left, right);
}

/**
 * The order of the Working section and of a project's folder: the last message the user typed, newest first. A run
 * ending or a wake is not the user's, so it moves no row. An MC that does not say which
 * messages the user typed leaves the latest message of any kind.
 */
function workingOrder(left: OrchestrationThreadShell, right: OrchestrationThreadShell): number {
  return lastTyped(right) - lastTyped(left) || left.id.localeCompare(right.id);
}

const lastTyped = (thread: OrchestrationThreadShell) =>
  Math.max(
    timestampMs(thread.createdAt),
    timestampMs(
      thread.latestUserAuthoredMessageAt === undefined
        ? thread.latestUserMessageAt
        : thread.latestUserAuthoredMessageAt,
    ),
  );

/**
 * The projects in the order the user chose for their folders, as the desktop sorts them: by
 * the latest thread of the project on any machine, or by the project itself while it has
 * none. A subagent's or an archived thread moves nothing, and "manual" is as they come.
 */
export function orderProjects(
  { projects, threads }: Pick<OrchestrationShellSnapshot, "projects" | "threads">,
  order: SidebarProjectSortOrder,
): OrchestrationShellSnapshot["projects"] {
  if (order === "manual") return projects;
  const latest = new Map<string, number>();
  for (const thread of threads) {
    if (thread.archivedAt != null || !isOwnThread(thread)) continue;
    const at = order === "created_at" ? timestampMs(thread.createdAt) : lastTyped(thread);
    latest.set(thread.projectId, Math.max(latest.get(thread.projectId) ?? 0, at));
  }
  const groups = Map.groupBy(projects, (row) => row.repositoryIdentity?.canonicalKey || row.id);
  return [...groups.values()]
    .map((rows) => {
      const busy = rows.flatMap(({ id }) => latest.get(id) ?? []);
      const own = rows.map((row) =>
        timestampMs(order === "created_at" ? row.createdAt : row.updatedAt),
      );
      return { rows, at: Math.max(...(busy.length > 0 ? busy : own)) };
    })
    .toSorted((a, b) => b.at - a.at || a.rows[0]!.title.localeCompare(b.rows[0]!.title))
    .flatMap(({ rows }) => rows);
}

/** The desktop's order of active threads: the new ones, then those the user placed by hand. */
function activeOrder(left: OrchestrationThreadShell, right: OrchestrationThreadShell): number {
  const [a, b] = [left.activeOrderKey, right.activeOrderKey];
  if (a != null && b != null && a !== b) return a < b ? -1 : 1;
  if ((a == null) !== (b == null)) return a == null ? -1 : 1;
  return newestFirst(left, right);
}

function newestFirst(left: OrchestrationThreadShell, right: OrchestrationThreadShell): number {
  return (
    timestampMs(right.createdAt) - timestampMs(left.createdAt) || left.id.localeCompare(right.id)
  );
}

export function settledTimestamp(thread: OrchestrationThreadShell): string {
  if (timestampMs(thread.settledAt) > 0) return thread.settledAt!;
  const candidates = [
    thread.latestUserMessageAt,
    thread.latestTurn?.requestedAt,
    thread.latestTurn?.startedAt,
    thread.latestTurn?.completedAt,
    thread.updatedAt,
  ];
  let latest = thread.updatedAt;
  for (const candidate of candidates) {
    if (timestampMs(candidate) > timestampMs(latest)) latest = candidate ?? latest;
  }
  return latest;
}

/**
 * When a listed thread last had a message or run activity, which its row's age counts
 * from. Pinning, snoozing and renaming move `updatedAt` but are not activity.
 */
export function activityTimestamp(thread: OrchestrationThreadShell): string {
  return [
    thread.latestUserMessageAt,
    thread.latestTurn?.requestedAt,
    thread.latestTurn?.startedAt,
    thread.latestTurn?.completedAt,
  ].reduce<string>(
    (latest, at) => (at != null && timestampMs(at) > timestampMs(latest) ? at : latest),
    thread.createdAt,
  );
}

/** Earliest clock boundary that can change sidebar partitioning or timestamps. */
export function nextSidebarRefreshAt(
  shell: OrchestrationShellSnapshot | null,
  nowMs: number,
): number | null {
  if (!shell || shell.threads.length === 0 || !Number.isFinite(nowMs)) return null;
  let next = Math.floor(nowMs / MINUTE_MS) * MINUTE_MS + MINUTE_MS;
  const consider = (candidate: number) => {
    if (Number.isFinite(candidate) && candidate > nowMs && candidate < next) next = candidate;
  };

  for (const thread of shell.threads) {
    // Auto-settle is projected by the server, so only snooze wakes and the
    // queued-turn grace period are clock boundaries here.
    consider(timestampMs(thread.snoozedUntil));
    consider(timestampMs(thread.latestUserMessageAt) + QUEUED_TURN_START_GRACE_MS + 1);
  }
  return next;
}

function selectedThread(
  threads: readonly OrchestrationThreadShell[],
  selectedThreadId: string | null,
): OrchestrationThreadShell | null {
  if (selectedThreadId === null) return null;
  return threads.find((thread) => thread.id === selectedThreadId) ?? null;
}

function keepSelectedVisible(
  visible: readonly OrchestrationThreadShell[],
  all: readonly OrchestrationThreadShell[],
  selectedThreadId: string | null,
): OrchestrationThreadShell[] {
  const selected = selectedThread(all, selectedThreadId);
  if (!selected || visible.some((thread) => thread.id === selected.id)) return [...visible];
  return [...visible, selected];
}

/** Whether the list filtered to these projects (none: every project) shows this one's threads. */
export const inScope = (projectScopeIds: ReadonlyArray<string>, projectId: string): boolean =>
  projectScopeIds.length === 0 || projectScopeIds.includes(projectId);

/**
 * The settled threads the shell left out that belong in the settled section, by project: a
 * plugin's only while those are shown, or a filter names their project. A filter's other
 * threads have it in their title, and are read by searching for it (`store.ts`).
 */
export function settledToRead(
  shell: OrchestrationShellSnapshot,
  projectScopeIds: ReadonlyArray<string>,
  showSettledPluginThreads: boolean,
  filter: string,
): NonNullable<OrchestrationShellSnapshot["settledLeftOut"]> {
  const needle = filter.trim().toLowerCase();
  const named = new Set<string>(
    shell.projects.flatMap((project) =>
      projectLabel(project).toLowerCase().includes(needle) ? [project.id] : [],
    ),
  );
  return (shell.settledLeftOut ?? []).filter(
    ({ projectId, plugin }) =>
      inScope(projectScopeIds, projectId) &&
      (needle.length > 0 ? named.has(projectId) : !plugin || showSettledPluginThreads),
  );
}

/** How many settled threads the shell left out, of the projects `counted` picks. */
export const settledLeftOut = (
  shell: OrchestrationShellSnapshot | null,
  counted: (projectId: string) => boolean,
): number =>
  (shell?.settledLeftOut ?? []).reduce(
    (sum, { projectId, count }) => sum + (counted(projectId) ? count : 0),
    0,
  );

/**
 * Flat Sidebar V2 model. Projects filter the list; they no longer own nested
 * thread rows.
 *
 * - `expanded` contains the snoozed/settled section ids.
 * - `settledShown` is how many settled threads are listed: the first page,
 *   and SIDEBAR_SETTLED_PAGE more per "show more". The section counts those the
 *   shell left out too (`settledToRead`).
 *
 * Settled threads a plugin started (code reviews) are left out of the shelf
 * and its count unless `showSettledPluginThreads`; the filter and the
 * selection still reach them. A delegated subagent's thread is listed only while it is the
 * selected one. `isListed` keeps out the threads a running plugin
 * keeps out of the list.
 *
 * With `closedFolders` (the projects whose folders are closed; null lists as above) the
 * list is grouped by project instead: the pinned threads, a folder per project with its
 * active threads, then the snoozed and settled shelves. There is no Working section. A
 * project without active threads has a folder only while it is pinned or the list is
 * filtered to it.
 */
export function buildRows(
  shell: OrchestrationShellSnapshot | null,
  expanded: ReadonlySet<string>,
  settledShown: number,
  selectedThreadId: string | null,
  filter = "",
  projectScopeIds: ReadonlyArray<string> = [],
  now = new Date().toISOString(),
  showSettledPluginThreads = false,
  isListed: (thread: OrchestrationThreadShell) => boolean = () => true,
  workingShelf = false,
  closedFolders: ReadonlySet<string> | null = null,
  projectOrder: SidebarProjectSortOrder = "manual",
  said: ReadonlyMap<string, string> = NOTHING_SAID,
): Row[] {
  if (!shell) return [];

  const projectTitleById = new Map(
    shell.projects.map((project) => [project.id as string, projectLabel(project)] as const),
  );
  const needle = filter.trim().toLowerCase();
  const words = needle.split(/\s+/);
  const mayBeListed = (thread: OrchestrationThreadShell) =>
    thread.archivedAt == null &&
    isListed(thread) &&
    (isOwnThread(thread) || thread.id === selectedThreadId) &&
    inScope(projectScopeIds, thread.projectId);
  const visibleThreads = shell.threads.filter((thread) => {
    if (!mayBeListed(thread)) return false;
    if (needle.length === 0) return true;
    const projectTitle = projectTitleById.get(thread.projectId as string) ?? thread.projectId;
    const named = `${thread.title}\n${projectTitle}`.toLowerCase();
    return words.every((word) => named.includes(word) || onBranch(thread.branch, word));
  });

  const pinned: OrchestrationThreadShell[] = [];
  const working: OrchestrationThreadShell[] = [];
  const active: OrchestrationThreadShell[] = [];
  const snoozed: OrchestrationThreadShell[] = [];
  const settled: OrchestrationThreadShell[] = [];
  for (const thread of visibleThreads) {
    // Snooze is the stronger lifecycle statement and therefore wins over a
    // settled thread, matching the web UI. The server projects settlement,
    // including auto-settle, into settledOverride.
    if (effectiveSnoozed(thread, { now })) {
      snoozed.push(thread);
    } else if (thread.settledOverride === "settled") {
      const hidden =
        thread.plugin != null &&
        !showSettledPluginThreads &&
        needle.length === 0 &&
        thread.id !== selectedThreadId;
      if (!hidden) settled.push(thread);
    } else if (closedFolders !== null && thread.pinnedAt != null) {
      pinned.push(thread);
    } else if (closedFolders === null && workingShelf && isWorking(thread)) {
      working.push(thread);
    } else {
      active.push(thread);
    }
  }

  pinned.sort(pinnedOrder);
  working.sort(workingOrder);
  active.sort(activeOrder);
  snoozed.sort(
    (left, right) =>
      timestampMs(left.snoozedUntil) - timestampMs(right.snoozedUntil) ||
      left.id.localeCompare(right.id),
  );
  settled.sort(
    (left, right) =>
      timestampMs(settledTimestamp(right)) - timestampMs(settledTimestamp(left)) ||
      left.id.localeCompare(right.id),
  );

  const rowFor = (
    thread: OrchestrationThreadShell,
    section: SidebarSection,
    folder?: string,
  ): Row => ({
    kind: "thread",
    id: thread.id,
    thread,
    section,
    projectTitle: projectTitleById.get(thread.projectId as string) ?? thread.projectId,
    timestamp: section === "settled" ? settledTimestamp(thread) : activityTimestamp(thread),
    ...(folder === undefined ? {} : { folder }),
  });

  /** Says on a group how many threads that use a lot are out of sight in it. */
  const hiding = (
    threads: ReadonlyArray<OrchestrationThreadShell>,
    shown: ReadonlyArray<OrchestrationThreadShell>,
  ): { readonly heavy?: number } => {
    const heavy = threads.filter((thread) => thread.heavyUse && !shown.includes(thread)).length;
    return heavy === 0 ? {} : { heavy };
  };

  const rows: Row[] = [];
  const searchExpanded = needle.length > 0;
  if (working.length > 0) {
    // Unlike the other shelves it starts folded, as the desktop's does.
    const sectionExpanded = searchExpanded || expanded.has(SIDEBAR_WORKING_SECTION_ID);
    const shown = sectionExpanded ? working : keepSelectedVisible([], working, selectedThreadId);
    rows.push({
      kind: "section",
      id: SIDEBAR_WORKING_SECTION_ID,
      section: "working",
      title: "Working",
      count: working.length,
      expanded: sectionExpanded,
      ...hiding(working, shown),
    });
    rows.push(...shown.map((thread) => rowFor(thread, "working")));
  }
  if (closedFolders === null) {
    rows.push(...active.map((thread) => rowFor(thread, "active")));
  } else {
    rows.push(...pinned.map((thread) => rowFor(thread, "active")));
    const byProject = Map.groupBy(active, (thread) => thread.projectId as string);
    const ordered = orderProjects(shell, projectOrder);
    const folders = projectFolders(ordered, (id) => inScope(projectScopeIds, id));
    const known = new Set(folders.flatMap(({ projectIds }) => projectIds));
    // A thread whose project the MC does not list is not lost with it.
    for (const id of byProject.keys()) {
      if (!known.has(id)) folders.push({ id, title: id, projectIds: [id], kept: false });
    }
    for (const { id, title, projectIds, kept } of folders) {
      const threads = projectIds.flatMap((project) => byProject.get(project) ?? []);
      threads.sort(workingOrder);
      if (threads.length === 0 && (searchExpanded || !(kept || projectScopeIds.length > 0)))
        continue;
      const folderExpanded =
        searchExpanded || !projectIds.some((project) => closedFolders.has(project));
      const status = resolveProjectStatus(threads, now);
      const count = threads.length;
      const shown = folderExpanded ? threads : keepSelectedVisible([], threads, selectedThreadId);
      rows.push({
        kind: "folder",
        id,
        title,
        projectIds,
        count,
        expanded: folderExpanded,
        status,
        ...hiding(threads, shown),
      });
      rows.push(...shown.map((thread) => rowFor(thread, "active", id)));
    }
  }
  if (snoozed.length > 0) {
    const sectionExpanded = searchExpanded || expanded.has(SIDEBAR_SNOOZED_SECTION_ID);
    const shown = sectionExpanded ? snoozed : keepSelectedVisible([], snoozed, selectedThreadId);
    rows.push({
      kind: "section",
      id: SIDEBAR_SNOOZED_SECTION_ID,
      section: "snoozed",
      title: "Snoozed",
      count: snoozed.length,
      expanded: sectionExpanded,
      ...hiding(snoozed, shown),
    });
    rows.push(...shown.map((thread) => rowFor(thread, "snoozed")));
  }

  const toRead = settledToRead(shell, projectScopeIds, showSettledPluginThreads, filter);
  const settledCount = toRead.reduce((sum, { count }) => sum + count, settled.length);
  if (settledCount > 0) {
    const sectionExpanded = searchExpanded || expanded.has(SIDEBAR_SETTLED_SECTION_ID);
    const preview = settled.slice(0, settledShown);
    const shown = sectionExpanded
      ? keepSelectedVisible(preview, settled, selectedThreadId)
      : keepSelectedVisible([], settled, selectedThreadId);
    rows.push({
      kind: "section",
      id: SIDEBAR_SETTLED_SECTION_ID,
      section: "settled",
      title: "Settled",
      count: settledCount,
      expanded: sectionExpanded,
      ...hiding(settled, shown),
    });
    rows.push(...shown.map((thread) => rowFor(thread, "settled")));
    const hidden = settledCount - shown.length;
    if (sectionExpanded && hidden > 0) {
      rows.push({
        kind: "more",
        id: SIDEBAR_SETTLED_SECTION_ID,
        section: "settled",
        hiddenCount: hidden,
      });
    }
  }
  if (said.size === 0) return rows;
  const named = new Set(visibleThreads);
  const found = shell.threads.filter(
    (thread) => said.has(thread.id) && !named.has(thread) && mayBeListed(thread),
  );
  if (found.length === 0) return rows;
  // As the MC lists them: the thread that changed last first.
  const order = new Map([...said.keys()].map((id, at) => [id, at] as const));
  found.sort((left, right) => order.get(left.id)! - order.get(right.id)!);
  rows.push({
    kind: "section",
    id: SIDEBAR_MESSAGES_SECTION_ID,
    section: "messages",
    title: "In messages",
    count: found.length,
    expanded: true,
  });
  rows.push(
    ...found.map((thread) => ({ ...rowFor(thread, "messages"), said: said.get(thread.id)! })),
  );
  return rows;
}

/** The sections whose threads are cards: the ones a user works from. */
export const cardSection = (section: SidebarSection): boolean =>
  section === "active" || section === "working";

/** Whether a thread is drawn as a card; one in a project's folder is a single line. */
export const isCard = (row: { readonly section: SidebarSection; readonly folder?: string }) =>
  row.folder === undefined && cardSection(row.section);

/** Active thread cards use two content lines (title, then project and branch) plus a gap. */
export function rowHeight(row: Row): number {
  return row.kind === "thread" && isCard(row) ? 3 : 1;
}
