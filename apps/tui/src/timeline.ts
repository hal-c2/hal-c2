import type {
  OrchestrationCheckpointSummary,
  OrchestrationMessage,
  OrchestrationThread,
} from "@hal-c2/contracts";
import type { OtherStop, TuiThreadExtras } from "./orchestrationV2Adapter.ts";
import { splitTurns, type TurnItem } from "./turnFolds.ts";
import { deriveWorkLogEntries, type WorkLogEntry } from "./worklog.ts";

// Build the conversation timeline the way the web UI does: messages interleaved
// with the derived work log, then collapsed at two levels.
//   1. CONSECUTIVE tool calls collapse into one "work" group that shows its most
//      recent entry plus a "+N previous tool calls" expander (per-group).
//   2. Every SETTLED turn folds its commentary + tool work behind a single
//      "Worked for <duration>" row, leaving only the final assistant message
//      visible (turnFolds.ts: a steer splits the work); the latest unsettled
//      (running) turn stays fully expanded so its work streams live.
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

/** A mark that the thread's history was handed to the turn's agent. */
const isHandoff = (entry: WorkLogEntry | null | undefined): boolean =>
  entry?.item?.type === "handoff";

/** What stands on its own row among the work, never in a group with it. */
const standsAlone = (entry: WorkLogEntry | null | undefined): boolean =>
  isAnsweredQuestion(entry) || isHandoff(entry);

/** A subagent still at work, whose card stays in view until it ends. */
const isWorkingSubagent = (entry: WorkLogEntry | null): boolean =>
  entry?.item?.type === "subagent" &&
  (entry.item.status === "pending" ||
    entry.item.status === "running" ||
    entry.item.status === "waiting");

/** A reply a steer cut off mid-way (the adapter marks it); it is folded, never the answer. */
const isCutOff = (message: OrchestrationMessage | null): boolean =>
  message !== null && (message as { cutOff?: boolean }).cutOff === true;

const writtenBy = (message: OrchestrationMessage): TurnItem["by"] => {
  if (message.role !== "user") return message.role === "assistant" ? "agent" : "work";
  const intent = (message as { intent?: string }).intent;
  return intent === "steer" || intent === "promoted_queued_to_steer" ? "steer" : "user";
};

interface OrderedItem extends TurnItem {
  readonly createdAt: string;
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

const isCompaction = (entry: WorkLogEntry | null | undefined): boolean =>
  entry?.item?.type === "compaction";

/** One the MC started for an idle thread is all its turn did: there is nothing to fold it into. */
const isIdleCompaction = (entry: WorkLogEntry): boolean =>
  (entry.item as { readonly ofIdleThread?: boolean } | undefined)?.ofIdleThread === true;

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
  /** The row's id: the turn's, and for the work after a steer the steer's as well. */
  readonly id: string;
  readonly turnId: string;
  readonly label: string;
  readonly hiddenIds: ReadonlySet<string>;
  readonly hiddenRows: ReadonlyArray<FoldableRow>;
  readonly compacted?: string;
  readonly missing: number;
}

/**
 * The folds of the settled turns, by the item each stands before. A turn's first fold says
 * how the turn ended and how long all of it took; one after a steer, how long the work went
 * on for from there.
 */
function deriveTurnFolds(
  ordered: ReadonlyArray<OrderedItem>,
  latestTurn: LatestTurn,
  partial: PartialTurn | null,
): Map<string, TurnFold> {
  const unsettled = unsettledTurnId(latestTurn);
  const folds = new Map<string, TurnFold>();
  for (const turn of splitTurns(ordered, partial?.turnId ?? null).values()) {
    const { turnId, segments } = turn;
    if (turnId === unsettled) continue;
    if (segments.some(({ items }) => items.some((item) => item.message?.streaming))) continue;
    const missing = partial?.turnId === turnId ? partial : null;
    const latest = latestTurn?.turnId === turnId ? latestTurn : null;
    const last = segments.findLast(({ items }) => items.length > 0)?.items.at(-1);
    // Where the last item loaded ended; the answer can go on being written after it.
    const lastEnd = last ? (last.message ? last.message.updatedAt : last.createdAt) : null;
    const answerEnd = turn.answer?.message?.updatedAt ?? null;
    const workedUntil = lastEnd === null ? answerEnd : maxIso(answerEnd, lastEnd);

    let labelled = false;
    segments.forEach((segment, index) => {
      const unloaded = index === 0 ? (missing?.missing ?? 0) : 0;
      if (segment.hidden.length === 0 && !(index === 0 && missing)) return;
      let label: string;
      if (labelled && segment.steer) {
        const until =
          segments[index + 1]?.steer?.createdAt ?? latest?.completedAt ?? workedUntil ?? null;
        const elapsed = until && computeElapsedMs(segment.steer.createdAt, until);
        label =
          typeof elapsed === "number" ? `Continued for ${formatDuration(elapsed)}` : "Continued";
      } else {
        label = settledLabel(
          latest,
          // The first item loaded of a turn is not always the first one it ran.
          missing?.startedAt ??
            turn.startedBy?.createdAt ??
            segments[0]!.items[0]?.createdAt ??
            null,
          workedUntil,
        );
      }
      labelled = true;
      const compacted = segment.hidden.findLast((item) => isCompaction(item.entry))?.entry?.label;
      folds.set(segment.anchorId, {
        id: index === 0 ? `turn-fold:${turnId}` : `turn-fold:${turnId}:${segment.steer?.id}`,
        turnId,
        label,
        hiddenIds: new Set(segment.hidden.map((item) => item.id)),
        hiddenRows: groupRows(segment.hidden),
        ...(compacted ? { compacted } : {}),
        missing: unloaded,
      });
    });
  }
  return folds;
}

