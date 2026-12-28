import type {
  OrchestrationCheckpointSummary,
  OrchestrationMessage,
  OrchestrationThread,
} from "@hal-c2/contracts";
import type { TuiThreadExtras } from "./orchestrationV2Adapter.ts";
import { deriveWorkLogEntries, type WorkLogEntry } from "./worklog.ts";

// Build the conversation timeline the way the web UI does: messages interleaved
// with the derived work log, then collapsed at two levels.
//   1. CONSECUTIVE tool calls collapse into one "work" group that shows its most
//      recent entry plus a "+N previous tool calls" expander (per-group).
//   2. Every SETTLED turn folds its commentary + tool work behind a single
//      "Worked for <duration>" row, leaving only the final assistant message
//      visible; the latest unsettled (running) turn stays fully expanded so its
//      work streams live.
// Plus the changed-files + working-indicator helpers. All pure, so the ordering
// and folding are unit-tested without a renderer.

/** Most-recent work-log entries shown per group before "+N previous tool calls". */
export const MAX_VISIBLE_WORK_LOG_ENTRIES = 1;

/** Rows that can live both at top level and inside a collapsed turn fold. */
export type FoldableRow =
  | {
      readonly kind: "message";
      readonly id: string;
      readonly createdAt: string;
      readonly message: OrchestrationMessage;
    }
  | {
      readonly kind: "work";
      readonly id: string;
      readonly createdAt: string;
      readonly groupedEntries: ReadonlyArray<WorkLogEntry>;
    };

export type TimelineRow =
  | FoldableRow
  | {
      readonly kind: "notice";
      readonly id: string;
      readonly createdAt: string;
      readonly entry: WorkLogEntry;
    }
  | {
      readonly kind: "turn-fold";
      readonly id: string;
      readonly turnId: string;
      readonly createdAt: string;
      readonly label: string;
      readonly hiddenRows: ReadonlyArray<FoldableRow>;
      /** The last context compaction folded away, which the folded turn still says, once. */
      readonly compacted?: string;
      /** Items of the turn that are not loaded; they come before the hidden rows. */
      readonly missing: number;
    }
  | {
      /** Where a turn that still runs is loaded from, with how much of it is not. */
      readonly kind: "missing";
      readonly id: string;
      readonly createdAt: string;
      readonly missing: number;
    };

type LatestTurn = OrchestrationThread["latestTurn"];

/** The turn the loaded history starts inside: its last items are loaded, `missing` are not. */
export interface PartialTurn {
  readonly turnId: string;
  readonly missing: number;
  readonly startedAt: string | null;
}

/**
 * An agent extension's notification (the MC marks it `origin: "extension"`): it stands
 * on its own, with every line, where other notices are progress a work group counts.
 */
export const isStandaloneNotice = (entry: WorkLogEntry | null): boolean =>
  entry?.item?.type === "system_notice" && entry.item.origin === "extension";

/** A question the user answered: what was settled, not work the turn did, so it stands on its own. */
export const isAnsweredQuestion = (entry: WorkLogEntry | null | undefined): boolean =>
  entry?.item?.type === "user_input_request" && Boolean(entry.item.questionAnswer);

/** A subagent still at work, whose card stays in view until it ends. */
const isWorkingSubagent = (entry: WorkLogEntry | null): boolean =>
  entry?.item?.type === "subagent" &&
  (entry.item.status === "pending" ||
    entry.item.status === "running" ||
    entry.item.status === "waiting");

/** A reply a steer cut off mid-way (the adapter marks it); it is folded, never the answer. */
const isCutOff = (message: OrchestrationMessage | null): boolean =>
  message !== null && (message as { cutOff?: boolean }).cutOff === true;

interface OrderedItem {
  readonly id: string;
  readonly createdAt: string;
  readonly turnId: string | null;
  readonly message: OrchestrationMessage | null;
  readonly entry: WorkLogEntry | null;
}

/**
 * Elapsed label, the web's formatDuration: milliseconds under a second, tenths
 * under ten seconds, then hours, minutes and seconds, leaving out empty steps.
 */
export function formatDuration(durationMs: number): string {
  if (!Number.isFinite(durationMs) || durationMs < 0) return "0ms";
  if (durationMs < 1_000) return `${Math.max(1, Math.round(durationMs))}ms`;
  if (durationMs < 10_000) {
    const tenths = Math.round(durationMs / 100) / 10;
    // A whole number of seconds drops the trailing zero ("7s", not "7.0s").
    return tenths >= 10 ? "10s" : `${tenths}s`;
  }
  // A time that rounds up to a minute reads as one ("1m", never "60s": upstream #20299).
  if (durationMs < 59_500) return `${Math.round(durationMs / 1_000)}s`;
  const totalSeconds = Math.round(durationMs / 1_000);
  const hours = Math.floor(totalSeconds / 3_600);
  const minutes = Math.floor((totalSeconds % 3_600) / 60);
  const seconds = totalSeconds % 60;
  return [hours > 0 && `${hours}h`, minutes > 0 && `${minutes}m`, seconds > 0 && `${seconds}s`]
    .filter(Boolean)
    .join(" ");
}

function computeElapsedMs(startIso: string, endIso: string): number | null {
  const start = Date.parse(startIso);
  const end = Date.parse(endIso);
  if (!Number.isFinite(start) || !Number.isFinite(end)) return null;
  return Math.max(0, end - start);
}

function maxIso(a: string | null, b: string): string {
  if (a === null) return b;
  const aMs = Date.parse(a);
  const bMs = Date.parse(b);
  if (!Number.isFinite(aMs)) return b;
  if (!Number.isFinite(bMs)) return a;
  return bMs > aMs ? b : a;
}

/** The latest turn is unsettled while it is still running or hasn't recorded a completion. */
function unsettledTurnId(latestTurn: LatestTurn): string | null {
  if (!latestTurn) return null;
  const settled = latestTurn.completedAt !== null && latestTurn.state !== "running";
  return settled ? null : latestTurn.turnId;
}

/** The last assistant message of each turn (keyed by turnId, or by position for null-turn replies). */
function terminalAssistantMessageIds(ordered: ReadonlyArray<OrderedItem>): Set<string> {
  const lastByResponseKey = new Map<string, string>();
  let nullTurnIndex = 0;
  for (const item of ordered) {
    if (!item.message) continue;
    if (item.message.role === "user") {
      nullTurnIndex += 1;
      continue;
    }
    if (item.message.role !== "assistant") continue;
    const key = item.turnId ? `turn:${item.turnId}` : `unkeyed:${nullTurnIndex}`;
    lastByResponseKey.set(key, item.message.id);
  }
  return new Set(lastByResponseKey.values());
}

const isCompaction = (entry: WorkLogEntry | null | undefined): boolean =>
  entry?.item?.type === "compaction";

/**
 * Group a contiguous run of ordered items into rows, merging consecutive work entries.
 * A context compaction is no tool call: it stands alone, where it happened.
 */
function groupRows(items: ReadonlyArray<OrderedItem>): FoldableRow[] {
  const rows: FoldableRow[] = [];
  let index = 0;
  while (index < items.length) {
    const item = items[index];
    if (!item) {
      index += 1;
      continue;
    }
    if (item.message) {
      rows.push({ kind: "message", id: item.id, createdAt: item.createdAt, message: item.message });
      index += 1;
      continue;
    }
    const group: WorkLogEntry[] = [];
    let cursor = index;
    while (cursor < items.length && items[cursor]?.entry) {
      const entry = items[cursor]?.entry;
      if (group.length > 0 && (isCompaction(entry) || isCompaction(group[0]))) break;
      if (entry) group.push(entry);
      cursor += 1;
    }
    const first = group[0];
    if (first)
      rows.push({ kind: "work", id: first.id, createdAt: first.createdAt, groupedEntries: group });
    index = cursor;
  }
  return rows;
}