/** How a settled turn ended and how long it took; `latest` is it when it is the last one. */
function settledLabel(latest: LatestTurn, from: string | null, until: string | null): string {
  const interrupted = latest?.state === "interrupted";
  const elapsedMs =
    latest?.startedAt && latest.completedAt
      ? computeElapsedMs(latest.startedAt, latest.completedAt)
      : // A turn stopped before it started has no duration.
        interrupted || from === null || until === null
        ? null
        : computeElapsedMs(from, until);
  const duration = elapsedMs !== null ? formatDuration(elapsedMs) : null;
  if (interrupted) {
    // A run the MC cut off at a restart or shutdown was not stopped by the user.
    const { cutOffBy, stoppedBy, stopReason } = latest as {
      cutOffBy?: string;
    } & Partial<OtherStop>;
    if (cutOffBy) return cutOffBy === "shutdown" ? "Server shut down" : "Server restarted";
    const after = duration ? `after ${duration}` : "this response";
    const stopped =
      stoppedBy === "provider"
        ? `Stopped by the provider${duration ? ` ${after}` : ""}`
        : `${stoppedBy === "agent" ? "An agent" : "You"} stopped ${after}`;
    return stopReason ? `${stopped}: ${stopReason}` : stopped;
  }
  if (latest?.state === "error") return duration ? `Failed after ${duration}` : "Failed";
  return duration ? `Worked for ${duration}` : "Worked";
}

/** A handoff the MC gave its message's place (`aboveMessageId`) stands right above that message. */
function handoffsInPlace(ordered: OrderedItem[]): OrderedItem[] {
  const above = new Map<string, OrderedItem>();
  for (const item of ordered) {
    const messageId =
      item.by === "handoff" &&
      (item.entry?.item as { aboveMessageId?: string } | undefined)?.aboveMessageId;
    if (messageId) above.set(messageId, item);
  }
  if (above.size === 0) return ordered;
  const placed = new Set(
    ordered.flatMap(({ id, message }) => (message && above.has(id) ? [above.get(id)!] : [])),
  );
  return ordered.flatMap((item) => {
    if (placed.has(item)) return [];
    const handoff = item.message ? above.get(item.id) : undefined;
    return handoff ? [handoff, item] : [item];
  });
}

/**
 * Interleave messages and work-log entries by createdAt (a queued message by when it
 * went out: what ran while it waited stands before it), group consecutive tool
 * calls, and fold settled turns behind a "Worked for <duration>" row, split at each
 * steer. Stable: on a timestamp tie, messages sort before work entries.
 */
export function deriveTimelineEntries(
  messages: ReadonlyArray<OrchestrationMessage>,
  activities: OrchestrationThread["activities"],
  latestTurn: LatestTurn = null,
  partial: PartialTurn | null = null,
): TimelineRow[] {
  const ordered = handoffsInPlace(
    [
      ...messages.map((message): OrderedItem => ({
        id: message.id,
        createdAt: (message as { readonly wentOutAt?: string }).wentOutAt ?? message.createdAt,
        turnId: message.turnId,
        by: writtenBy(message),
        stays: false,
        message,
        entry: null,
      })),
      ...deriveWorkLogEntries(activities).map((entry): OrderedItem => ({
        id: entry.id,
        createdAt: entry.createdAt,
        turnId: entry.turnId,
        by: isHandoff(entry) ? "handoff" : "work",
        // Why a turn failed, and what an extension told the user, stay in view after it
        // settles; the rest of its work folds.
        // What the user answered stays too: it was settled, not worked on.
        stays:
          entry.tone === "error" ||
          isStandaloneNotice(entry) ||
          isAnsweredQuestion(entry) ||
          isIdleCompaction(entry) ||
          isWorkingSubagent(entry),
        message: null,
        entry,
      })),
      // Stable sort: equal timestamps keep messages (added first) before work entries.
    ].sort((a, b) => a.createdAt.localeCompare(b.createdAt)),
  );

  const folds = deriveTurnFolds(
    ordered.filter((item) => !isCutOff(item.message)),
    latestTurn,
    partial,
  );
  const running =
    partial && ![...folds.values()].some((fold) => fold.turnId === partial.turnId)
      ? ordered.find(
          (item) =>
            item.turnId === partial.turnId &&
            item.by !== "handoff" &&
            item.message?.role !== "user",
        )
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
        id: fold.id,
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
      if (!next?.entry || collapsed.has(next.id)) break;
      // The next fold's row stands before its item; this item's own is drawn already.
      if (cursor > index && folds.has(next.id)) break;
      if (isStandaloneNotice(next.entry)) break;
      const alone = standsAlone(next.entry) || standsAlone(group[0]);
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