interface TurnFold {
  readonly turnId: string;
  readonly label: string;
  readonly hiddenIds: ReadonlySet<string>;
  readonly hiddenRows: ReadonlyArray<FoldableRow>;
  readonly compacted?: string;
  readonly missing: number;
}

/**
 * For each settled turn, fold everything but its terminal assistant message
 * behind a "Worked for <duration>" row anchored at the turn's first entry.
 */
function deriveTurnFolds(
  ordered: ReadonlyArray<OrderedItem>,
  latestTurn: LatestTurn,
  partial: PartialTurn | null,
): Map<string, TurnFold> {
  const terminalIds = terminalAssistantMessageIds(ordered);
  const unsettled = unsettledTurnId(latestTurn);

  interface Group {
    items: OrderedItem[];
    startBoundary: string | null;
    terminalId: string | null;
    hasStreaming: boolean;
  }
  const groups = new Map<string, Group>();
  let pendingUserBoundary: string | null = null;
  for (const item of ordered) {
    if (item.message?.role === "user") {
      pendingUserBoundary = item.createdAt;
      continue;
    }
    if (!item.turnId) continue;
    let group = groups.get(item.turnId);
    if (!group) {
      group = {
        items: [],
        startBoundary: pendingUserBoundary,
        terminalId: null,
        hasStreaming: false,
      };
      pendingUserBoundary = null;
      groups.set(item.turnId, group);
    }
    group.items.push(item);
    if (item.message) {
      if (terminalIds.has(item.message.id)) group.terminalId = item.message.id;
      if (item.message.streaming) group.hasStreaming = true;
    }
  }

  const folds = new Map<string, TurnFold>();
  for (const [turnId, group] of groups) {
    if (turnId === unsettled || group.hasStreaming) continue;
    // Why a turn failed, what an extension told the user and what the user answered stay in
    // view after it settles; the rest of its work folds.
    const hidden = group.items.filter(
      (item) =>
        item.message?.id !== group.terminalId &&
        item.entry?.tone !== "error" &&
        !isStandaloneNotice(item.entry) &&
        !isAnsweredQuestion(item.entry) &&
        !isWorkingSubagent(item.entry),
    );
    const missing = partial?.turnId === turnId ? partial : null;
    if (hidden.length === 0 && !missing) continue;
    const first = group.items[0];
    const last = group.items.at(-1);
    if (!first || !last) continue;

    const lastEnd = last.message ? last.message.updatedAt : last.createdAt;
    const terminalUpdatedAt =
      group.items.find((item) => item.message?.id === group.terminalId)?.message?.updatedAt ?? null;
    const interrupted = latestTurn?.turnId === turnId && latestTurn.state === "interrupted";
    const failed = latestTurn?.turnId === turnId && latestTurn.state === "error";
    const elapsedMs =
      latestTurn?.turnId === turnId && latestTurn.startedAt && latestTurn.completedAt
        ? computeElapsedMs(latestTurn.startedAt, latestTurn.completedAt)
        : interrupted
          ? // A turn stopped before it started has no duration.
            null
          : computeElapsedMs(
              // The first item loaded of a turn is not always the first one it ran.
              missing?.startedAt ?? group.startBoundary ?? first.createdAt,
              maxIso(terminalUpdatedAt, lastEnd),
            );
    const duration = elapsedMs !== null ? formatDuration(elapsedMs) : null;
    // A run the MC cut off at a restart or shutdown was not stopped by the user.
    const cutOffBy = interrupted ? (latestTurn as { cutOffBy?: string }).cutOffBy : undefined;
    const label = cutOffBy
      ? cutOffBy === "shutdown"
        ? "Server shut down"
        : "Server restarted"
      : interrupted
        ? duration
          ? `You stopped after ${duration}`
          : "You stopped this response"
        : failed
          ? duration
            ? `Failed after ${duration}`
            : "Failed"
          : duration
            ? `Worked for ${duration}`
            : "Worked";

    const compacted = hidden.findLast((item) => isCompaction(item.entry))?.entry?.label;
    folds.set(first.id, {
      turnId,
      label,
      hiddenIds: new Set(hidden.map((item) => item.id)),
      hiddenRows: groupRows(hidden),
      ...(compacted ? { compacted } : {}),
      missing: missing?.missing ?? 0,
    });
  }
  return folds;
}

/**
 * Interleave messages and work-log entries by createdAt (a queued message by when it
 * went out: what ran while it waited stands before it), group consecutive tool
 * calls, and fold settled turns behind a "Worked for <duration>" row. Stable: on
 * a timestamp tie, messages sort before work entries.
 */
export function deriveTimelineEntries(
  messages: ReadonlyArray<OrchestrationMessage>,
  activities: OrchestrationThread["activities"],
  latestTurn: LatestTurn = null,
  partial: PartialTurn | null = null,
): TimelineRow[] {
  const ordered: OrderedItem[] = [
    ...messages.map((message): OrderedItem => ({
      id: message.id,
      createdAt: (message as { readonly wentOutAt?: string }).wentOutAt ?? message.createdAt,
      turnId: message.turnId,
      message,
      entry: null,
    })),
    ...deriveWorkLogEntries(activities).map((entry): OrderedItem => ({
      id: entry.id,
      createdAt: entry.createdAt,
      turnId: entry.turnId,
      message: null,
      entry,
    })),
  ];
  // Stable sort: equal timestamps keep messages (added first) before work entries.
  ordered.sort((a, b) => a.createdAt.localeCompare(b.createdAt));

  const folds = deriveTurnFolds(
    ordered.filter((item) => !isCutOff(item.message)),
    latestTurn,
    partial,
  );
  const running =
    partial && ![...folds.values()].some((fold) => fold.turnId === partial.turnId)
      ? ordered.find((item) => item.turnId === partial.turnId && item.message?.role !== "user")
      : undefined;
  const collapsed = new Set<string>();
  for (const fold of folds.values()) {
    for (const id of fold.hiddenIds) collapsed.add(id);
  }

  const rows: TimelineRow[] = [];
  let index = 0;
  while (index < ordered.length) {
    const item = ordered[index];
    if (!item) {
      index += 1;
      continue;
    }
    if (partial && item === running) {
      rows.push({
        kind: "missing",
        id: `missing:${partial.turnId}`,
        createdAt: item.createdAt,
        missing: partial.missing,
      });
    }
    const fold = folds.get(item.id);
    if (fold) {
      rows.push({
        kind: "turn-fold",
        id: `turn-fold:${fold.turnId}`,
        turnId: fold.turnId,
        createdAt: item.createdAt,
        label: fold.label,
        hiddenRows: fold.hiddenRows,
        ...(fold.compacted ? { compacted: fold.compacted } : {}),
        missing: fold.missing,
      });
    }
    if (collapsed.has(item.id)) {
      index += 1;
      continue;
    }
    if (item.message && isCutOff(item.message)) {
      rows.push({
        kind: "turn-fold",
        id: `cut-off:${item.id}`,
        turnId: `cut-off:${item.id}`,
        createdAt: item.createdAt,
        label: "Cut off by a steer",
        hiddenRows: [
          { kind: "message", id: item.id, createdAt: item.createdAt, message: item.message },
        ],
        missing: 0,
      });
      index += 1;
      continue;
    }
    if (item.message) {
      rows.push({ kind: "message", id: item.id, createdAt: item.createdAt, message: item.message });
      index += 1;
      continue;
    }
    if (item.entry && isStandaloneNotice(item.entry)) {
      rows.push({ kind: "notice", id: item.id, createdAt: item.createdAt, entry: item.entry });
      index += 1;
      continue;
    }
    // Gather consecutive, non-collapsed work entries into one group.
    const group: WorkLogEntry[] = [];
    let cursor = index;
    while (cursor < ordered.length) {
      const next = ordered[cursor];
      if (!next?.entry || collapsed.has(next.id) || folds.has(next.id)) break;
      if (isStandaloneNotice(next.entry)) break;
      const alone = isAnsweredQuestion(next.entry) || isAnsweredQuestion(group[0]);
      if (group.length > 0 && alone) break;
      group.push(next.entry);
      cursor += 1;
    }
    const first = group[0];
    if (first) {
      rows.push({ kind: "work", id: first.id, createdAt: first.createdAt, groupedEntries: group });
      index = cursor;
    } else {
      index += 1;
    }
  }
  return rows;
}

// ── Working indicator ────────────────────────────────────────────────────────

export function isWorking(detail: OrchestrationThread): boolean {
  return detail.session?.status === "running" || detail.latestTurn?.state === "running";
}

/**
 * When the working timer counts from: when the agent began the turn, or the
 * message that asked for it while the agent's session is still starting
 * (deriveActiveWorkStartedAt), so the timer does not blink out meanwhile. Not
 * the message once begun: a queued message keeps the time it was queued. Work a
 * wake or the agent's own message goes on with counts from its first run.
 */
export function workingStartedAt(detail: OrchestrationThread): string | null {
  const since = (detail as OrchestrationThread & TuiThreadExtras).workingSince;
  if (since) return since;
  const turn = detail.latestTurn;
  return turn?.startedAt ?? turn?.requestedAt ?? null;
}

/** Whole seconds elapsed since the active turn started, or null if unknown. */
export function workingElapsedSeconds(startedAt: string | null, nowMs: number): number | null {
  if (!startedAt) return null;
  const started = Date.parse(startedAt);
  if (Number.isNaN(started)) return null;
  return Math.max(0, Math.floor((nowMs - started) / 1000));
}

/** The working timer's time: whole seconds under a minute, then as `formatDuration`. */
export function formatWorkingTimer(elapsedSeconds: number): string {
  return elapsedSeconds < 60 ? `${elapsedSeconds}s` : formatDuration(elapsedSeconds * 1000);
}

// ── Changed files ────────────────────────────────────────────────────────────

/**
 * A diff count compactly: 940, 8.5k, 999k, 1m, 1b. A count that rounds up
 * to the next unit reads in that unit, never "1000k" or "1000m".
 */
export function formatDiffCount(value: number): string {
  if (!Number.isFinite(value) || value < 0) return "0";
  if (value < 1_000) return `${Math.round(value)}`;
  if (value < 10_000) return `${(value / 1_000).toFixed(1).replace(/\.0$/, "")}k`;
  if (value < 999_500) return `${Math.round(value / 1_000)}k`;
  if (value < 10_000_000) return `${(value / 1_000_000).toFixed(1).replace(/\.0$/, "")}m`;
  if (value < 999_500_000) return `${Math.round(value / 1_000_000)}m`;
  return `${(value / 1_000_000_000).toFixed(1).replace(/\.0$/, "")}b`;
}

/**
 * Checkpoints ordered newest-first, for the revert picker. Only ones that
 * count as diff turns are revertable by turn count; a checkpoint with no
 * diff turn carries count 0, which would name the baseline instead.
 */
export function revertableCheckpoints(
  checkpoints: OrchestrationThread["checkpoints"],
): OrchestrationCheckpointSummary[] {
  return checkpoints
    .filter((checkpoint) => checkpoint.checkpointTurnCount > 0)
    .sort((a, b) => b.completedAt.localeCompare(a.completedAt));
}

/**
 * Latest checkpoint (with at least one file) per assistant message id, so the
 * conversation can render a "Changed files" summary under the message that
 * produced them — mirroring the web timeline.
 */
export function changedFilesByMessage(
  checkpoints: OrchestrationThread["checkpoints"],
): Map<string, OrchestrationCheckpointSummary> {
  const byMessage = new Map<string, OrchestrationCheckpointSummary>();
  const ordered = [...checkpoints].sort((a, b) => a.completedAt.localeCompare(b.completedAt));
  for (const checkpoint of ordered) {
    if (!checkpoint.assistantMessageId || checkpoint.files.length === 0) continue;
    byMessage.set(checkpoint.assistantMessageId, checkpoint);
  }
  return byMessage;
}
