import type {
  OrchestrationV2TurnItem,
  MermaidRenderResult,
  OrchestrationCheckpointSummary,
  OrchestrationThread,
  OrchestrationThreadActivity,
  TimestampFormat,
} from "@hal-c2/contracts";

import { splitCitations, type CitedPlace } from "../citation.ts";
import {
  type ChildRequestKind,
  drawnMessageText,
  type TuiMessageIntent,
  type TuiQueuedMessage,
  type TuiThreadExtras,
  type TuiThreadShell,
  NOTICE_HINTS,
  noticeHint,
  type TuiSubagent,
} from "../orchestrationV2Adapter.ts";
import { awaitedWorkers, type TuiBackgroundTask, workedMs } from "../subagents.ts";
import { checkpointFileTotals } from "@hal-c2/client-runtime/state/thread-checkpoints";
import { type Burst, burstAt } from "../messageBursts.ts";
import { sentByOther } from "../sentByOthers.ts";
import { shouldCollapseUserMessage } from "@hal-c2/shared/chatMessages";
import { replaceComposerContextReferences } from "@hal-c2/shared/composerContextReferences";

import {
  holdingBackgroundWork,
  type PendingBackgroundWorkTask,
} from "@hal-c2/shared/orchestrationV2PendingBackgroundWork";
import { CHAT_CONTENT_MAX_WIDTH } from "../layout.ts";
import { deriveContextWindow, formatContextWindow } from "../contextWindow.ts";
import { goalControls, goalUsage } from "../goal.ts";
import { buildFileTree, collectDirPaths, flattenFileTree } from "../fileTree.ts";
import type { CommandOutput } from "../commandOutput.ts";
import { interactionModeLabel } from "../controls.ts";
import { clip, oneLine, plainLines, startOf, wrapCells } from "../format.ts";
import { readThreadId } from "../halC2Tools.ts";
import { runnableShellCommand } from "../shellRun.ts";
import {
  formatChatTimestampTooltip,
  formatDayAwareTimestamp,
  formatUpcomingTimestamp,
  timeZoneName,
} from "../timestampFormat.ts";
import { pathLine } from "../controlCharacters.ts";
import { fileGlyph, fileTypeColor, STATUS_ICONS, TOOL_ICONS } from "../icons.ts";
import { latestActionableProposedPlan } from "../proposedPlan.ts";
import { AGENT_STATES } from "../agentStates.ts";
import { approvalTitle, describeApproval, type PendingApproval } from "../approvals.ts";
import {
  ansi,
  type Palette,
  relativeTime,
  resolveThreadStatus,
  sessionStatusColor,
  WOKE,
} from "../theme.ts";
import {
  changedFilesByMessage,
  deriveTimelineEntries,
  formatDiffCount,
  type FoldableRow,
  formatWorkingTimer,
  isWorking,
  MAX_VISIBLE_WORK_LOG_ENTRIES,
  type PartialTurn,
  type TimelineRow,
  workingElapsedSeconds,
  workingStartedAt,
} from "../timeline.ts";
import { mayNameCommit } from "../commitLinks.ts";
import { parseMergeRequestChangesLink } from "../mergeRequestLinks.ts";
import { parseThreadLink } from "../threadLinks.ts";
import { firstSentence } from "../thoughtPreview.ts";
import { type ThoughtBox, thoughtBox, thoughtOf } from "./thoughtBox.ts";
import { linkifyTimelineUrls } from "../timelineLinks.ts";
import {
  callFailed,
  commandDisplayText,
  commandScript,
  summarizeToolCalls,
  workspaceRelative,
} from "../toolSummary.ts";
import { openedImages, toolImages } from "./toolImages.ts";
import {
  workLogIcon,
  workLogLabel,
  workLogPreview,
  workLogStatusKind,
  workLogStatusLabel,
  type WorkLogEntry,
} from "../worklog.ts";
import type { AttachmentPreview, AttachmentPreviews } from "./attachmentPreviews.ts";
import type { AutomationTitles } from "./automationTitles.ts";
import type { OutgoingRow } from "./composerState.ts";
import { otherActions, otherHeader, partsWidth, titleOfSender } from "./othersMessage.ts";
import type { TextChunk } from "@opentui/core";
import { tableToCsv, tableToMarkdown } from "../markdownTable.ts";
import { agentTitle, displayTitle } from "./agentsState.ts";
import { threadKey } from "./sidebarState.ts";
import {
  chunk,
  sliceChunks,
  markdownBlockLines,
  type MarkdownLine,
  type CodeColouring,
  findQuote,
  highlightSpan,
  withLinkLabels,
  type LinkLabels,
  plainText,
  styled,
  type StyledText,
} from "./styledText.ts";
import { drawnLabel, proseChunks, readsRtl } from "./textDirection.ts";
import { callDetailRows, callInputRows } from "./callInput.ts";
import { compactingLabel, HANDOFF_PENDING, IDLE_COMPACTING } from "../timelineMarks.ts";
import { inItsLanguage, outputRows } from "./outputRows.ts";
import { quoteLines, quoteWidth } from "./quoteLines.ts";
import {
  fileCard,
  isCard,
  placeSent,
  SENDING,
  type SentAttachment,
  sentGlyph,
  sentName,
} from "./sentAttachments.ts";
import { findMatch, wrappedRow } from "./findText.ts";
import {
  CLEAR_GOAL,
  DEFAULT_KEY_NAMES,
  keyed,
  keyPair,
  type KeyNameOf,
  RESUME_GOAL,
} from "../keymap.ts";

// The conversation as published under `timeline` (port of MessagesTimeline):
// every row pre-styled, with the action a click dispatches, so the Timeline
// brick is a Repeater over items and lines.

/** Rows mounted at once; older rows sit behind "▴ N earlier entries". */
export const TIMELINE_WINDOW_SIZE = 80;
/** Rows a collapsed long user message keeps. */
export const COLLAPSED_USER_MESSAGE_ROWS = 8;
const CHANGED_FILES_ROW_CAP = 40;

export function resolveTimelineWindow(
  rowCount: number,
  requestedEnd: number | null,
): { readonly start: number; readonly end: number } {
  const end = Math.min(rowCount, Math.max(0, requestedEnd ?? rowCount));
  return { start: Math.max(0, end - TIMELINE_WINDOW_SIZE), end };
}

/** View state the host keeps per thread for the timeline. */
export interface TimelineView {
  /** Work groups the user flipped from how they start (a stopped turn's start open). */
  readonly expandedGroups: ReadonlySet<string>;
  /** Turn folds the user flipped from how they start (folded, or open for `openTurns`). */
  readonly expandedFolds: ReadonlySet<string>;
  readonly expandedMessages: ReadonlySet<string>;
  /** Commands opened into their output, by turn item id. */
  readonly openCommands: ReadonlySet<string>;
  /** Reasoning opened into its words, by turn item id. */
  readonly openThoughts: ReadonlySet<string>;
  /** Collapsed changed-files folders, keyed by checkpoint turn count. */
  readonly collapsedDirs: ReadonlyMap<number, ReadonlySet<string>>;
  /** End of the mounted window; null follows the latest row. */
  readonly windowEnd: number | null;
  /** Mermaid diagrams shown as their source, as `<message id>:diagram:<n>`. */
  readonly diagramSources: ReadonlySet<string>;
  /** Code blocks with line wrap off, their long lines cut at the edge, as `<message id>:code:<n>`. */
  readonly unwrappedCode: ReadonlySet<string>;
  /** How far each unwrapped code block is panned sideways, in cells, by the same key. */
  readonly codeOffsets: ReadonlyMap<string, number>;
  /** The code block the keyboard's wrap and pan keys act on; none: the last one with a wide line. */
  readonly codeFocus: string | null;
}

export const EMPTY_TIMELINE_VIEW: TimelineView = {
  diagramSources: new Set(),
  unwrappedCode: new Set(),
  codeOffsets: new Map(),
  codeFocus: null,
  expandedGroups: new Set(),
  expandedFolds: new Set(),
  expandedMessages: new Set(),
  openCommands: new Set(),
  openThoughts: new Set(),
  collapsedDirs: new Map(),
  windowEnd: null,
};

/** Why the latest run failed. A usage limit reads as a warning that says how the thread goes on. */
export interface TimelineError {
  readonly message: string;
  readonly usageLimit: {
    readonly resetAt: string | null;
    readonly code?: string | null;
    /** The run it ended: its stored error is this notice, not a row of its own. */
    readonly endedRunId?: string | null;
    /** Going on at once from the run it ended, while the thread can (`limitedRun`). */
    readonly resumeNow?: { readonly threadId: string; readonly runId: string } | null;
    /** The snoozed thread, and when it wakes: a scheduled resume waits for that. */
    readonly snoozed?: { readonly threadId: string; readonly until: string } | null;
    /** The thread is settled: it is done with, so nothing is offered. */
    readonly settled?: boolean;
    /**
     * Resuming at `resetAt` after run `runId`: offered once the agent said when the limit
     * resets, `scheduled` while the MC will carry the choice out.
     */
    readonly resume?: {
      readonly threadId: string;
      readonly runId: string;
      readonly resetAt: string;
      readonly scheduled: boolean;
    } | null;
  } | null;
  /** The user dismissed this failure (its run and message); another one shows again. */
  readonly dismissed: boolean;
}

const PERSONAL_LIMIT = "subscription_sharing_usage_limit_exceeded";
const WORKSPACE_LIMIT = "subscription_sharing_workplace_individual_usage_limit_exceeded";

/**
 * How each ChatGPT plan limit recovers (OpenAI's partner guidelines): a personal plan goes to its
 * usage settings, a Business workspace member asks the admin. A terminal opens nothing, so the
 * action copies the link or the request.
 */
export function planLimitRecovery(code: string | null | undefined) {
  if (code === PERSONAL_LIMIT)
    return {
      action: "Manage usage",
      copies: "https://chatgpt.com/codex/settings/usage",
      notice: "Usage settings link copied.",
    };
  if (code === WORKSPACE_LIMIT)
    return {
      action: "Copy request for admin",
      copies:
        "I reached my workspace's limit for using ChatGPT in other apps (Codex). Could you increase it?",
      notice: "Request copied · Send it to your workspace admin.",
    };
  return null;
}

/** One painted line; a click dispatches `action` with `payload`. */
export interface TimelineLine {
  readonly text: StyledText;
  readonly action: string | null;
  readonly payload: unknown;
  /** A second, right-aligned part with its own action. */
  readonly right: {
    readonly text: StyledText;
    readonly action: string;
    readonly payload: unknown;
  } | null;
  /** An inline image drawn in place of the text (only when the terminal draws images). */
  readonly image: TimelineImage | null;
  /** The images of a message without words, side by side in place of the text. */
  readonly tiles?: ReadonlyArray<TimelineTile>;
  /** An opened thought, drawn in place of the text in a box that scrolls by itself. */
  readonly box?: ThoughtBox;
  /** Further parts after the text, each with its own action (a table's copy and cell controls). */
  readonly parts: ReadonlyArray<{
    readonly text: StyledText;
    readonly action: string;
    readonly payload: unknown;
  }> | null;
  /** The unwrapped code block or wide table this row belongs to: the wheel over it pans the block (`timeline.code.pan`). */
  readonly pan?: string;
  /** The text reads right to left: its rows are set against the right edge (`textDirection.ts`). */
  readonly rtl?: boolean;
  /** A line of a table or a drawing: one row, its bars in place. */
  readonly whole?: boolean;
  /** The addresses in the text that a click on them alone opens here, if they are a commit's. */
  readonly commits?: ReadonlyArray<string>;
  /** The request this row heads, when it waits for approval. */
  readonly approval?: string;
  /** The call this row heads. */
  readonly call?: string;
  /** The opened call this row heads, and how many rows below it are what it opened into. */
  readonly opened?: { readonly id: string; readonly rows: number };
}

/** An image attachment's inline preview, `columns` × `rows` cells, aspect kept. */
export interface TimelineImage {
  readonly id: string;
  /** Encoded image bytes the Image brick draws. */
  readonly source: Uint8Array;
  readonly columns: number;
  readonly rows: number;
}

/** An image cropped into a box of its own; a click opens it full size. */
export interface TimelineTile extends Omit<TimelineImage, "source"> {
  readonly name: string;
  /** Null while it loads: the box has its size from the start and shows the name. */
  readonly source: Uint8Array | null;
}

/** Pixel size of one terminal cell. */
export interface CellPixels {
  readonly width: number;
  readonly height: number;
}

/** Used until the terminal reports its pixel size (the old TUI's fallback). */
export const FALLBACK_CELL_PIXELS: CellPixels = { width: 18, height: 35 };

export interface TimelineItem {
  readonly key: string;
  readonly kind:
    | "notice"
    | "pager"
    | "lineage"
    | "message"
    | "work"
    | "fold"
    | "files"
    | "stamp"
    | "background"
    | "goal";
  readonly align: "left" | "right";
  readonly boxed: boolean;
  /** Width of the item's box (the column width unless boxed). */
  readonly width: number;
  readonly marginTop: number;
  readonly marginBottom: number;
  readonly lines: ReadonlyArray<TimelineLine>;
  /**
   * A collapsed message: `lines[from, to)` sit in a box `rows` tall that
   * clips them, soft-wrapped rows included.
   */
  readonly clip: { readonly from: number; readonly to: number; readonly rows: number } | null;
  /** The message with the mark: the row of it, from its top, the marked text starts on. */
  readonly marked?: number;
}

/** What led to a message, marked in it: a citation's quote, or a match of find in thread. */
export interface TimelineMark {
  readonly messageId: string;
  /** Null when the quote is no longer in it. */
  readonly place: CitedPlace | FoundPlace | null;
}

/** Match number `occurrence` (from 0) of `query` in the message. */
export interface FoundPlace {
  readonly query: string;
  readonly occurrence: number;
}

export interface TimelineState {
  /** The pending approvals drawn on a row; the others show under the timeline. */
  readonly approvalRows: ReadonlyArray<string>;
  /** Where the selected request's row starts, for the view to say when it is off screen. */
  readonly approvalAnchor: { readonly key: string; readonly line: number } | null;
  readonly kind: "none" | "thread";
  readonly emptyHint: string;
  readonly width: number;
  /**
   * Where the column and the panels under it stand: centred once the column is as wide as it gets.
   * A narrower one leaves only the scrollbar's cell, and must not move when that shows.
   */
  readonly align: "flex-start" | "center";
  readonly header: TimelineLine | null;
  readonly context: StyledText | null;
  readonly items: ReadonlyArray<TimelineItem>;
  /** The newest row is mounted, so the view sticks to the bottom. */
  readonly showingLatest: boolean;
  /** Earlier turns wait on the MC and are not being fetched: a short timeline asks for them. */
  readonly canLoadEarlier: boolean;
  readonly rowCount: number;
  readonly windowStart: number;
  readonly windowEnd: number;
  /** When the background work line's time next changes, as `working.refreshInMs`; 0 for never. */
  readonly backgroundRefreshInMs: number;
  /** The working row; `refreshInMs` is when its time next changes (`timeline.tick`). */
  readonly working: {
    readonly text: StyledText;
    readonly elapsedSeconds: number | null;
    readonly refreshInMs: number;
  } | null;
  readonly plan: {
    readonly id: string;
    readonly title: StyledText;
    readonly lines: ReadonlyArray<MarkdownLine>;
    readonly hint: string;
  } | null;
  /** The MC holds the queue: what it says, and the keys that resume it (`composer.queue.resume`). */
  readonly queueHeld: { readonly text: StyledText; readonly hint: string } | null;
  /** The latest run was stopped and nothing runs: the way back in (`composer.run.resume`). */
  readonly stopped: { readonly text: StyledText; readonly hint: string } | null;
  /** The thread woke from its snooze: the way to say it was seen (`thread.wokeDismiss`). */
  readonly woke: { readonly text: StyledText; readonly hint: string } | null;
}

export interface TimelineInput {
  /** The keys as they are bound now, for the text that names one. */
  readonly keyName?: KeyNameOf;
  readonly detail: OrchestrationThread | null;
  readonly hasOlderTurns: boolean;
  readonly loadingOlderTurns: boolean;
  /** The turn the loaded history starts inside, and why the rest of it last failed to load. */
  readonly partialTurn?: PartialTurn | null;
  readonly olderTurnsError?: string | null;
  /** Why the thread's MC cannot be reached (it left the cluster); null while it can. */
  readonly unreachable?: string | null;
  /** The header says the thread is still being caught up (`catchUp.ts`). */
  readonly catchingUp?: boolean;
  readonly approvalCount: number;
  /** The pending requests, to draw each on its call's row; without them none is. */
  readonly approvals?: ReadonlyArray<PendingApproval>;
  readonly activeApprovalId?: string | null;
  /** Answers sent and not yet settled, by request. */
  readonly answeringApprovals?: ReadonlyMap<string, string>;
  /** Why an answer did not get there, by request. */
  readonly failedApprovals?: ReadonlyMap<string, string>;
  readonly questionCount?: number;
  readonly waitingOnBackground?: boolean;
  /** The branch the worktree being set up starts from (`setupBase.ts`). */
  readonly setupBase?: string | null;
  /** The thread's row in the list. */
  readonly row?: RowFacts | null;
  /** What a delegated subagent of this thread asks the user. */
  readonly childRequest?: ChildRequestKind | null;
  /** The thread came back from a snooze and nobody has said they saw it. */
  readonly woke?: boolean;
  readonly view: TimelineView;
  /** Turns whose fold starts open: the ones the user stopped in this session. */
  readonly openTurns?: ReadonlySet<string>;
  /** The code block or table just copied (`<message id>:code:<n>`), which shows it. */
  readonly copied?: string | null;
  /** The title of another thread of this environment (a message's sender), when it is known. */
  readonly threadTitle?: (threadId: string) => string | null;
  /** The title of a thread the user can open from here; null for one unknown, archived or deleted. */
  readonly openableTitle?: (threadId: string) => string | null;
  /** What the thread's agent is called ("Claude"). */
  readonly agentName?: string | undefined;
  /** What thread links read now (`linkedThread.ts`). */
  readonly linkLabels?: LinkLabels;
  /** The thread's MC can show one commit, so a link to one opens here. */
  readonly commitDiffs?: boolean | undefined;
  readonly marked?: TimelineMark | null;
  /** The automations that wrote into the thread, by the names they have now. */
  readonly automations?: Pick<AutomationTitles, "title" | "environmentId"> | undefined;
  /** The effort and speed stated for a subagent's thread on `model` ("High effort ↯"), if any. */
  readonly threadEffort?: (threadId: string, model: string | null) => string | null;
  /** The provider cannot go on with a turn it took and the user stopped: it needs a message. */
  readonly cannotResume?: (instanceId: string) => boolean;
  /** The next message goes to another provider than the one the thread last ran on. */
  readonly handoffPending?: boolean;
  /** The thread this one is a subagent or a fork of. */
  readonly parent?: {
    readonly threadId: string;
    readonly title: string;
    readonly fork: boolean;
  } | null;
  /** Width of the conversation pane (border and padding included). */
  readonly paneWidth: number;
  readonly nowMs: number;
  readonly palette: Palette;
  readonly emptyHint: string;
  /** The thread's error, as the banner shows it; null when there is none. */
  readonly error?: TimelineError | null;
  /** Image attachments' links and previews; without it every link reads unavailable. */
  readonly attachments?: AttachmentPreviews["get"];
  /** Sizes inline previews (default: `FALLBACK_CELL_PIXELS`). */
  readonly cellPixels?: CellPixels | null;
  /** What the MC drew of a reply's Mermaid diagram (`mermaidDiagrams.ts`); without it they are code. */
  readonly diagrams?: (source: string) => MermaidRenderResult | undefined;
  /** Colours a reply's code by its language (`codeColours.ts`); without it code is one colour. */
  readonly codeColours?: CodeColouring;
  /** A command's output as fetched (`orchestration.getCommandOutput`); null until it arrives. */
  readonly commandOutput?: (itemId: string) => CommandOutput | { readonly failed: true } | null;
  /** Where the thread works; a file change in it is named relative to it. */
  readonly workspaceRoot?: string | null;
  /** How this device writes times (default: the locale's). */
  readonly timestampFormat?: TimestampFormat;
}

/** A code line `at` cells in, `window` wide, between its edge markers (‹ panned in, › more to the right). */
function slideChunks(
  text: StyledText,
  at: number,
  window: number,
  fg: TextChunk["fg"],
): StyledText {
  const cells = textCells(text);
  const body = sliceChunks(text, at, window);
  const edge = (mark: string): TextChunk => ({
    ...(body.chunks[0] ?? text.chunks[0]!),
    text: mark,
    ...(fg ? { fg } : {}),
  });
  return {
    chunks: [edge(at > 0 ? "‹" : " "), ...body.chunks, ...(cells > at + window ? [edge("›")] : [])],
  };
}

const textCells = (text: StyledText) =>
  text.chunks.reduce((sum, part) => sum + Bun.stringWidth(part.text), 0);

const line = (
  text: StyledText,
  action: string | null = null,
  payload: unknown = null,
  right: TimelineLine["right"] = null,
): TimelineLine => ({ text, action, payload, right, image: null, parts: null });

/** A thread, or the changes of a merge request; any other link is the terminal's to open. */
const opensHere = (url: string) =>
  parseThreadLink(url) !== null || parseMergeRequestChangesLink(url) !== null;

/**
 * A line of a message's text; one holding a link the client opens itself does so when clicked.
 * With `commitDiffs` the links in it that may be a commit's open from their own words too.
 */
export const textLine = ({ text, rtl, table }: MarkdownLine, commitDiffs = false): TimelineLine => {
  const url = text.chunks.find((part) => part.link && opensHere(part.link.url))?.link?.url;
  const drawn = url ? line(text, "link.open", { url }) : line(text);
  const commits = commitDiffs
    ? text.chunks.flatMap(({ link }) =>
        link && !opensHere(link.url) && mayNameCommit(link.url) ? [link.url] : [],
      )
    : [];
  return {
    ...drawn,
    ...(rtl && { rtl }),
    ...(table && { whole: true }),
    ...(commits.length > 0 && { commits: [...new Set(commits)] }),
  };
};

/** A waiting message's status and its controls: Send now, Edit and Remove (no reordering). The status is a part too, since parts replace the line's text when drawn. */
const SEND_NOW = "⏩ Send now";
/** Send now during a compaction stops it first, and says so. */
const SKIP_COMPACTION = "⏩ Skip compaction and send";
/** Its status: whether the queue is held, and its mode when the thread is in another. */
const queuedLabel = ({ held, mode }: TuiQueuedMessage) =>
  `⏸ queued${held ? " · held" : ""}${mode ? ` · ${interactionModeLabel(mode)} mode` : ""}`;
const sendNowLabel = (queued: TuiQueuedMessage) => (queued.compacting ? SKIP_COMPACTION : SEND_NOW);
const queuedControlsWidth = (queued: TuiQueuedMessage) =>
  Bun.stringWidth(`  ${queued.mustWait ? "" : `${sendNowLabel(queued)} · `}✎ Edit · ✕ Remove`);

/** What a message on its way waits for, and the way to have it back meanwhile. */
const TAKE_BACK = "✕ Take back";
const outgoingLine = (row: OutgoingRow, width: number, palette: Palette): TimelineLine => {
  if (!row.canTakeBack) return line(styled(chunk(row.note, { fg: palette.dim })));
  const note = clip(row.note, Math.max(1, width - Bun.stringWidth(` · ${TAKE_BACK}`)));
  const shown = styled(
    chunk(`${note} · `, { fg: palette.warning }),
    chunk(TAKE_BACK, { fg: palette.accent }),
  );
  return line(shown, "composer.outgoing.takeBack", { id: row.id });
};

const queuedLine = (waiting: string, queued: TuiQueuedMessage, palette: Palette): TimelineLine => ({
  ...line(styled(chunk(waiting, { fg: palette.warning }))),
  parts: [
    { text: styled(chunk(waiting, { fg: palette.warning })), action: "", payload: null },
    { text: styled(chunk("  ")), action: "", payload: null },
    ...(queued.mustWait
      ? []
      : [
          {
            text: styled(chunk(sendNowLabel(queued), { fg: palette.warning })),
            action: "composer.queue.sendNow",
            payload: { runId: queued.runId },
          },
          { text: styled(chunk(" · ", { fg: palette.dim })), action: "", payload: null },
        ]),
    {
      text: styled(chunk("✎ Edit", { fg: palette.dim })),
      action: "composer.queue.edit",
      payload: { runId: queued.runId },
    },
    { text: styled(chunk(" · ", { fg: palette.dim })), action: "", payload: null },
    {
      text: styled(chunk("✕ Remove", { fg: palette.dim })),
      action: "composer.queue.remove",
      payload: { runId: queued.runId },
    },
  ],
});

const item = (
  key: string,
  kind: TimelineItem["kind"],
  width: number,
  lines: ReadonlyArray<TimelineLine>,
  extra: Partial<
    Pick<TimelineItem, "align" | "boxed" | "marginTop" | "marginBottom" | "clip" | "marked">
  > = {},
): TimelineItem => ({
  key,
  kind,
  align: extra.align ?? "left",
  boxed: extra.boxed ?? false,
  width,
  marginTop: extra.marginTop ?? 0,
  marginBottom: extra.marginBottom ?? 0,
  lines,
  clip: extra.clip ?? null,
  ...(extra.marked === undefined ? {} : { marked: extra.marked }),
});

/** A title in the middle of a rule across the column. */
const ruled = (title: string, width: number): string => {
  const rule = Math.max(0, width - Bun.stringWidth(title) - 2);
  const left = Math.floor(rule / 2);
  return `${"─".repeat(left)} ${title} ${"─".repeat(rule - left)}`;
};

/** Timeline column width inside a pane of `paneWidth` (border + padding + scrollbar = 5). */
export const timelineColumnWidth = (paneWidth: number): number =>
  Math.min(CHAT_CONTENT_MAX_WIDTH, Math.max(1, paneWidth - 5));

/** The label under a code block whose lines are cut: it names the keys that pan them. */
function wrapOff(keyName: KeyNameOf): string {
  const pan = pansWith(keyName);
  return pan === null ? "⇥ Wrap: off" : `⇥ Wrap: off · ${pan}`;
}
function pansWith(keyName: KeyNameOf): string | null {
  const pan = keyPair(keyName("timeline.code.panLeft"), keyName("timeline.code.panRight"));
  return pan === null ? null : `${pan} pans`;
}

/** A notice's detail leads with keys (orchestrationV2Adapter.ts): name the ones bound now. */
function withLiveNoticeKeys(
  activities: OrchestrationThread["activities"],
  keyName: KeyNameOf,
): OrchestrationThread["activities"] {
  return activities.map((activity) => {
    const payload = activity.payload as { itemType?: unknown; detail?: unknown } | null;
    if (payload?.itemType !== "system_notice" || typeof payload.detail !== "string") {
      return activity;
    }
    const detail = Object.values(NOTICE_HINTS)
      .reduce(
        (text, hint) => text.replace(noticeHint(hint), noticeHint(hint, keyName)),
        payload.detail,
      )
      .split(" · ")
      .filter((part) => part !== "")
      .join(" · ");
    return detail === payload.detail ? activity : { ...activity, payload: { ...payload, detail } };
  });
}

export function buildTimelineState(input: TimelineInput): TimelineState {
  return withLinkLabels(input.linkLabels ?? null, () => drawTimeline(input));
}

function drawTimeline(input: TimelineInput): TimelineState {
  const { detail, palette, view } = input;
  const contentWidth = Math.max(1, input.paneWidth - 4);
  const width = timelineColumnWidth(input.paneWidth);
  const align = width < CHAT_CONTENT_MAX_WIDTH ? "flex-start" : "center";
  if (!detail) {
    return {
      kind: "none",
      emptyHint: input.emptyHint,
      width,
      align,
      header: null,
      context: null,
      items: [],
      showingLatest: true,
      canLoadEarlier: false,
      rowCount: 0,
      approvalRows: [],
      approvalAnchor: null,
      windowStart: 0,
      windowEnd: 0,
      backgroundRefreshInMs: 0,
      working: null,
      plan: null,
      queueHeld: null,
      stopped: null,
      woke: null,
    };
  }

  const pending = input.approvals ?? [];
  const keyName = input.keyName ?? DEFAULT_KEY_NAMES;
  const rows = deriveTimelineEntries(
    detail.messages,
    withoutApprovalRows(
      withLiveNoticeKeys(withoutLimitRow(detail.activities, input.error), keyName),
      pending,
    ),
    detail.latestTurn ?? null,
    input.partialTurn ?? null,
  );
  const window = resolveTimelineWindow(rows.length, view.windowEnd);
  const showingLatest = window.end === rows.length;
  const checkpointByMessage = changedFilesByMessage(detail.checkpoints);
  const ctx: RowContext = {
    commitDiffs: input.commitDiffs ?? false,
    palette,
    width,
    view,
    // A turn that failed starts open too: where it stopped and why is what the user needs.
    openTurns:
      detail.latestTurn?.state === "error"
        ? new Set([...(input.openTurns ?? []), detail.latestTurn.turnId as string])
        : (input.openTurns ?? new Set()),
    copied: input.copied ?? null,
    threadTitle: input.threadTitle ?? (() => null),
    openableTitle: input.openableTitle ?? (() => null),
    limitedTurn: input.error?.usageLimit ? (detail.latestTurn?.turnId ?? null) : null,
    agentName: input.agentName ?? "the agent",
    marked: input.marked ?? null,
    automations: input.automations ?? null,
    threadEffort: input.threadEffort ?? (() => null),
    checkpointByMessage,
    attachments: input.attachments ?? (() => UNAVAILABLE_ATTACHMENT),
    cellPixels: input.cellPixels ?? FALLBACK_CELL_PIXELS,
    diagrams: input.diagrams ?? null,
    codeColours: input.codeColours,
    workspaceRoot: input.workspaceRoot ?? null,
    commandOutput: input.commandOutput ?? (() => null),
    launchHeld: (task) =>
      task.launchId !== undefined ||
      (input.hasOlderTurns && (task.taskType === "monitor" || isCommandTask(task))),
    subagents: (detail as OrchestrationThread & TuiThreadExtras).subagents ?? [],
    nowMs: input.nowMs,
    timestampFormat: input.timestampFormat ?? "locale",
    withMeta: repliesWithMeta(detail),
    rendered: (turnId) =>
      turnId !== null &&
      detail.activities.some(
        ({ turnId: turn, payload }) =>
          turn === turnId &&
          (payload as { turnItem?: { mcpApp?: unknown } } | null)?.turnItem?.mcpApp !== undefined,
      ),
    keyName,
    approvalFor: approvalCalls(rows, pending),
    drawnApprovals: new Set(),
    activeApprovalId: input.activeApprovalId ?? null,
    answeringApprovals: input.answeringApprovals ?? new Map(),
    failedApprovals: input.failedApprovals ?? new Map(),
    pendingApprovals: pending,
    olderTurns: input.loadingOlderTurns ? "loading" : input.olderTurnsError ? "failed" : "idle",
  };

  const items: TimelineItem[] = [];
  if (input.unreachable) {
    items.push(
      item(
        "notice:unreachable",
        "notice",
        width,
        [line(styled(chunk(input.unreachable, { fg: palette.warning })))],
        { marginBottom: 1 },
      ),
    );
  }
  if (input.parent) {
    items.push(
      item(
        "lineage",
        "lineage",
        width,
        [
          line(
            styled(
              chunk(input.parent.fork ? "↳ Fork of " : "↳ Subagent of ", { fg: palette.dim }),
              chunk(input.parent.title, { fg: palette.accent }),
            ),
            "thread.open",
            { key: threadKey(input.parent.threadId) },
          ),
        ],
        { marginBottom: 1 },
      ),
    );
  }
  if (window.start > 0 || input.hasOlderTurns) {
    const label =
      window.start > 0
        ? `▴ ${window.start} earlier entries`
        : input.loadingOlderTurns
          ? "▴ Loading earlier turns…"
          : "▴ Load earlier turns";
    items.push(
      item(
        "pager:older",
        "pager",
        width,
        [line(styled(chunk(label, { fg: palette.dim })), "timeline.showOlder")],
        { marginBottom: 1 },
      ),
    );
  }
  for (let at = window.start; at < window.end; at += 1) {
    pushRow(items, rows[at]!, ctx, burstAt(rows, at));
  }
  if (!showingLatest) {
    items.push(
      item(
        "pager:newer",
        "pager",
        width,
        [
          line(
            styled(chunk(`▾ ${rows.length - window.end} newer entries`, { fg: palette.dim })),
            "timeline.showNewer",
          ),
        ],
        { marginTop: 1, marginBottom: 1 },
      ),
    );
  }

  if (showingLatest && input.handoffPending)
    items.push(markItem("handoff:pending", HANDOFF_PENDING, ctx));

  // Work the provider still runs besides the turn: named, and never a command row.
  const background = (detail as OrchestrationThread & TuiThreadExtras).pendingBackgroundTasks ?? [];
  if (showingLatest && background.length > 0) {
    items.push(
      item(
        "background",
        "background",
        width,
        isWorking(detail) ? listedWork(background, ctx) : workLeftRunning(background, detail, ctx),
        { marginTop: 1 },
      ),
    );
  }

  // The provider's own goal for the thread: what it works toward, why it is not (paused,
  // limited), and whether it is done.
  const goal = (detail as OrchestrationThread & TuiThreadExtras).goal;
  if (showingLatest && goal) {
    const usage = goalUsage(goal);
    items.push(
      item(
        "goal",
        "goal",
        width,
        [
          line(
            styled(
              chunk("◎ ", { fg: palette.accent }),
              chunk(`Goal ${goal.status.replaceAll("_", " ")}`, {
                fg:
                  goal.status === "active" || goal.status === "complete"
                    ? palette.text
                    : palette.warning,
              }),
              chunk(` · ${goal.objective}`, { fg: palette.dim }),
              usage !== "" && chunk(` · ${usage}`, { fg: palette.dim }),
            ),
            null,
            null,
            {
              action: CLEAR_GOAL,
              payload: null,
              text: styled(chunk("✕ Clear goal", { fg: palette.dim })),
            },
          ),
          ...(goalControls(detail).resume
            ? [line(styled(chunk("  ⧉ Resume goal", { fg: palette.accent })), RESUME_GOAL)]
            : []),
        ],
        { marginTop: 1 },
      ),
    );
  }

  const error = showingLatest ? input.error : null;
  if (error) {
    const limit = error.usageLimit;
    const recovery = limit && !limit.settled ? planLimitRecovery(limit.code) : null;
    const known = limit ? planLimitRecovery(limit.code) !== null : false;
    const offer = (label: string, action: string, payload?: unknown) =>
      line(styled(chunk(`  ⧉ ${label}`, { fg: palette.accent })), action, payload ?? null);
    items.push(
      item(
        "error",
        "notice",
        width,
        [
          error.dismissed
            ? line(
                styled(chunk("✕ error hidden · show", { fg: palette.dim })),
                "timeline.error.show",
              )
            : line(
                styled(
                  limit
                    ? chunk(
                        `⚠ ${known ? error.message : "Usage limit reached"}${limitTime(limit, known, ctx.timestampFormat, input.nowMs)}`,
                        { fg: palette.warning },
                      )
                    : chunk(`✖ ${error.message}`, { fg: palette.error }),
                ),
                null,
                null,
                {
                  action: "timeline.error.dismiss",
                  payload: null,
                  text: styled(chunk("✕ dismiss", { fg: palette.dim })),
                },
              ),
          ...(limit && !limit.settled && !error.dismissed
            ? [
                ...(limit.resumeNow
                  ? [offer("Resume thread", "composer.run.resume", limit.resumeNow)]
                  : []),
                ...(limit.resume
                  ? [
                      offer(
                        limit.resume.scheduled
                          ? "Resumes on its own · cancel"
                          : "Resume at the reset",
                        "timeline.limit.resume",
                        {
                          threadId: limit.resume.threadId,
                          runId: limit.resume.runId,
                          resetAt: limit.resume.resetAt,
                          autoResume: !limit.resume.scheduled,
                        },
                      ),
                    ]
                  : []),
                ...(limit.snoozed
                  ? [
                      offer("Wake now", "thread.unsnooze", {
                        key: threadKey(limit.snoozed.threadId),
                      }),
                    ]
                  : []),
                ...(recovery ? [offer(recovery.action, "timeline.error.recover")] : []),
              ]
            : []),
        ],
        { marginTop: 1 },
      ),
    );
  }

  const plan = showingLatest ? latestActionableProposedPlan(detail) : null;
  // Nothing works while the user is asked: the agent waits on the answer.
  const working = showingLatest && input.approvalCount === 0 && isWorking(detail);
  const workingFrom = working ? workingStartedAt(detail) : null;
  const elapsed = working ? workingElapsedSeconds(workingFrom, input.nowMs) : null;
  const contextWindow = deriveContextWindow(detail.activities);
  const { resumableRunId, resumableTakenBy } = detail as OrchestrationThread & TuiThreadExtras;
  const needsMessage =
    resumableTakenBy !== undefined && (input.cannotResume?.(resumableTakenBy) ?? false);

  return {
    kind: "thread",
    emptyHint: input.emptyHint,
    width,
    align,
    header: headerLine(detail, input, contentWidth, palette, input.catchingUp === true),
    context: contextWindow
      ? styled(
          chunk("context  ", { fg: palette.dim }),
          chunk(formatContextWindow(contextWindow), {
            fg:
              contextWindow.usedPercentage === null
                ? palette.dim
                : contextWindow.usedPercentage >= 90
                  ? palette.error
                  : contextWindow.usedPercentage >= 70
                    ? palette.warning
                    : palette.success,
          }),
        )
      : null,
    items,
    showingLatest,
    // The rest of a turn loads when its work is opened, not to fill the view.
    canLoadEarlier:
      window.start === 0 && input.hasOlderTurns && !input.loadingOlderTurns && !input.partialTurn,
    rowCount: rows.length,
    approvalRows: [...ctx.drawnApprovals],
    approvalAnchor: approvalAnchor(items, input.activeApprovalId ?? null),
    windowStart: window.start,
    windowEnd: window.end,
    backgroundRefreshInMs:
      !working && showingLatest
        ? soonest(
            soonest(
              workerRefreshInMs(detail, input.nowMs),
              clocksRefreshInMs(background, input.nowMs),
            ),
            limitRefreshInMs(input.error, input.nowMs),
          )
        : 0,
    working: working
      ? {
          elapsedSeconds: elapsed,
          // The time moves once a second, not on every frame.
          refreshInMs:
            elapsed === null
              ? 0
              : 1000 - ((((input.nowMs - Date.parse(workingFrom!)) % 1000) + 1000) % 1000),
          text: workingText(
            detail as OrchestrationThread & TuiThreadExtras,
            elapsed,
            palette,
            keyName,
            input.agentName,
            input.waitingOnBackground === true,
            input.setupBase ?? null,
          ),
        }
      : null,
    plan: plan
      ? {
          id: plan.id,
          title: styled(chunk("◆ ", { fg: palette.accent }), chunk(plan.title, { bold: true })),
          lines: markdownBlockLines(
            linkifyTimelineUrls(plan.body),
            palette,
            Math.max(1, width - 4),
          ),
          hint: [
            "proposed plan",
            ...keyed(keyName("plan.implement"), "implement"),
            ...keyed(keyName("composer.interactionMode.toggle"), "build mode to refine"),
          ].join(" · "),
        }
      : null,
    // As the desktop's queue card says it: nothing queued is lost while it waits.
    queueHeld:
      (detail as OrchestrationThread & TuiThreadExtras).queueHeld === true
        ? {
            text: styled(
              chunk("⏸ Queue held", { fg: palette.warning, bold: true }),
              chunk("  Messages stay saved until you resume.", { fg: palette.dim }),
            ),
            hint: keyed(keyName("composer.queue.resume"), "resume")[0] ?? "",
          }
        : null,
    stopped:
      showingLatest && resumableRunId
        ? {
            text: styled(
              chunk("■ Stopped", { fg: palette.warning, bold: true }),
              chunk(
                needsMessage ? "  Send a message to continue." : "  Resume continues the turn.",
                { fg: palette.dim },
              ),
            ),
            hint: needsMessage ? "" : (keyed(keyName("composer.run.resume"), "resume")[0] ?? ""),
          }
        : null,
    woke:
      showingLatest && input.woke === true
        ? {
            text: styled(
              chunk(`${WOKE.glyph} Woke`, { fg: palette.warning, bold: true }),
              chunk("  Back from its snooze.", { fg: palette.dim }),
            ),
            hint: "✕ dismiss",
          }
        : null,
  };
}

/** When the running time of the lone subagent a finished turn waits on next changes; 0 with none. */
function workerRefreshInMs(detail: OrchestrationThread & TuiThreadExtras, nowMs: number): number {
  const awaited = holdingBackgroundWork(detail.pendingBackgroundTasks ?? []);
  const workers = awaitedWorkers(awaited, detail.subagents ?? []);
  const worked = workers?.length === 1 ? workedMs(workers[0]!, nowMs) : null;
  return worked === null ? 0 : 1000 - (worked % 1000);
}

const COMMAND_TASKS = new Set(["command_execution", "local_bash", "command"]);
const isCommandTask = (task: PendingBackgroundWorkTask) => COMMAND_TASKS.has(task.taskType ?? "");

/** What a piece of background work is called: a command as it was written, a subagent by its name. */
const workTitle = (task: TuiBackgroundTask): string | undefined => {
  const { command, description = "" } = task;
  if (!isCommandTask(task)) return displayTitle(description) || undefined;
  // Described by its own first line, which cuts a script off from the shell's wrapper around it.
  const itself = command !== undefined && command.trimStart().startsWith(description);
  return commandDisplayText(itself ? command : description) || undefined;
};

/** The script a piece of background work runs, whole, without the shell's wrapper around it. */
const workScript = ({ command }: TuiBackgroundTask): string | null =>
  command === undefined ? null : commandScript(command);

/** The usage limit line's longest wait for a redraw: a time weeks off is read again on the way. */
const LIMIT_REFRESH_MS = 3_600_000;

/** When the usage limit line next has something else to say of its reset; 0 once that is past. */
function limitRefreshInMs(error: TimelineError | null | undefined, nowMs: number): number {
  const resetAt = error && !error.dismissed ? error.usageLimit?.resetAt : null;
  const left = resetAt ? Date.parse(resetAt) - nowMs : 0;
  return left > 0 ? Math.min(left, LIMIT_REFRESH_MS) : 0;
}

/** The sooner of two waits, where 0 is never. */
const soonest = (one: number, other: number) =>
  one && other ? Math.min(one, other) : one || other;

/** What a clock beside background work reads: seconds for a minute, then whole minutes. */
const runningFor = (ms: number) =>
  ms < 60_000
    ? formatWorkingTimer(Math.floor(ms / 1000))
    : formatWorkingTimer(Math.floor(ms / 60_000) * 60);

/** How long background work has run; null while the call that launched it is not loaded. */
const ranMs = ({ startedAt }: TuiBackgroundTask, nowMs: number): number | null =>
  startedAt === undefined ? null : Math.max(0, nowMs - Date.parse(startedAt));

/** When the first of the clocks beside `tasks` next changes; 0 with none. */
const clocksRefreshInMs = (tasks: ReadonlyArray<TuiBackgroundTask>, nowMs: number): number =>
  tasks.reduce((next, task) => {
    const ran = ranMs(task, nowMs);
    const step = ran !== null && ran < 60_000 ? 1000 : 60_000;
    return ran === null ? next : soonest(next, step - (ran % step));
  }, 0);

const clockOf = (task: TuiBackgroundTask, nowMs: number): string => {
  const ran = ranMs(task, nowMs);
  return ran === null ? "" : ` · ${runningFor(ran)}`;
};

/** A row of background work that opens into more (told whether it was cut), with the way in at its end. */
function openableWork(
  id: string,
  {
    icon = "",
    lead = "",
    head,
    tail = "",
  }: { icon?: string; lead?: string; head: string; tail?: string },
  opened: (cut: boolean) => ReadonlyArray<TimelineLine>,
  { palette, view, width }: RowContext,
): TimelineLine[] {
  const open = view.expandedGroups.has(id);
  const end = `${tail}${open ? " ▾ hide details" : " ▸ details"}`;
  const room = Math.max(12, width - STOP_CELLS - icon.length - Bun.stringWidth(end));
  const said = clip(`${lead}${head}`, room);
  const row = line(
    styled(
      icon !== "" && chunk(icon, { fg: palette.accent }),
      lead !== "" && chunk(said.slice(0, lead.length), { fg: palette.text }),
      chunk(said.slice(lead.length), { fg: palette.dim }),
      tail !== "" && chunk(tail, { fg: palette.dim }),
      chunk(end.slice(tail.length), { fg: palette.accent }),
    ),
    "timeline.workGroup.toggle",
    { id },
  );
  if (!open) return [row];
  const below = opened(said !== `${lead}${head}`);
  return [{ ...row, opened: { id, rows: below.length } }, ...below];
}

/**
 * What background work runs, whole (after what it is called, where its row had to cut that),
 * what it printed so far, the subagent that started it and the way to the call that launched it.
 */
function launchLines(
  task: TuiBackgroundTask,
  whole: string | null,
  cut: boolean,
  ctx: RowContext,
): TimelineLine[] {
  const { palette, width } = ctx;
  const dim = (words: string) => line(styled(chunk(`    ${words}`, { fg: palette.dim })));
  const wrapped = (text: string) => {
    const rows: string[] = [];
    for (const row of text.split("\n")) {
      if (rows.length > COMMAND_DETAIL_ROWS) break;
      // A script's indentation is part of it, on the rows a long line goes on in too.
      const indent = /^\s*/.exec(row)![0].slice(0, Math.floor(width / 2));
      const room = Math.max(8, width - 4 - Bun.stringWidth(indent));
      const wrapped = wrapCells(row.slice(indent.length), room, COMMAND_DETAIL_ROWS);
      rows.push(...wrapped.map((part) => `${indent}${part}`));
    }
    const more = rows.length > COMMAND_DETAIL_ROWS ? ["… more lines"] : [];
    return [...rows.slice(0, COMMAND_DETAIL_ROWS), ...more].map(dim);
  };
  const title = workTitle(task);
  const output =
    task.printed && task.launchId
      ? (printedRows(ctx.commandOutput(task.launchId), ctx) ?? []).map((row) => line(row))
      : [];
  const starter = ctx.subagents.find((agent) => agent.id === task.startedBy);
  return [
    ...(cut && title !== undefined && !whole?.startsWith(title) ? wrapped(title) : []),
    ...(whole === null ? [] : wrapped(whole)),
    ...(output.length > 0 ? [dim("Printed so far:"), ...output] : []),
    ...(starter
      ? [
          starter.childThreadId
            ? line(
                styled(chunk(`    ↳ Started by ${agentTitle(starter)}`, { fg: palette.accent })),
                "thread.open",
                { key: threadKey(starter.childThreadId) },
              )
            : dim(`Started by ${agentTitle(starter)}`),
        ]
      : []),
    ...(ctx.launchHeld(task)
      ? [
          line(
            styled(chunk("    ↑ Go to where it was started", { fg: palette.accent })),
            "timeline.launch.show",
            { taskId: task.taskId },
          ),
        ]
      : []),
  ];
}

/** Background work as a list of what each piece is: a monitor, and all of it beside a running turn. */
const listedWork = (tasks: ReadonlyArray<TuiBackgroundTask>, ctx: RowContext): TimelineLine[] => [
  line(
    styled(
      chunk("◌ ", { fg: ctx.palette.accent }),
      chunk(`Background work · ${tasks.length} running`, { fg: ctx.palette.dim }),
    ),
  ),
  ...tasks.flatMap((task) => taskLines(task, ctx)),
];

/** One piece of background work: what it is, how long it has run, and its launch under it. */
function taskLines(task: TuiBackgroundTask, ctx: RowContext): TimelineLine[] {
  const { palette, nowMs } = ctx;
  const kind = `  ${task.taskType ?? "task"}`;
  const title = workTitle(task);
  const about = title === undefined ? "" : ` · ${title}`;
  const clock = clockOf(task, nowMs);
  if (!ctx.launchHeld(task))
    return [
      line(
        styled(
          chunk(kind, { fg: palette.text }),
          about + clock !== "" && chunk(`${about}${clock}`, { fg: palette.dim }),
        ),
      ),
    ];
  return openableWork(
    `background:${task.taskId}`,
    { lead: kind, head: about, tail: clock },
    (cut) => launchLines(task, workScript(task), cut, ctx),
    ctx,
  );
}

/**
 * What a finished turn left running, with the Stop that ends it: what the agent goes on from
 * reads "Waiting on" (a lone subagent opens from there and is stopped by itself), a command
 * it left behind "Running: <command>", and anything else (a monitor) is listed as background
 * work, for it is no command.
 */
function workLeftRunning(
  tasks: ReadonlyArray<TuiBackgroundTask>,
  { subagents = [] }: OrchestrationThread & TuiThreadExtras,
  ctx: RowContext,
): TimelineLine[] {
  const { palette, nowMs } = ctx;
  const awaited = holdingBackgroundWork(tasks);
  const workers = awaitedWorkers(awaited, subagents);
  const named = (task: TuiBackgroundTask) => workTitle(task) ?? task.taskType ?? "background work";
  const left = tasks.filter((task) => !awaited.includes(task));
  const others = left.filter((task) => !isCommandTask(task));
  const waiting =
    awaited.length === 1
      ? "Waiting on background task"
      : `Waiting on ${awaited.length} background tasks`;
  const awaitedNames = ` · ${awaited
    .map((task) => `${named(task)}${clockOf(task, nowMs)}`)
    .join(", ")}`;
  // Its description says what the thread does ("Watching pull request #42"), not what it waits on.
  const watch =
    awaited.length === 1 && awaited[0]!.taskType === "pull_request_watch" ? awaited[0]! : null;
  const rows = [
    ...(awaited.length === 0
      ? []
      : watch
        ? [line(styled(chunk(named(watch), { fg: palette.text })))]
        : workers
          ? [workersLine(workers, ctx)]
          : awaited.some(ctx.launchHeld)
            ? openableWork(
                "background",
                { icon: "◌ ", lead: waiting, head: awaitedNames },
                () => awaited.flatMap((task) => taskLines(task, ctx)),
                ctx,
              )
            : [
                line(
                  styled(
                    chunk("◌ ", { fg: palette.accent }),
                    chunk(waiting, { fg: palette.text }),
                    chunk(awaitedNames, { fg: palette.dim }),
                  ),
                ),
              ]),
    ...left.filter(isCommandTask).flatMap((task) => runningCommandLines(task, named(task), ctx)),
    ...(others.length === 0 ? [] : listedWork(others, ctx)),
  ];
  // With nothing beside it, a lone subagent's Stop asks for it alone.
  const only = rows.length === 1 && workers?.length === 1 && workers[0]!.stop ? workers[0]! : null;
  return rows.map((row, index) =>
    index > 0
      ? row
      : {
          ...row,
          right: {
            action: only ? "agents.stop" : "composer.interrupt",
            payload: only ? { id: only.id } : null,
            text: styled(chunk("■ Stop", { fg: palette.error })),
          },
        },
  );
}

/**
 * The subagents a finished turn waits on: how many and what the one heard from last is doing,
 * or for a lone one its name, how long it has worked and what it is doing.
 */
function workersLine(
  workers: ReadonlyArray<TuiSubagent>,
  { palette, width, nowMs }: RowContext,
): TimelineLine {
  const lone = workers.length === 1 ? workers[0]! : null;
  const doing = (worker: TuiSubagent) => oneLine(worker.progress ?? "").trim();
  const latest = workers
    .filter((worker) => doing(worker) !== "")
    .toSorted((a, b) => Date.parse(b.updatedAt) - Date.parse(a.updatedAt))[0];
  const worked = lone && workedMs(lone, nowMs);
  const about = lone
    ? [worked !== null && formatWorkingTimer(Math.floor(worked / 1000)), doing(lone)]
    : [latest ? `${agentTitle(latest)}: ${doing(latest)}` : workers.map(agentTitle).join(", ")];
  const head = clip(
    `Waiting on ${lone ? agentTitle(lone) : `${workers.length} subagents`}`,
    Math.max(12, width - STOP_CELLS - 2),
  );
  const text = styled(
    chunk("◌ ", { fg: palette.accent }),
    chunk(head, { fg: palette.text }),
    chunk(
      clip(
        about
          .filter(Boolean)
          .map((part) => ` · ${part}`)
          .join(""),
        Math.max(0, width - STOP_CELLS - 2 - Bun.stringWidth(head)),
      ),
      { fg: palette.dim },
    ),
  );
  return lone?.childThreadId
    ? line(text, "thread.open", { key: threadKey(lone.childThreadId) })
    : line(text);
}

/** The cells a "Running:" row leaves for its Stop. */
const STOP_CELLS = 8;
/** Most rows a background command's details take. */
const COMMAND_DETAIL_ROWS = 200;

/**
 * "Running: <command>" for a command a finished turn left behind. One the row cannot say
 * whole (too wide, or cut by the MC), or that printed something or has a subagent behind it,
 * opens into the script the agent ran and the rest of what is known.
 */
function runningCommandLines(
  task: TuiBackgroundTask,
  name: string,
  ctx: RowContext,
): TimelineLine[] {
  const { palette, width, nowMs } = ctx;
  const head = `● Running: ${name}`;
  const tail = clockOf(task, nowMs);
  const whole = workScript(task) ?? name;
  const said = whole.trim() === name && Bun.stringWidth(head + tail) <= width - STOP_CELLS;
  if (said && !task.printed && !task.startedBy)
    return [line(styled(chunk(`${head}${tail}`, { fg: palette.dim })))];
  return openableWork(
    `background:${task.taskId}`,
    { head, tail },
    (cut) => launchLines(task, whole, cut, ctx),
    ctx,
  );
}

/**
 * The working row: the turn's time, or "Stopping" from the user's Stop until the turn really
 * ends (upstream #27252 `presentRunStop`), saying so once the agent left the Stop unanswered.
 * A turn with nothing left but its subagents names them, one that only waits on another thread
 * (the MC holds a running turn for nothing else) says so, and one the agent has shown nothing of
 * says what it waits on: the workspace, the provider, or the agent's first thought.
 */
function workingText(
  { runStop: stop, awaitedSubagents, opening, startingAs, idleCompacting }: TuiThreadExtras,
  elapsed: number | null,
  palette: Palette,
  keyName: KeyNameOf,
  agentName: string | undefined,
  waitsOnThread: boolean,
  setupBase: string | null,
): StyledText {
  if (stop?.unresponsive) {
    return styled(
      chunk("● ", { fg: palette.warning }),
      chunk("Agent not responding to Stop", { fg: palette.warning, bold: true }),
      chunk(
        keyed(keyName("composer.forceStop"), "Force stop")
          .map((hint) => `  ${hint}`)
          .join(""),
        {
          fg: palette.dim,
        },
      ),
    );
  }
  if (stop)
    return styled(chunk("● ", { fg: palette.warning }), chunk("Stopping…", { fg: palette.dim }));
  const named = awaitedSubagents === 1 ? "a subagent" : `${awaitedSubagents} subagents`;
  const doing = idleCompacting
    ? IDLE_COMPACTING[idleCompacting]
    : awaitedSubagents
      ? `Waiting on ${named}`
      : waitsOnThread
        ? "Waiting on another thread"
        : startingAs === "preparing"
          ? `${AGENT_STATES.preparing.word}${setupBase ? ` from ${setupBase}` : ""}`
          : opening === "thinking"
            ? "Thinking"
            : opening
              ? ["Starting", opening === "startingProvider" ? agentName : null]
                  .filter(Boolean)
                  .join(" ")
              : null;
  if (doing) {
    const time = elapsed === null ? "" : ` · ${formatWorkingTimer(elapsed)}`;
    return styled(
      chunk("● ", { fg: palette.accent }),
      chunk(`${doing}${time}`, { fg: palette.dim }),
    );
  }
  return styled(
    chunk("● ", { fg: palette.accent }),
    elapsed === null
      ? chunk("Working…", { fg: palette.dim })
      : chunk(`Working for ${formatWorkingTimer(elapsed)}`, { fg: palette.dim }),
  );
}

type RowFacts = Pick<TuiThreadShell, "goalStatus" | "latestTurn" | "lastVisitedAt">;

/** What the open thread waits on, which its session does not say. */
export interface HeaderWaits {
  readonly approvalCount: number;
  readonly questionCount?: number;
  /** Only awaited background work is left, as the thread list reads it. */
  readonly waitingOnBackground?: boolean;
  /** Its row in the list: why its goal stopped, and whether the user saw its last run end. */
  readonly row?: RowFacts | null;
  /** What a delegated subagent asks the user, which the thread list shows on this thread. */
  readonly childRequest?: ChildRequestKind | null;
}

/**
 * The header's word for the thread and its colour: the thread list's own state, or at rest how
 * its last run ended.
 */
export function headerState(
  detail: Pick<OrchestrationThread, "session"> & TuiThreadExtras,
  waits: HeaderWaits,
): { readonly word: string; readonly color: string } {
  const session = detail.session;
  const { goalStatus, latestTurn, lastVisitedAt } = waits.row ?? {};
  const status = resolveThreadStatus({
    session,
    hasPendingApprovals: waits.approvalCount > 0 || waits.childRequest === "approval",
    hasPendingUserInput: (waits.questionCount ?? 0) > 0 || waits.childRequest === "secret",
    waitingOnBackground: waits.waitingOnBackground === true,
    ...(goalStatus ? { goalStatus } : {}),
    ...(latestTurn ? { latestTurn } : {}),
    ...(lastVisitedAt ? { lastVisitedAt } : {}),
    ...(detail.startingAs ? { startingAs: detail.startingAs } : {}),
    ...(detail.usageLimited ? { lastErrorClass: "usage_limit" as const } : {}),
  });
  switch (status.key) {
    case "ready":
    case "completed":
    case "idle":
      return {
        word:
          session?.status === "interrupted" || session?.status === "stopped"
            ? AGENT_STATES.stopped.word
            : session?.status === "error"
              ? AGENT_STATES.failed.word
              : AGENT_STATES.idle.word,
        color: sessionStatusColor(session?.status),
      };
    default:
      return { word: status.label, color: status.color };
  }
}

function headerLine(
  detail: OrchestrationThread,
  waits: HeaderWaits,
  contentWidth: number,
  palette: Palette,
  catchingUp: boolean,
): TimelineLine {
  const own = headerState(detail, waits);
  // What the thread asks of the user is said first.
  const state =
    catchingUp && waits.approvalCount === 0 && !waits.questionCount
      ? { word: "Catching up", color: own.color }
      : own;
  const reserved =
    contentWidth >= 64 ? 32 : contentWidth >= 40 ? state.word.length + 10 : state.word.length + 2;
  const plan = detail.interactionMode === "plan";
  return line(
    styled(
      chunk(drawnLabel(detail.title, Math.max(1, contentWidth - reserved)), {
        fg: palette.text,
        bold: true,
      }),
    ),
    null,
    null,
    {
      action: "",
      payload: null,
      text: styled(
        chunk(state.word, {
          fg: waits.approvalCount > 0 ? palette.error : ansi(state.color),
        }),
        contentWidth >= 40 &&
          chunk(` · ${plan ? "plan" : "build"}`, { fg: plan ? palette.accent : palette.dim }),
        contentWidth >= 64 &&
          chunk(` · ${detail.runtimeMode} · ${relativeTime(detail.updatedAt)}`, {
            fg: palette.dim,
          }),
      ),
    },
  );
}

/** The key of the row that stands for a turn's items that are not loaded. */
export const REST_OF_TURN_KEY = "pager:turn";

interface RowContext {
  readonly commitDiffs: boolean;
  readonly keyName: KeyNameOf;
  /** Pending approvals by the timeline entry of the call each waits on. */
  readonly approvalFor: ReadonlyMap<string, PendingApproval>;
  /** The requests a row has been drawn for, filled as rows are drawn. */
  readonly drawnApprovals: Set<string>;
  readonly activeApprovalId: string | null;
  readonly answeringApprovals: ReadonlyMap<string, string>;
  readonly failedApprovals: ReadonlyMap<string, string>;
  readonly pendingApprovals: ReadonlyArray<PendingApproval>;
  /** Whether what comes before the loaded history is on its way, or did not arrive. */
  readonly olderTurns: "idle" | "loading" | "failed";
  readonly palette: Palette;
  readonly width: number;
  readonly view: TimelineView;
  readonly openTurns: ReadonlySet<string>;
  readonly copied: string | null;
  readonly threadTitle: (threadId: string) => string | null;
  readonly openableTitle: (threadId: string) => string | null;
  /** The turn a usage limit stopped: its calls stay grouped above the limit's row. */
  readonly limitedTurn: string | null;
  readonly agentName: string;
  readonly marked: TimelineMark | null;
  readonly automations: Pick<AutomationTitles, "title" | "environmentId"> | null;
  readonly threadEffort: (threadId: string, model: string | null) => string | null;
  readonly checkpointByMessage: Map<string, OrchestrationCheckpointSummary>;
  readonly attachments: AttachmentPreviews["get"];
  readonly cellPixels: CellPixels;
  readonly diagrams: ((source: string) => MermaidRenderResult | undefined) | null;
  readonly codeColours: CodeColouring | undefined;
  readonly workspaceRoot: string | null;
  readonly commandOutput: (itemId: string) => CommandOutput | { readonly failed: true } | null;
  /** Whether the call that launched background work can be shown: it is loaded, or may be further up. */
  readonly launchHeld: (task: TuiBackgroundTask) => boolean;
  /** The thread's workers, as the agents panel lists them. */
  readonly subagents: ReadonlyArray<TuiSubagent>;
  readonly nowMs: number;
  readonly timestampFormat: TimestampFormat;
  /** The replies that end a settled turn, which carry its time and actions. */
  readonly withMeta: ReadonlySet<string>;
  /** Whether a call of the turn returned an MCP App, which is what the turn has to show. */
  readonly rendered: (turnId: string | null) => boolean;
}

const UNAVAILABLE_ATTACHMENT: AttachmentPreview = {
  link: { state: "unavailable" },
  image: null,
  draws: false,
};

// The web bounds conversation previews to a ~206x220px grid cell; terminal
// cells are chunky, so the TUI gets twice that pixel box and scales down into
// it (never up).
const PREVIEW_MAX_WIDTH_PX = 420;
const PREVIEW_MAX_HEIGHT_PX = 440;
// Images sent without words, at twice the web's sizes for the same reason.
const TILE_HEIGHT_PX = 384;
const TILE_MIN_WIDTH_PX = 192;
const TILE_LOADING_WIDTH_PX = 512;
const COLLAGE_WIDTH_PX = 640;
/** The least room the link part of an attachment line keeps before it is clipped. */
const ATTACHMENT_TAIL_MIN = 8;
/** Room a user bubble keeps for an attachment line's link/state tail. */
const ATTACHMENT_TAIL_WIDTH = 28;

type ImageAttachment = SentAttachment;
type FileAttachment = ImageAttachment & { readonly type: "file"; readonly mimeType: string };

/**
 * `2.0 MB`, `12 KB`, `300 B`: an attachment's size in the unit it rounds to. A size
 * that rounds to 1024 KB reads in MB, never "1024 KB" (upstream #29165). Megabytes
 * take a decimal under ten.
 */
export function attachmentSize(bytes: number): string {
  const kilobytes = Math.round(bytes / 1024);
  if (kilobytes >= 1024) {
    const megabytes = bytes / (1024 * 1024);
    return `${megabytes < 10 ? megabytes.toFixed(1) : Math.round(megabytes)} MB`;
  }
  return bytes >= 1024 ? `${kilobytes} KB` : `${bytes} B`;
}

/** A file's kind as people say it: its extension (`PDF`), else its mime subtype. */
function fileKind(file: Pick<FileAttachment, "name" | "mimeType">): string {
  const extension = /\.([a-z0-9]{1,8})$/i.exec(file.name)?.[1];
  const subtype = file.mimeType.split("/")[1]?.split(/[+;]/)[0];
  return (extension ?? subtype ?? file.mimeType).toUpperCase();
}

/** `PDF · 2.0 MB`. */
const fileDetails = (file: FileAttachment) =>
  `${fileKind(file)} · ${attachmentSize(file.sizeBytes)}`;

/** `▤ name · PDF · 2.0 MB`: what a sent file is called. */
export function fileLabel(file: FileAttachment): string {
  return `${sentGlyph(file)} ${sentName(file)} · ${file.sending ? SENDING : fileDetails(file)}`;
}

/**
 * What a message's input intent reads as; a plain turn start says nothing, and so does a
 * message that waited in the queue (upstream #21474): once sent it is just the next turn's.
 */
function intentMarker(intent: TuiMessageIntent | undefined): string | null {
  if (intent === "steer") return "Steered the active turn";
  if (intent === "promoted_queued_to_steer") {
    return "Originally queued, then promoted to steer the active turn";
  }
  return null;
}

/** How a message reached the agent, or what its steer still waits for. */
function sentMarker(message: object, agentName: string): string | null {
  const { steerPending, steerWaiting, intent } = message as {
    readonly steerPending?: boolean;
    readonly steerWaiting?: boolean;
    readonly intent?: TuiMessageIntent;
  };
  if (steerPending) return `Waiting for ${agentName} to take this steer`;
  if (steerWaiting) return `Waiting for ${agentName} to read this steer`;
  return intentMarker(intent);
}

/** `▣ name · 12 KB`: what an image attachment is called everywhere. */
export function attachmentLabel(attachment: Pick<ImageAttachment, "name" | "sizeBytes">): string {
  // An attachment with no size to tell shows just its name: a tool call's image, whose id is
  // all the MC lists, and any other that arrives without one (it used to claim 1 KB).
  const label = `${TOOL_ICONS.imageView.glyph} ${pathLine(attachment.name)}`;
  if (attachment.sizeBytes <= 0) return label;
  return `${label} · ${attachmentSize(Math.max(1024, attachment.sizeBytes))}`;
}

/** What a sent attachment is called in its row; a kind this build does not know, just its name. */
function attachmentRowLabel(attachment: ImageAttachment | FileAttachment): string {
  if (attachment.type === "file") return fileLabel(attachment as FileAttachment);
  if (attachment.type === "image") return attachmentLabel(attachment);
  return `▤ ${pathLine((attachment as { name: string }).name)}`;
}

/** The attachment's link part: its URL, or why there is none yet. */
function attachmentLinkText(link: AttachmentPreview["link"]): string {
  if (link.state === "ready") return link.url;
  return link.state === "pending" ? "resolving link…" : "link unavailable";
}

/** Cells a preview takes: scaled into the preview box, never up, then into `maxColumns`. */
export function previewCells(
  image: { readonly imageWidth: number; readonly imageHeight: number },
  maxColumns: number,
  cell: CellPixels,
): { readonly columns: number; readonly rows: number } {
  const scale = Math.min(
    1,
    PREVIEW_MAX_WIDTH_PX / image.imageWidth,
    PREVIEW_MAX_HEIGHT_PX / image.imageHeight,
  );
  const columns = Math.min(
    Math.max(1, Math.round((image.imageWidth * scale) / cell.width)),
    Math.max(1, maxColumns),
  );
  const rows = Math.max(
    1,
    Math.round((image.imageHeight / image.imageWidth) * columns * (cell.width / cell.height)),
  );
  return { columns, rows };
}

/**
 * An image attachment: its label and link line (a click opens the link), and
 * the inline preview under it once loaded (a click opens it full size).
 */
function attachmentLines(
  attachment: ImageAttachment | FileAttachment,
  lineWidth: number,
  ctx: RowContext,
): TimelineLine[] {
  if (attachment.type !== "image" && attachment.type !== "file") {
    return [line(styled(chunk(attachmentRowLabel(attachment), { fg: ctx.palette.dim })))];
  }
  const file = attachment.type === "file";
  const label = file ? fileLabel(attachment as FileAttachment) : attachmentLabel(attachment);
  if (attachment.sending) {
    const shown = file ? label : `${label} · ${SENDING}`;
    return [line(styled(chunk(clip(shown, lineWidth), { fg: ctx.palette.dim })))];
  }
  const { link, image } = ctx.attachments(attachment.id, file ? "file" : "image", attachment);
  const linkText = attachmentLinkText(link);
  const tail = image ? `click image to expand · ${linkText}` : linkText;
  const tailWidth = Math.max(ATTACHMENT_TAIL_MIN, lineWidth - Bun.stringWidth(label) - 2);
  const lines = [
    line(
      styled(
        chunk(label, { fg: ctx.palette.accent }),
        chunk(`  ${clip(tail, tailWidth)}`, { fg: ctx.palette.dim }),
      ),
      link.state === "ready" ? "link.open" : null,
      link.state === "ready" ? { url: link.url } : null,
    ),
  ];
  if (image) {
    const cells = previewCells(image, lineWidth - 2, ctx.cellPixels);
    lines.push({
      ...line(styled(), "image.open", { id: attachment.id }),
      image: { id: attachment.id, source: image.source, ...cells },
    });
  }
  return lines;
}

/**
 * The images of a message without words. One keeps its shape at a fixed height; more share one
 * collage, two to a row and an odd last one across it. An image that is not drawn (no graphics
 * in this terminal, or it did not load) has its label and link instead.
 */
function wordlessImageLines(
  images: ReadonlyArray<ImageAttachment>,
  maxWidth: number,
  ctx: RowContext,
): TimelineLine[] {
  const { cellPixels } = ctx;
  const columnsOf = (pixels: number) =>
    Math.min(maxWidth, Math.max(1, Math.round(pixels / cellPixels.width)));
  const rowsOf = (pixels: number) => Math.max(1, Math.round(pixels / cellPixels.height));
  const previewOf = (image: ImageAttachment) => ctx.attachments(image.id, "image", image);
  const drawn = images.filter((image) => previewOf(image).draws);
  const tile = (image: ImageAttachment, columns: number, rows: number): TimelineTile => ({
    id: image.id,
    name: image.name,
    source: previewOf(image).image?.source ?? null,
    columns,
    rows,
  });
  const rows: TimelineTile[][] = [];
  if (drawn.length === 1) {
    const { image } = previewOf(drawn[0]!);
    const pixels = image
      ? Math.max(TILE_MIN_WIDTH_PX, (image.imageWidth / image.imageHeight) * TILE_HEIGHT_PX)
      : TILE_LOADING_WIDTH_PX;
    rows.push([tile(drawn[0]!, columnsOf(pixels), rowsOf(TILE_HEIGHT_PX))]);
  } else {
    const columns = columnsOf(COLLAGE_WIDTH_PX);
    const half = Math.max(1, Math.floor((columns - 1) / 2));
    const height = rowsOf(drawn.length === 2 ? TILE_HEIGHT_PX : TILE_HEIGHT_PX / 2);
    for (let at = 0; at < drawn.length; at += 2) {
      const [left, right] = [drawn[at]!, drawn[at + 1]];
      rows.push(
        right
          ? [tile(left, half, height), tile(right, Math.max(1, columns - 1 - half), height)]
          : [tile(left, columns, height)],
      );
    }
  }
  return [
    ...rows.flatMap((tiles, index) => [
      ...(index > 0 ? [line(styled(chunk(" ")))] : []),
      { ...line(styled()), tiles },
    ]),
    ...images
      .filter((image) => !drawn.includes(image))
      .flatMap((image) => attachmentLines(image, maxWidth, ctx)),
  ];
}

/** Most images drawn below a turn's folded work; the last line opens the ones past them. */
const FOLDED_IMAGES = 4;

/** The images the agent opened in work that is folded, below its row. */
function foldedImageLines(rows: ReadonlyArray<FoldableRow>, ctx: RowContext): TimelineLine[] {
  const images = openedImages(rows, ctx.workspaceRoot);
  if (images.length === 0) return [];
  const more = images.length - FOLDED_IMAGES;
  const words = styled(
    chunk(`… ${more} more image${more === 1 ? "" : "s"}`, { fg: ctx.palette.dim }),
  );
  const next = images[FOLDED_IMAGES];
  return [
    ...wordlessImageLines(images.slice(0, FOLDED_IMAGES), ctx.width, ctx),
    ...(next ? [line(words, "image.open", { id: next.id })] : []),
  ];
}

const drawnWidth = (drawn: TimelineLine): number =>
  drawn.tiles
    ? drawn.tiles.reduce((sum, { columns }) => sum + columns, drawn.tiles.length - 1)
    : partsWidth(drawn);

/** What a message is sent with outside its bubble: images side by side, videos, and cards. */
function sentLines(
  sent: ReadonlyArray<ImageAttachment | FileAttachment>,
  width: number,
  ctx: RowContext,
): TimelineLine[] {
  const images = sent.filter(({ type }) => type === "image");
  return [
    ...(images.length > 0 ? wordlessImageLines(images, width, ctx) : []),
    ...sent
      .filter(({ type }) => type !== "image")
      .flatMap((file) =>
        isCard(file)
          ? fileCard(file, fileDetails(file as FileAttachment), width, ctx.palette)
          : attachmentLines(file, width, ctx),
      ),
  ];
}

function pushRow(items: TimelineItem[], row: TimelineRow, ctx: RowContext, burst: Burst): void {
  if (row.kind === "notice") {
    items.push(item(row.id, "notice", ctx.width, noticeLines(row.entry, ctx), { marginBottom: 1 }));
    return;
  }
  if (row.kind === "missing") {
    pushMissing(items, row.missing, ctx);
    return;
  }
  if (row.kind !== "turn-fold") {
    pushFoldable(items, row, ctx, null, burst);
    return;
  }
  const expanded = ctx.view.expandedFolds.has(row.id) !== ctx.openTurns.has(row.turnId);
  items.push(
    item(
      row.id,
      "fold",
      ctx.width,
      [
        line(
          styled(chunk(`${expanded ? "▾" : "▸"} ${row.label}`, { fg: ctx.palette.dim })),
          "timeline.fold.toggle",
          { id: row.id },
        ),
        ...(row.compacted && !expanded
          ? [line(styled(chunk(`  ${row.compacted}`, { fg: ctx.palette.dim })))]
          : []),
        ...(expanded ? [] : foldedImageLines(row.hiddenRows, ctx)),
      ],
      { marginTop: 1 },
    ),
  );
  // The work of a turn that starts open starts open too: it shows where the turn stopped.
  const settled = {
    startsOpen: ctx.openTurns.has(row.turnId) && row.turnId !== ctx.limitedTurn,
  };
  if (!expanded) return;
  if (row.missing > 0) pushMissing(items, row.missing, ctx);
  for (const hidden of row.hiddenRows) pushFoldable(items, hidden, ctx, settled);
}

/** The items a turn ran before the loaded ones: how many, and the way to load them. */
function pushMissing(items: TimelineItem[], missing: number, ctx: RowContext): void {
  const what = `${missing} earlier item${missing === 1 ? "" : "s"} of this turn`;
  const text =
    ctx.olderTurns === "loading"
      ? chunk(`▴ Loading ${what}…`, { fg: ctx.palette.dim })
      : ctx.olderTurns === "failed"
        ? chunk(`▴ Could not load ${what} · Retry`, { fg: ctx.palette.error })
        : chunk(`▴ Load ${what}`, { fg: ctx.palette.dim });
  items.push(
    item(REST_OF_TURN_KEY, "pager", ctx.width, [line(styled(text), "timeline.turn.load")], {
      marginBottom: 1,
    }),
  );
}

/** An extension's notification on its own: every line of it, wrapped under its mark. */
function noticeLines(entry: WorkLogEntry, ctx: RowContext): TimelineLine[] {
  const message = typeof entry.item?.message === "string" ? entry.item.message : entry.label;
  // MCs between #4267 and `tone` saved a warning as the notice's level.
  const warns = entry.item?.tone === "warning" || entry.item?.level === "warning";
  const mark = warns
    ? chunk("⚠ ", { fg: ctx.palette.warning })
    : chunk("• ", { fg: ctx.palette.dim });
  return wrapCells(message, Math.max(1, ctx.width - 2)).map((text, index) =>
    line(styled(index === 0 ? mark : chunk("  "), chunk(text))),
  );
}

/**
 * A row of the conversation; a `settled` turn's work reads as a summary, unless
 * it is one call, which reads as itself.
 */
function pushFoldable(
  items: TimelineItem[],
  row: FoldableRow,
  ctx: RowContext,
  settled: { readonly startsOpen: boolean } | null = null,
  burst: Burst | null = null,
): void {
  const { palette, width } = ctx;
  if (row.kind === "work") {
    const lines =
      settled && row.groupedEntries.length > 1
        ? summarizedGroupLines(row.id, row.groupedEntries, ctx, settled.startsOpen)
        : workGroupLines(row.id, row.groupedEntries, ctx);
    items.push(item(row.id, "work", width, lines, { marginBottom: 1 }));
    return;
  }
  const message = row.message;
  // A sent message's quotes are drawn as their own lines, under the user's words.
  const text = drawnMessageText(message);
  const sent = message.role === "user" ? splitCitations(text) : { words: text, citations: [] };
  const attached = (message.attachments ?? []).length > 0;
  // An agent's reply that ended without a word says so, unless something else of it is shown.
  const ended = message.role === "assistant" && !message.streaming;
  const nothing = ended ? "(empty response)" : "…";
  const rawBody =
    sent.words.trim().length > 0
      ? sent.words
      : sent.citations.length > 0 || attached || (ended && ctx.rendered(message.turnId))
        ? ""
        : nothing;
  const body = linkifyTimelineUrls(rawBody);
  const quotes = sent.citations;
  // Images draw (when the terminal can) and files list; a kind this build does not know is
  // listed by its name alone, with nothing to open.
  const images: Array<ImageAttachment | FileAttachment> = [
    ...(message.attachments ?? []).filter((attachment) => attachment.type === "image"),
    ...(message.attachments ?? []).filter((attachment) => attachment.type === "file"),
    ...(message.attachments ?? []).filter(
      (attachment) => attachment.type !== "image" && attachment.type !== "file",
    ),
  ] as never;

  if (message.role === "user") {
    // MessagesTimeline's bubble: its longest line plus chrome, at most some 80% of
    // the column, and wide enough for an attachment's label, link and preview.
    const maxBubble = Math.max(8, Math.round(width * 0.8));
    // The agent was given nothing from above this line.
    if ((message as { startsSession?: boolean }).startsSession)
      items.push(
        item(
          `${row.id}:session`,
          "notice",
          width,
          [line(styled(chunk(ruled("New session", width), { fg: palette.dim })))],
          { marginTop: 1 },
        ),
      );
    // The model or effort that changed with this message, in the MC's words.
    const change = (message as { selectionChange?: string }).selectionChange;
    if (change) items.push(markItem(`${row.id}:selection`, change, ctx));
    const longest = rawBody
      .split("\n")
      .reduce((max, text) => Math.max(max, Bun.stringWidth(text)), 1);
    const other = sentByOther(message);
    // What another agent or an automation sent is one bubble; a kind of its own stays in it too.
    const { above, inside, alone, voices } =
      other === null
        ? placeSent(images, body !== "" || quotes.length > 0)
        : body === "" && quotes.length === 0 && images.every(({ type }) => type === "image")
          ? { above: [], inside: [], alone: images, voices: [] }
          : { above: [], inside: images, alone: [], voices: [] };
    const attachmentMinWidth =
      inside.length > 0
        ? Math.min(
            maxBubble,
            Math.max(
              inside.reduce(
                (max, attachment) => Math.max(max, Bun.stringWidth(attachmentRowLabel(attachment))),
                0,
              ) +
                2 +
                ATTACHMENT_TAIL_WIDTH,
              Math.round(PREVIEW_MAX_WIDTH_PX / ctx.cellPixels.width),
            ) + 4,
          )
        : 1;
    // A message another agent sent says which thread it came from, and opens it.
    const senderThreadId = other
      ? undefined
      : (message as { senderThreadId?: string }).senderThreadId;
    const sender = senderThreadId
      ? `↩ from ${ctx.threadTitle(senderThreadId) ?? "another agent"}`
      : null;
    // A message waiting for its turn says so, and where it stands in line.
    const queued = (message as { queued?: TuiQueuedMessage }).queued;
    // A message HAL-C2 sent the agent itself says so; an automation's is named by its line.
    const byHalC2 =
      !other && (message as { sentByHalC2?: boolean }).sentByHalC2
        ? queued
          ? "Sent by HAL-C2"
          : "↩ from HAL-C2"
        : null;
    const waiting = queued ? queuedLabel(queued) : null;
    // A message that has gone out says how it reached the agent.
    const steer = message as { steerPending?: boolean; steerWaiting?: boolean };
    const marked = sentMarker(message, ctx.agentName);
    // Of steers sent back to back, only the first says so; one still waiting says that.
    const repeats =
      burst?.after != null &&
      !steer.steerPending &&
      !steer.steerWaiting &&
      sentMarker(burst.after, ctx.agentName) === marked;
    const marker = repeats ? null : marked;
    const outgoing = (message as { outgoing?: OutgoingRow }).outgoing;
    const canCollapse = other === null && shouldCollapseUserMessage(rawBody);
    const expanded = ctx.view.expandedMessages.has(message.id);
    // What an automation or another agent sent is one line until it is opened.
    const header = other
      ? otherHeader(
          {
            id: message.id,
            sender: other,
            title: titleOfSender(other, ctx),
            text: sent.words,
            attachments: images.length,
            open: expanded,
          },
          maxBubble - 4,
          palette,
        )
      : null;
    const actions = other && expanded ? otherActions(message, other, queued != null, ctx) : null;
    const toggle = expanded ? "⌃ Show less" : "⌄ Show full message";
    const bubbleWidth = Math.max(
      attachmentMinWidth,
      Math.min(
        width,
        maxBubble,
        Math.max(
          longest,
          sender ? Bun.stringWidth(sender) : 0,
          header ? drawnWidth(header) : 0,
          actions ? partsWidth(actions) : 0,
          byHalC2 ? Bun.stringWidth(byHalC2) : 0,
          waiting ? Bun.stringWidth(waiting) + queuedControlsWidth(queued!) : 0,
          marker && !waiting ? Bun.stringWidth(marker) : 0,
          outgoing ? Bun.stringWidth(`${outgoing.note} · ${TAKE_BACK}`) : 0,
          ...quotes.map(quoteWidth),
        ) + 4,
      ),
    );
    if (header && !expanded) {
      const above = [
        ...(waiting && queued ? [queuedLine(waiting, queued, palette)] : []),
        ...(steer.steerPending || steer.steerWaiting
          ? [line(styled(chunk(marker!, { fg: palette.dim })))]
          : []),
      ];
      const folded = Math.max(drawnWidth(header), ...above.map(partsWidth)) + 4;
      items.push(
        item(row.id, "message", Math.min(width, folded), [...above, header], {
          align: "right",
          boxed: true,
          marginBottom: 1,
        }),
      );
      return;
    }
    const innerWidth = Math.max(1, bubbleWidth - 4);
    // What stands around right-to-left words stands on their side.
    const written = [body, ...quotes.map(({ text }) => text)]
      .filter((text) => text !== "")
      .join("\n");
    const rtl = readsRtl(proseChunks(written));
    const beside = (lines: TimelineLine[]) => (rtl ? lines.map((one) => ({ ...one, rtl })) : lines);
    const drawBody = () =>
      markdownBlockLines(body, palette, innerWidth, false, undefined, undefined, true).map(
        (block) => textLine(block, ctx.commitDiffs),
      );
    const { lines: bodyLines, row: markedRow } =
      body === "" ? { lines: [], row: 0 } : markedLines(message.id, innerWidth, ctx, drawBody);
    // What was sent without words stands on its own, with no bubble behind it.
    const bare = alone.length > 0;
    const quoted = quotes.flatMap((quote, index) =>
      quoteLines(quote, innerWidth, palette).map(({ text, rtl }) => ({
        ...line(text, "citation.open", { messageId: message.id, index }),
        ...(rtl && { rtl }),
      })),
    );
    const imageLines = bare
      ? sentLines(alone, maxBubble, ctx)
      : beside(
          inside.flatMap((attachment) => attachmentLines(attachment, Math.max(8, innerWidth), ctx)),
        );
    const head = [
      ...(waiting && queued ? [queuedLine(waiting, queued, palette)] : []),
      ...(marker && !waiting ? [line(styled(chunk(marker, { fg: palette.dim })))] : []),
      ...(outgoing ? [outgoingLine(outgoing, innerWidth, palette)] : []),
      ...(header ? [header] : []),
      ...(sender && senderThreadId
        ? [
            line(styled(chunk(sender, { fg: palette.dim })), "thread.open", {
              key: threadKey(senderThreadId),
            }),
          ]
        : []),
      ...(byHalC2 ? [line(styled(chunk(byHalC2, { fg: palette.dim })))] : []),
      ...imageLines,
      ...(imageLines.length > 0 && !bare && rawBody.length + quotes.length > 0
        ? [line(styled(chunk("")))]
        : []),
    ];
    const collapsed = canCollapse && !expanded;
    const shown = collapsed ? clipRows(bodyLines, innerWidth) : bodyLines;
    const marginTop = burst?.after ? 0 : 1;
    /** What it was sent with that has a place outside its bubble. */
    const apart = (key: string, lines: TimelineLine[], boxed: boolean, top: number) => {
      const wide = Math.max(...lines.map(drawnWidth)) + (boxed ? 4 : 0);
      const placed = { align: "right", boxed, marginTop: top } as const;
      items.push(item(key, "message", Math.min(maxBubble, wide), lines, placed));
    };
    if (above.length > 0)
      apart(`media:${message.id}`, sentLines(above, maxBubble, ctx), false, marginTop);
    items.push(
      item(
        row.id,
        "message",
        bare
          ? Math.min(
              maxBubble,
              Math.max(
                ...head.map(drawnWidth),
                waiting ? Bun.stringWidth(waiting) + queuedControlsWidth(queued!) : 0,
              ),
            )
          : bubbleWidth,
        [
          ...head,
          ...shown,
          ...quoted,
          ...(actions ? [actions] : []),
          ...(canCollapse
            ? [
                line(styled(chunk(toggle, { fg: palette.dim })), "timeline.message.toggle", {
                  id: message.id,
                }),
              ]
            : []),
        ],
        {
          align: "right",
          boxed: !bare,
          marginTop: above.length > 0 ? 0 : marginTop,
          // Under the border and what stands above the text.
          ...(markedRow === null
            ? {}
            : { marked: 1 + markedRow + head.reduce((n, l) => n + (l.image?.rows ?? 1), 0) }),
          clip: collapsed
            ? {
                from: head.length,
                to: head.length + shown.length,
                rows: COLLAPSED_USER_MESSAGE_ROWS,
              }
            : null,
        },
      ),
    );
    for (const voice of voices)
      apart(`voice:${voice.id}`, attachmentLines(voice, maxBubble - 4, ctx), true, 0);
    if (outgoing) return;
    const stamp = stampLine(message.createdAt, ctx);
    items.push(
      item(`stamp:${message.id}`, "stamp", Bun.stringWidth(plainText(stamp.text)), [stamp], {
        align: "right",
        marginBottom: burst?.continues ? 0 : 1,
      }),
    );
    return;
  }

  const imageLines = images.flatMap((attachment) => attachmentLines(attachment, width, ctx));
  const meta = ctx.withMeta.has(message.id) && !message.streaming;
  const checkpoint = ctx.checkpointByMessage.get(message.id);
  const { lines: reply, row: markedRow } =
    body === ""
      ? { lines: [], row: null }
      : markedLines(message.id, width, ctx, () =>
          replyLines(message.id, body, message.streaming, ctx),
        );
  const lines = [
    ...reply,
    ...(imageLines.length > 0 && reply.length > 0 ? [line(styled(chunk("")))] : []),
    ...imageLines,
    ...(meta ? [replyMetaLine(message, ctx)] : []),
  ];
  if (lines.length > 0)
    items.push(
      item(row.id, "message", width, lines, {
        marginTop: 1,
        marginBottom: checkpoint ? 0 : 1,
        ...(markedRow === null ? {} : { marked: markedRow }),
      }),
    );
  if (checkpoint) {
    items.push(
      item(`files:${message.id}`, "files", width, changedFilesLines(checkpoint, ctx), {
        marginTop: 1,
        marginBottom: 1,
      }),
    );
  }
}

/**
 * The replies that carry their turn's time and actions: each turn's last one, once
 * the turn is no longer running (commentary would otherwise flash a time mid-work).
 * Replies outside any turn count as one turn until the user's next message.
 */
function repliesWithMeta(detail: OrchestrationThread): Set<string> {
  const last = new Map<string, string>();
  let asked = 0;
  for (const message of detail.messages) {
    if (message.role === "user") asked += 1;
    if (message.role === "assistant") last.set(message.turnId ?? `asked:${asked}`, message.id);
  }
  const running = isWorking(detail) ? (detail.latestTurn?.turnId ?? null) : null;
  return new Set([...last].filter(([turn]) => turn !== running).map(([, id]) => id));
}

/** When a message was sent; a click shows its full time. */
function stampLine(sentAt: string, ctx: RowContext): TimelineLine {
  return line(
    styled(
      chunk(formatDayAwareTimestamp(sentAt, ctx.timestampFormat, ctx.nowMs), {
        fg: ctx.palette.dim,
      }),
    ),
    "timeline.stamp",
    { full: formatChatTimestampTooltip(sentAt, ctx.timestampFormat) },
  );
}

/**
 * Under a turn's last reply: copy it, the model that answered when the provider named
 * one other than the pick (the adapter marks it), and when it was written.
 */
function replyMetaLine(
  message: OrchestrationThread["messages"][number],
  ctx: RowContext,
): TimelineLine {
  const key = `${message.id}:reply`;
  const copied = ctx.copied === key;
  const served = (message as { servedModel?: string }).servedModel;
  const dot = { text: styled(chunk(" · ", { fg: ctx.palette.dim })), action: "", payload: null };
  return {
    ...line(styled(chunk(""))),
    parts: [
      {
        text: styled(
          chunk(copied ? "✓ Copied" : "⧉ Copy", {
            fg: copied ? ctx.palette.success : ctx.palette.dim,
          }),
        ),
        action: "timeline.copy",
        payload: { key, text: message.text, label: "Reply" },
      },
      dot,
      ...(served
        ? [{ text: styled(chunk(served, { fg: ctx.palette.dim })), action: "", payload: null }, dot]
        : []),
      {
        text: styled(
          chunk(formatDayAwareTimestamp(message.updatedAt, ctx.timestampFormat, ctx.nowMs), {
            fg: ctx.palette.dim,
          }),
        ),
        action: "timeline.stamp",
        payload: { full: formatChatTimestampTooltip(message.updatedAt, ctx.timestampFormat) },
      },
    ],
  };
}

/**
 * The lines `draw` gives for a message `width` cells wide, with the mark on it drawn, and the
 * row of them that is on (null when the mark is on another message). The message with the mark
 * keeps its links' written labels: they are what was quoted, or found.
 */
function markedLines(
  messageId: string,
  width: number,
  ctx: RowContext,
  draw: () => TimelineLine[],
): { readonly lines: ReadonlyArray<TimelineLine>; readonly row: number | null } {
  if (ctx.marked?.messageId !== messageId) return { lines: draw(), row: null };
  const lines = withLinkLabels(null, draw);
  const { place } = ctx.marked;
  const plain = lines.map((entry) => plainText(entry.text));
  const span =
    place &&
    ("query" in place
      ? findMatch(plain, place.query, place.occurrence)
      : findQuote(plain, place.needle, place.nth));
  if (!span) return { lines, row: 0 };
  return {
    lines: lines.map((entry, index) => {
      const text = highlightSpan(entry.text, index, span, ctx.palette.selectedBg);
      return text === entry.text ? entry : { ...entry, text };
    }),
    row: wrappedRow(plain, span.from, width),
  };
}

/**
 * A reply's Markdown as lines. A click on a code block copies its source; a
 * table is followed by a row that copies it as Markdown or CSV; one with words too long to
 * fit slides sideways. A code block with a line wider than the timeline
 * wraps it, or with wrap off cuts it at the edge (the copy keeps the whole line). A Mermaid diagram is drawn in
 * characters when the MC can, its title switching to its source and back; a
 * click on it copies its source. What was just copied shows it. A finished one-line
 * shell block offers to run its command in the thread's terminal (shellRun.ts).
 */
function replyLines(
  messageId: string,
  body: string,
  streaming: boolean,
  ctx: RowContext,
): TimelineLine[] {
  const { palette, width } = ctx;
  const tableKey = (index: number) => `${messageId}:table:${index}`;
  const diagramKey = (index: number) => `${messageId}:diagram:${index}`;
  const blocks = markdownBlockLines(
    body,
    palette,
    width,
    true,
    ctx.diagrams
      ? {
          get: ctx.diagrams,
          showSource: (index) => ctx.view.diagramSources.has(diagramKey(index)),
        }
      : undefined,
    ctx.codeColours,
  );
  const lines: TimelineLine[] = [];
  // Code blocks with a line wider than the timeline: the only ones wrap makes a difference to,
  // by the width of their widest line.
  const wide = new Map<number, number>();
  for (const block of blocks) {
    if (!block.code || block.diagram) continue;
    const cells = textCells(block.text);
    if (cells > width) wide.set(block.code.index, Math.max(wide.get(block.code.index) ?? 0, cells));
  }
  // With wrap off the block slides as one through a window between its two edge markers:
  // ‹ once it is panned in, › on a line with more past the right edge.
  const window = width - 2;
  blocks.forEach((block, position) => {
    if (block.code) {
      const key = `${messageId}:code:${block.code.index}`;
      const unwrapped = !block.diagram && ctx.view.unwrappedCode.has(key);
      const widest = wide.get(block.code.index) ?? 0;
      const farthest = Math.max(0, widest - window);
      const at = Math.min(farthest, ctx.view.codeOffsets.get(key) ?? 0);
      const slid = unwrapped && widest > 0;
      const shown = slid ? slideChunks(block.text, at, window, palette.dim) : block.text;
      const text =
        ctx.copied === key
          ? { chunks: shown.chunks.map((part) => ({ ...part, fg: palette.success })) }
          : shown;
      const label = block.diagram ? "Diagram source" : "Code block";
      const command = runnableShellCommand(block.code, streaming);
      const toggle = command
        ? {
            text: styled(chunk("▶ Run", { fg: palette.dim })),
            action: "timeline.code.run",
            payload: { command },
          }
        : block.diagram?.title && block.diagram.drawable
          ? {
              text: styled(
                chunk(
                  ctx.view.diagramSources.has(diagramKey(block.diagram.index))
                    ? "⇄ Drawing"
                    : "⇄ Source",
                  { fg: palette.dim },
                ),
              ),
              action: "timeline.diagram.toggle",
              payload: { key: diagramKey(block.diagram.index) },
            }
          : null;
      lines.push({
        ...line(text, "timeline.copy", { key, text: block.code.source, label }, toggle),
        ...(slid ? { pan: key } : {}),
        ...(block.diagram && { whole: true }),
      });
      // Under a code block with a line past the edge: whether that line wraps or is cut.
      if (widest > 0 && blocks[position + 1]?.code?.index !== block.code.index) {
        lines.push({
          ...line(styled(chunk(""))),
          parts: [
            {
              text: styled(
                chunk(
                  `${ctx.view.codeFocus === key ? "▸ " : ""}${unwrapped ? wrapOff(ctx.keyName) : "↩ Wrap: on"}`,
                  { fg: palette.dim },
                ),
              ),
              action: "timeline.code.wrap",
              payload: { key, farthest },
            },
          ],
        });
      }
      return;
    }
    const table = block.table;
    if (!table) return void lines.push(textLine(block, ctx.commitDiffs));
    const key = tableKey(table.index);
    // Every line of a table is as wide as the table.
    const farthest = textCells(block.text) > width ? textCells(block.text) - window : 0;
    const at = Math.min(farthest, ctx.view.codeOffsets.get(key) ?? 0);
    lines.push(
      farthest === 0
        ? textLine(block, ctx.commitDiffs)
        : {
            ...textLine(block, ctx.commitDiffs),
            text: slideChunks(block.text, at, window, palette.dim),
            pan: key,
          },
    );
    if (blocks[position + 1]?.table?.index === table.index) return;
    const part = (label: string, action: string, payload: unknown) => ({
      text: styled(chunk(label, { fg: palette.dim })),
      action,
      payload,
    });
    const copyPart = (format: "Markdown" | "CSV", text: string) => {
      const copyKey = `${key}:${format}`;
      return ctx.copied === copyKey
        ? {
            text: styled(chunk(`✓ Copied ${format}`, { fg: palette.success })),
            action: "timeline.copy",
            payload: { key: copyKey, text, label: "Table" },
          }
        : part(`⧉ ${format}`, "timeline.copy", { key: copyKey, text, label: "Table" });
    };
    lines.push({
      ...line(styled(chunk(""))),
      parts: [
        copyPart("Markdown", tableToMarkdown(table.table)),
        part(" · ", "", null),
        copyPart("CSV", tableToCsv(table.table)),
        ...(farthest > 0
          ? [
              part(" · ", "", null),
              part(`⇥ ${pansWith(ctx.keyName) ?? "Pan"}`, "timeline.code.pan", {
                key,
                by: 1,
                farthest,
              }),
            ]
          : []),
      ],
    });
  });
  return lines;
}

/**
 * The lines a collapsed message mounts: enough to fill its clipped rows
 * (counting soft-wrapped rows), the last one possibly cut by the clip.
 */
function clipRows(lines: ReadonlyArray<TimelineLine>, innerWidth: number): TimelineLine[] {
  const kept: TimelineLine[] = [];
  let rows = 0;
  for (const entry of lines) {
    if (rows >= COLLAPSED_USER_MESSAGE_ROWS) break;
    kept.push(entry);
    const cells = Bun.stringWidth(plainText(entry.text));
    rows += Math.max(1, Math.ceil(cells / Math.max(1, innerWidth)));
  }
  return kept;
}

const previousCalls = (count: number) => `+${count} previous tool call${count === 1 ? "" : "s"}`;

/** Reasoning the agent is still writing, whose row reads "Thinking". */
const isThinkingEntry = ({ item }: WorkLogEntry) =>
  item?.type === "reasoning" && (item.streaming === true || item.status === "running");

/**
 * What a folded live row says above the call that runs now: the first sentence of the agent's
 * latest thought. Null when nothing runs, or when the agent has thought nothing in words.
 */
function liveThought(entries: ReadonlyArray<WorkLogEntry>, ctx: RowContext) {
  const call = entries.findLast(
    ({ item }) =>
      item !== undefined &&
      item.type !== "reasoning" &&
      (item.status === "running" || item.status === "pending"),
  );
  // These have a row of their own that never folds.
  if (!call || call.childThreadId || ctx.approvalFor.has(call.id)) return null;
  for (let index = entries.length - 1; index >= 0; index -= 1) {
    const entry = entries[index]!;
    if (entry.item?.type !== "reasoning" || typeof entry.item.text !== "string") continue;
    const words = firstSentence(entry.item.text);
    if (words === null) continue;
    const text = clip(`${workLogIcon(entry)} ${words}`, Math.max(8, ctx.width));
    return { call, text: styled(chunk(text, { fg: ctx.palette.dim })) };
  }
  return null;
}

function workGroupLines(
  id: string,
  entries: ReadonlyArray<WorkLogEntry>,
  ctx: RowContext,
): TimelineLine[] {
  const { palette } = ctx;
  const hasOverflow = entries.length > MAX_VISIBLE_WORK_LOG_ENTRIES;
  const expanded = ctx.view.expandedGroups.has(id);
  // Folded, the live row is the latest call; a subagent's row never folds, so its
  // state stays in view.
  // Nor does a call waiting for approval.
  const thought = hasOverflow && !expanded ? liveThought(entries, ctx) : null;
  const visible =
    hasOverflow && !expanded
      ? entries.filter(
          (entry, index) =>
            (thought
              ? entry === thought.call
              : index >= entries.length - MAX_VISIBLE_WORK_LOG_ENTRIES) ||
            entry.childThreadId ||
            ctx.approvalFor.has(entry.id),
        )
      : entries;
  const hidden = entries.length - visible.length - (thought ? 1 : 0);
  // The live row of a thought opens the run's calls with the thought under them, and stays
  // above them to close them.
  const live = entries.at(-1);
  if (hasOverflow && !thought && live && isThinkingEntry(live) && (expanded || hidden > 0)) {
    const calls = (expanded ? entries : visible).slice(0, -1);
    const below = calls.flatMap((entry) => callLines(entry, toolRow(entry, ctx), ctx));
    const head = line(toolRow(live, ctx));
    const toggle = { action: "timeline.workGroup.toggle", payload: { id } };
    const label = expanded ? "⌃ Show fewer tool calls" : previousCalls(hidden);
    const row = line(head.text, toggle.action, toggle.payload, {
      text: styled(chunk(label, { fg: palette.dim })),
      ...toggle,
    });
    return expanded ? [row, ...below, ...thoughtLines(live, ctx)] : [...below, row];
  }
  const shown = visible.map((entry) => callLines(entry, toolRow(entry, ctx), ctx));
  if (hasOverflow && !expanded) {
    const toggle = { action: "timeline.workGroup.toggle", payload: { id } };
    // The count of the folded calls sits beside the latest call, which opens every call.
    if (hidden > 0) {
      const [latest, ...output] = shown.at(-1)!;
      const count = styled(chunk(previousCalls(hidden), { fg: palette.dim }));
      const row = {
        ...line(latest!.text, latest!.action, latest!.payload, { text: count, ...toggle }),
        call: latest!.call!,
      };
      shown[shown.length - 1] = [row, ...output];
    }
    if (!thought) return shown.flat();
    const said = line(thought.text, toggle.action, toggle.payload);
    return visible.flatMap((entry, index) =>
      entry === thought.call ? [said, ...shown[index]!] : shown[index]!,
    );
  }
  const lines = shown.flat();
  if (hasOverflow) {
    lines.push(
      line(
        styled(chunk("  ⌃ Show fewer tool calls", { fg: palette.dim })),
        "timeline.workGroup.toggle",
        {
          id,
        },
      ),
    );
  }
  return lines;
}

/** The files one provider patch touched, with where a renamed one came from. */
function fileChanges(entry: WorkLogEntry): ReadonlyArray<{ path: string; oldPath?: string }> {
  const changes = entry.item?.type === "file_change" ? entry.item.changes : undefined;
  if (!Array.isArray(changes)) return [];
  return changes.flatMap((change) =>
    typeof change?.path === "string"
      ? [
          {
            path: change.path,
            ...(typeof change.oldPath === "string" ? { oldPath: change.oldPath } : {}),
          },
        ]
      : [],
  );
}

/**
 * An answered question: the question with the answer beside it, one row that opens into each
 * question and its answer as the user wrote it, a review comment by its name. The context
 * envelope the provider was sent is not the answer, so it is not shown.
 */
function answeredLines(entry: WorkLogEntry, ctx: RowContext): TimelineLine[] | null {
  const item = entry.item as Partial<OrchestrationV2TurnItem> | undefined;
  if (item?.type !== "user_input_request" || !item.questionAnswer) return null;
  const { answers } = item.questionAnswer;
  const said = (item.questions ?? []).flatMap((question) => {
    const answer = answers[question.id];
    if (answer === undefined) return [];
    const words = replaceComposerContextReferences(
      [answer].flat().map(String).join(", "),
      (reference) => reference.label,
    );
    return [{ question: question.question, answer: words }];
  });
  const [first, ...others] = said;
  if (!first) return null;
  // The answer keeps its room beside a long question.
  const inRow = (text: string) => oneLine(plainLines(text)).trim();
  const more = others.length > 0 ? ` · ${others.length} more` : "";
  const answer = inRow(first.answer);
  const room = Math.min(Bun.stringWidth(answer + more), Math.floor(ctx.width / 2));
  const head = line(
    toolRow(entry, ctx, {
      label: clip(inRow(first.question), Math.max(8, ctx.width - room - 8)),
      preview: `${clip(answer, Math.max(8, Math.floor(ctx.width / 2) - more.length))}${more}`,
    }),
    "timeline.workGroup.toggle",
    { id: entry.id },
  );
  if (!ctx.view.expandedGroups.has(entry.id)) return [head];
  const { text, dim } = ctx.palette;
  const width = Math.max(8, ctx.width - 6);
  return [
    head,
    ...said.flatMap((each) => [
      ...wrapCells(each.question, width).map((row) =>
        line(styled(chunk(`    ${row}`, { fg: dim }))),
      ),
      ...wrapCells(each.answer, width).map((row) =>
        line(styled(chunk(`    ${row}`, { fg: text }))),
      ),
    ]),
  ];
}

function approvalAnchor(
  items: ReadonlyArray<TimelineItem>,
  requestId: string | null,
): TimelineState["approvalAnchor"] {
  for (const { key, lines } of items) {
    const at = lines.findIndex((entry) => entry.approval === requestId);
    if (requestId !== null && at >= 0) return { key, line: at };
  }
  return null;
}

/**
 * The call each pending request waits on, by entry id. Codex names a request after its
 * call; Claude does not, so there the running command the prompt quotes is the one.
 */
function approvalCalls(
  rows: ReadonlyArray<TimelineRow>,
  pending: ReadonlyArray<PendingApproval>,
): Map<string, PendingApproval> {
  const calls = new Map<string, PendingApproval>();
  if (pending.length === 0) return calls;
  const entries = rows
    .flatMap((row): ReadonlyArray<TimelineRow> =>
      row.kind === "turn-fold" ? row.hiddenRows : [row],
    )
    .flatMap((row) => (row.kind === "work" ? row.groupedEntries : []));
  for (const approval of pending) {
    const named = entries.findLast((entry) => isNamedCall(entry.item, approval));
    if (named) calls.set(named.id, approval);
  }
  // A command alone says which call waits only when one running call and one request match.
  const running = entries.filter(
    (entry) => !calls.has(entry.id) && entry.item?.status === "running",
  );
  const unnamed = pending.filter((approval) => ![...calls.values()].includes(approval));
  for (const approval of unnamed) {
    const call = onlyMatch(approval, unnamed, running, (entry, asked) =>
      runsAskedCommand(entry.item, asked),
    );
    if (call) calls.set(call.id, approval);
  }
  return calls;
}

/** The call `asked` is about, if it fits no other call and no other request fits that call. */
function onlyMatch<Call, Request>(
  asked: Request,
  requests: ReadonlyArray<Request>,
  calls: ReadonlyArray<Call>,
  fits: (call: Call, asked: Request) => boolean,
): Call | undefined {
  const [call, another] = calls.filter((candidate) => fits(candidate, asked));
  if (call === undefined || another !== undefined) return undefined;
  return requests.filter((other) => fits(call, other)).length === 1 ? call : undefined;
}

interface Asked {
  readonly requestId: string;
  readonly detail?: string | undefined;
}

/** The call's id is the one the request names (Codex). */
function isNamedCall(item: WorkLogEntry["item"], asked: Asked): boolean {
  if (item?.type !== "command_execution" && item?.type !== "file_change") return false;
  const [, driver, native] = /^runtime-request:([^:]+):(.+)$/.exec(asked.requestId) ?? [];
  return native !== undefined && item.id === `turn-item:${driver}:${native}`;
}

/** The call runs what the request asks about (Claude names no call). */
function runsAskedCommand(item: WorkLogEntry["item"], asked: Asked): boolean {
  const input = item?.type === "command_execution" ? item.input : undefined;
  return (
    typeof input === "string" &&
    (asked.detail === input || asked.detail === `Bash: ${input.slice(0, 400)}`)
  );
}

/**
 * What the limit notice says of its time: when the MC resumes the thread, with the time zone
 * it is told in, else when the limit resets. A plan's own message (`plan`) says the latter itself.
 */
function limitTime(
  limit: NonNullable<TimelineError["usageLimit"]>,
  plan: boolean,
  format: TimestampFormat,
  nowMs: number,
): string {
  if (limit.resume?.scheduled && !limit.settled) {
    // The MC resumes a snoozed thread once it wakes, whichever comes last.
    const until = limit.snoozed?.until;
    const at =
      until && Date.parse(until) > Date.parse(limit.resume.resetAt) ? until : limit.resume.resetAt;
    return ` · Resumes ${formatUpcomingTimestamp(at, format, nowMs)} (${timeZoneName()})`;
  }
  if (!limit.resetAt || plan) return "";
  return Date.parse(limit.resetAt) > nowMs
    ? ` · resets ${formatUpcomingTimestamp(limit.resetAt, format, nowMs)}`
    : ` · reset ${formatDayAwareTimestamp(limit.resetAt, format, nowMs)}`;
}

/** A mark across the timeline ("── High → Low ──"). */
const markItem = (key: string, words: string, { palette, width }: RowContext): TimelineItem =>
  item(key, "notice", width, [line(styled(chunk(ruled(words, width), { fg: palette.dim })))], {
    marginTop: 1,
  });

/** The rows without the usage-limit error the notice below them stands for. */
function withoutLimitRow(
  activities: ReadonlyArray<OrchestrationThreadActivity>,
  error: TimelineError | null | undefined,
): ReadonlyArray<OrchestrationThreadActivity> {
  const run = error?.usageLimit?.endedRunId;
  if (!run) return activities;
  return activities.filter((activity) => {
    const item = (activity.payload as { turnItem?: WorkLogEntry["item"] } | null)?.turnItem;
    return !(
      activity.turnId === run &&
      item?.type === "error" &&
      !item.retry &&
      (item.failure as { readonly class: string }).class === "usage_limit"
    );
  });
}

/**
 * The activities without the approvals that are not rows of their own: a pending
 * one is drawn on its call's row, else in the panel under the timeline, and an
 * approved one whose call is here is said by that row running on.
 */
function withoutApprovalRows(
  activities: ReadonlyArray<OrchestrationThreadActivity>,
  pending: ReadonlyArray<PendingApproval>,
): ReadonlyArray<OrchestrationThreadActivity> {
  const pendingIds = new Set<string>(pending.map((approval) => approval.requestId));
  const items = activities.flatMap((activity) => {
    const item = (activity.payload as { turnItem?: WorkLogEntry["item"] } | null)?.turnItem;
    return item?.type === "command_execution" || item?.type === "file_change" ? [item] : [];
  });
  const decided = activities.flatMap((activity) => {
    const asked = activity.payload as Asked & { status?: string };
    return activity.kind === "approval.resolved" && asked.status === "completed" ? [asked] : [];
  });
  return activities.filter((activity) => {
    if (!activity.kind.startsWith("approval.")) return true;
    const asked = activity.payload as Asked & { status?: string };
    if (activity.kind === "approval.requested") return !pendingIds.has(asked.requestId);
    return !(
      asked.status === "completed" &&
      (items.some((item) => isNamedCall(item, asked)) ||
        onlyMatch(asked, decided, items, runsAskedCommand) !== undefined)
    );
  });
}

/**
 * A call that waits for the user: the whole command, why the provider asks, and the
 * answers, in place of the call's own row.
 */
function approvalLines(
  entry: WorkLogEntry,
  approval: PendingApproval,
  ctx: RowContext,
): TimelineLine[] {
  const { palette } = ctx;
  ctx.drawnApprovals.add(approval.requestId);
  const { requestId } = approval;
  const said = describeApproval(approval, ctx.keyName);
  const count = ctx.pendingApprovals.length;
  const several = count > 1;
  const selected = several && requestId === ctx.activeApprovalId;
  const input = entry.item?.type === "command_execution" ? entry.item.input : undefined;
  const command = typeof input === "string" && input !== "" ? input : (approval.detail ?? "");
  const wrapped = (text: string, fg: Palette["text"]) =>
    wrapCells(text, Math.max(8, ctx.width - 6)).map((row) =>
      line(styled(chunk(`    ${row}`, { fg }))),
    );
  const heading = [
    line(
      styled(
        chunk(selected ? "▸ " : `${workLogIcon(entry)} `, { fg: palette.warning }),
        chunk("Waiting for approval", { fg: palette.warning, bold: true }),
        chunk(` · ${approvalTitle(approval.requestKind)}`, { fg: palette.dim }),
        // Which of several this is, as the panel counts them.
        chunk(several ? `  ${ctx.pendingApprovals.indexOf(approval) + 1}/${count}` : "", {
          fg: palette.dim,
        }),
      ),
    ),
  ];
  const lines = [
    { ...heading[0]!, approval: requestId },
    ...wrapped(command, palette.text),
    ...[said.reason, said.why].filter(Boolean).flatMap((text) => wrapped(text, palette.dim)),
    ...said.warnings.flatMap((warning) => wrapped(warning.text, palette.warning)),
  ];
  if (!said.canRespond) return [...lines, ...wrapped(said.problem, palette.error)];
  if (ctx.answeringApprovals.has(requestId))
    return [...lines, ...wrapped("Sending your answer…", palette.dim)];
  const button = (decision: "accept" | "decline", action: string, fg: Palette["text"]) => {
    const option = said.options.find((entry) => entry.decision === decision);
    if (!option) return [];
    return [
      {
        text: styled(chunk(`[${option.label}]`, { fg, bold: true })),
        action,
        payload: { requestId },
      },
      { text: styled(chunk("  ")), action: "", payload: null },
    ];
  };
  // Why the last answer did not get there stays until the user gives another.
  const failure = ctx.failedApprovals.get(requestId);
  return [
    ...lines,
    ...(failure ? wrapped(failure, palette.error) : []),
    {
      ...line(styled()),
      parts: [
        { text: styled(chunk("    ")), action: "", payload: null },
        ...button("accept", "approval.approve", palette.success),
        ...button("decline", "approval.decline", palette.error),
      ],
    },
    ...wrapped(said.chords.join(" · "), palette.dim),
  ];
}

// A subagent's row opens the thread it works in.
// A file change's row opens its diff, a failed one's too when the MC keeps what it meant to change.
// A command's or a tool call's row opens into what it returned, below the call and muted.
// A failed call whose detail does not fit beside its label gives the detail whole, wrapped, below it.
function callLines(entry: WorkLogEntry, text: StyledText, ctx: RowContext): TimelineLine[] {
  const [head, ...rest] = drawnCall(entry, text, ctx);
  return head ? [{ ...head, call: entry.id }, ...rest] : [];
}

function drawnCall(entry: WorkLogEntry, text: StyledText, ctx: RowContext): TimelineLine[] {
  const approval = ctx.approvalFor.get(entry.id);
  if (approval) return approvalLines(entry, approval, ctx);
  const answered = answeredLines(entry, ctx);
  if (answered) return answered;
  const wrapped = errorDetailRows(entry, ctx);
  const diffItem = opensDiff(entry) ? ("diff.item" as const) : null;
  if (wrapped)
    return [
      line(toolRow(entry, ctx, { label: workLogLabel(entry), preview: null }), diffItem, {
        id: entry.id,
      }),
      ...wrapped.map((row) =>
        line(
          styled(
            chunk(`    ${row}`, {
              fg: entry.tone === "error" ? ctx.palette.error : ctx.palette.dim,
            }),
          ),
        ),
      ),
    ];
  if (entry.childThreadId) {
    // The card names the effort its own thread was given; one nobody stated names none.
    const effort = ctx.threadEffort(entry.childThreadId, entry.model ?? null);
    const row = effort
      ? toolRow(entry, ctx, {
          label: workLogLabel(entry),
          preview: (entry.item?.type === "notification"
            ? [workLogPreview(entry), effort]
            : [effort, workLogPreview(entry)]
          )
            .filter(Boolean)
            .join(" · "),
        })
      : text;
    return [line(row, "thread.open", { key: threadKey(entry.childThreadId) })];
  }
  const read = threadRead(entry, ctx);
  if (read) return read;
  const changes = fileChanges(entry);
  if (diffItem && changes.length > 1) {
    // One patch to several files: a row for each, all opening the patch's diff.
    return changes.map((change) =>
      line(
        toolRow(entry, ctx, {
          label: workspaceRelative(change.path, ctx.workspaceRoot),
          preview: change.oldPath
            ? `from ${workspaceRelative(change.oldPath, ctx.workspaceRoot)}`
            : null,
        }),
        diffItem,
        { id: entry.id },
      ),
    );
  }
  if (diffItem) return [line(text, diffItem, { id: entry.id })];
  if (thoughtOf(entry) !== null) {
    const head = line(text, "reasoning.toggle", { id: entry.id });
    if (!ctx.view.openThoughts.has(entry.id)) return [head];
    const below = thoughtLines(entry, ctx);
    return [{ ...head, opened: { id: entry.id, rows: below[0]!.box!.rows } }, ...below];
  }
  const item = entry.item;
  const counts = searchCounts(item);
  if (counts.length > 0) {
    // A counting search lists each file with its count ("1 match", "3 matches") below the call.
    return [
      line(text),
      ...counts.map((row) =>
        line(
          styled(chunk(`    ${clip(row, Math.max(8, ctx.width - 6))}`, { fg: ctx.palette.dim })),
        ),
      ),
    ];
  }
  if (item?.type === "todo_list" && Array.isArray(item.steps) && item.steps.length > 0)
    return todoLines(entry.id, item.steps, text, ctx);
  if (item?.type === "notification" && typeof item.prompt === "string") {
    const id = entry.id;
    const head = line(text, "timeline.message.toggle", { id });
    if (!ctx.view.expandedMessages.has(id)) return [head];
    return [
      head,
      ...wrapCells(item.prompt, Math.max(8, ctx.width - 6)).map((row) =>
        line(styled(chunk(`    ${row}`, { fg: ctx.palette.dim }))),
      ),
    ];
  }
  return item ? openedCallLines(item, text, ctx) : [line(text)];
}

/**
 * The agent's step list, whose row opens into its steps: one that is done shows only here. A
 * step is done or not: the list above the prompt says which one the agent is at.
 */
function todoLines(
  id: string,
  steps: ReadonlyArray<{ readonly text: string; readonly status: string }>,
  text: StyledText,
  { palette, view, width }: RowContext,
): TimelineLine[] {
  const head = line(text, "timeline.message.toggle", { id });
  if (!view.expandedMessages.has(id)) return [head];
  return [
    head,
    ...steps.map((step) => {
      const done = step.status === "completed";
      return line(
        styled(
          chunk(`    ${done ? STATUS_ICONS.success.glyph : "○"} `, {
            fg: done ? palette.success : palette.dim,
          }),
          chunk(clip(oneLine(step.text), Math.max(8, width - 8)), { fg: palette.dim }),
        ),
      );
    }),
  ];
}

/** The box of what an entry thought; nothing when the provider gave no words. */
function thoughtLines(entry: WorkLogEntry, ctx: RowContext): TimelineLine[] {
  const thought = thoughtOf(entry);
  if (thought === null) return [];
  const { palette, codeColours } = ctx;
  const width = Math.max(8, ctx.width - 6);
  const box = thoughtBox(entry.id, thought, isThinkingEntry(entry), width, palette, codeColours);
  return [{ ...line(styled(chunk(""))), box }];
}

/**
 * Whether a file change's row opens the diff viewer: on the diff the MC keeps for the call, or,
 * once it is done without one (an empty new file), on the word that there is none.
 */
const opensDiff = ({ item }: WorkLogEntry): boolean =>
  item?.type === "file_change" && (item.hasDiff === true || item.status === "completed");

/**
 * A call that read another thread, named by that thread's title now: its row opens the thread,
 * and what the call returned opens beside it. Null for a thread the user cannot open.
 */
function threadRead(entry: WorkLogEntry, ctx: RowContext): TimelineLine[] | null {
  const item = entry.item;
  if (item?.type !== "dynamic_tool" || typeof item.toolName !== "string") return null;
  const threadId = readThreadId(item.toolName, item.input);
  const title = threadId === null ? null : ctx.openableTitle(threadId);
  if (threadId === null || !title) return null;
  const running = item.status === "running" || item.status === "pending";
  const does = running ? "Reading" : callFailed(item) ? "Failed to read" : "Read";
  const text = toolRow(entry, ctx, { label: `${does} thread “${title}”`, preview: null });
  const [head, ...returned] = openedCallLines(item, text, ctx);
  const right = head!.action
    ? {
        text: styled(chunk("output", { fg: ctx.palette.dim })),
        action: head!.action,
        payload: head!.payload,
      }
    : null;
  const opens = line(text, "thread.open", { key: threadKey(threadId) }, right);
  return [head!.opened ? { ...opens, opened: head!.opened } : opens, ...returned];
}

/**
 * A command or a tool call, whose row opens into what it returned: the text the MC keeps for
 * it, asked for once the row opens, and its images, below what the call was given. One with
 * nothing to add to its row does not open.
 */
function openedCallLines(
  item: Readonly<Record<string, unknown>>,
  text: StyledText,
  ctx: RowContext,
): TimelineLine[] {
  const { id } = item;
  const images = toolImages(item, ctx.workspaceRoot);
  const command = item.type === "command_execution";
  const working = item.status === "running" || item.status === "pending";
  // A command prints as it runs; a tool's result comes at its end.
  const returns = command || (item.type === "dynamic_tool" && !working) || images.length > 0;
  if (!returns || typeof id !== "string") return [line(text)];
  const head = line(text, "command.toggle", { id });
  if (!ctx.view.openCommands.has(id)) return [head];
  const output = ctx.commandOutput(id);
  const empty = output !== null && "lines" in output && output.lines.length === 0;
  const given = callInputRows(
    item,
    Math.max(8, ctx.width - 6),
    ctx.codeColours,
    ctx.palette,
    text.chunks.map((part) => part.text).join(""),
  );
  const details = callDetailRows(item, Math.max(8, ctx.width - 6), ctx.codeColours, ctx.palette);
  if (empty && images.length === 0 && !working && given.length + details.length === 0)
    return [line(text)];
  const said = (words: string) => [styled(chunk(`    ${words}`, { fg: ctx.palette.dim }))];
  const body =
    printedRows(output, ctx) ?? (images.length > 0 || !working ? [] : said("No output yet"));
  const below = [
    ...given.map((row) => line(row)),
    ...body.map((row) => line(row)),
    ...images.slice(0, SHOWN_IMAGES).flatMap((image) => attachmentLines(image, ctx.width - 4, ctx)),
    // The rest are marked where they would be, rather than fetched and drawn or left out.
    ...images.slice(SHOWN_IMAGES).flatMap(() => said("[image]").map((row) => line(row))),
    ...(details.length > 0 ? [...said("Details:"), ...details].map((row) => line(row)) : []),
  ];
  const rows = below.reduce((sum, row) => sum + (row.image?.rows ?? 1), 0);
  return [{ ...head, opened: { id, rows } }, ...below];
}

/** What the MC holds of a call's output as rows, or why there are none; null when it printed nothing. */
function printedRows(
  output: ReturnType<RowContext["commandOutput"]>,
  { codeColours, palette, width }: RowContext,
): ReadonlyArray<StyledText> | null {
  if (output === null || !("lines" in output))
    return [
      styled(
        chunk(output === null ? "    Loading output…" : "    Output unavailable", {
          fg: palette.dim,
        }),
      ),
    ];
  return output.lines.length === 0
    ? null
    : outputRows(inItsLanguage(output, codeColours, palette), Math.max(8, width - 6), palette);
}

/** A search's per-file results that carry a count or snippet, as "file  preview". */
function searchCounts(item: Readonly<Record<string, unknown>> | undefined): string[] {
  if (item?.type !== "file_search" || !Array.isArray(item.results)) return [];
  const results = item.results as Array<Record<string, unknown>>;
  // The MC projects a read as a search for the one file it read: no count to list.
  if (results.length === 1 && results[0]?.fileName === item.pattern) return [];
  return results
    .filter((result) => typeof result.fileName === "string" && typeof result.preview === "string")
    .slice(0, 8)
    .map((result) => `${result.fileName}  ${result.preview}`);
}

/** Most images an opened call draws. */
const SHOWN_IMAGES = 8;

/** Most rows an error's detail takes; a longer one ends in a line saying the rest is cut. */
const ERROR_DETAIL_ROWS = 40;

/** A notice the MC titled (`HalC2.ProjectEnvironment`'s, say): its message is there to be read whole. */
const isTitledNotice = (entry: WorkLogEntry) =>
  entry.item?.type === "system_notice" && typeof entry.item.title === "string";

/** A file change that failed, with the provider's reason: as an error, it is there to be read whole. */
const isFailedChange = (entry: WorkLogEntry) =>
  entry.item?.type === "file_change" && typeof entry.item.failure === "string";

/**
 * The rows of an error's, a failed change's or a titled notice's detail when the row's own line would clip it;
 * null when it fits.
 */
function errorDetailRows(entry: WorkLogEntry, ctx: RowContext): string[] | null {
  const detail = entry.detail?.trim();
  if (entry.tone !== "error" && !isTitledNotice(entry) && !isFailedChange(entry)) return null;
  if (!detail || entry.command || entry.childThreadId) return null;
  const fits =
    !detail.includes("\n") &&
    Bun.stringWidth(detail) <=
      Math.max(8, ctx.width - Bun.stringWidth(workLogLabel(entry)) - 8 - toolMark(entry).length);
  if (fits) return null;
  // Wrapping stops past the cap: a huge detail is not wrapped whole on every rebuild.
  const rows = wrapCells(detail, Math.max(8, ctx.width - 6), ERROR_DETAIL_ROWS);
  return rows.length <= ERROR_DETAIL_ROWS
    ? rows
    : [...rows.slice(0, ERROR_DETAIL_ROWS), "… more lines"];
}

/**
 * A finished turn's group of calls: what they did in one sentence, marked when
 * one failed, which opens into every call, labelled by what it did.
 */
function summarizedGroupLines(
  id: string,
  entries: ReadonlyArray<WorkLogEntry>,
  ctx: RowContext,
  startsOpen: boolean,
): TimelineLine[] {
  const { palette } = ctx;
  const summary = summarizeToolCalls(entries.map((entry) => entry.item ?? {}));
  const expanded = ctx.view.expandedGroups.has(id) !== startsOpen;
  const head = line(
    styled(
      chunk(`${expanded ? "▾" : "▸"} ${summary.text}`, { fg: palette.dim }),
      summary.failed && chunk(` ${STATUS_ICONS.failure.glyph}`, { fg: palette.error }),
    ),
    "timeline.workGroup.toggle",
    { id },
  );
  if (!expanded) return [head];
  return [
    head,
    ...entries.flatMap((entry) =>
      callLines(entry, toolRow(entry, ctx, callShown(entry, ctx)), ctx),
    ),
  ];
}

/** How an opened group shows a call: a command as it was typed with its exit code, a file in the workspace relative to it. */
function callShown(
  entry: WorkLogEntry,
  ctx: RowContext,
): { label: string; preview: string | null } | undefined {
  const item = entry.item;
  if (item?.type === "command_execution" && typeof item.input === "string") {
    return {
      // A blank command goes by what the call is.
      label: commandDisplayText(item.input) || workLogLabel(entry),
      preview: typeof item.exitCode === "number" ? `exit ${item.exitCode}` : null,
    };
  }
  if (item?.type === "file_change" && typeof item.fileName === "string") {
    return {
      label: workspaceRelative(item.fileName, ctx.workspaceRoot),
      preview: entry.detail ?? null,
    };
  }
  // A skill call reads by the skill and shows only its arguments, as plain text.
  if (
    item?.type === "dynamic_tool" &&
    item.toolName === "Skill" &&
    typeof item.input === "string"
  ) {
    return { label: workLogLabel(entry), preview: item.input.trim() || null };
  }
  if (item?.type === "dynamic_tool" && item.input != null) {
    return { label: workLogLabel(entry), preview: JSON.stringify(item.input) };
  }
  return undefined;
}

/** The status glyph and word after a call's label. */
function toolMark(entry: WorkLogEntry): string {
  const status = workLogStatusKind(entry);
  const word = workLogStatusLabel(entry);
  // A call that neither succeeded nor failed (declined, stopped) is the neutral dash.
  const glyph = status !== "neutral" || word !== null ? STATUS_ICONS[status].glyph : null;
  return [glyph, word].filter((part) => part !== null).join(" ");
}

/** The start of a text without its line breaks; no more of a long one is read than a row can show. */
const onOneRow = (text: string, width: number) =>
  startOf(text.trimStart(), width * 4).replace(/\s*\n\s*/g, " ");

/** icon · label · status glyph · muted preview (port of ToolRow). */
function toolRow(
  entry: WorkLogEntry,
  ctx: RowContext,
  shown: { label: string; preview: string | null } = {
    label: compactingLabel(entry, ctx.nowMs) ?? workLogLabel(entry),
    preview: workLogPreview(entry),
  },
): StyledText {
  const { palette, width } = ctx;
  const { label, preview } = shown;
  const status = workLogStatusKind(entry);
  const mark = toolMark(entry);
  return styled(
    chunk(`${workLogIcon(entry)} `, {
      fg: entry.tone === "error" ? palette.error : palette.accent,
    }),
    chunk(clip(label, Math.max(8, width - mark.length - 4)), { fg: palette.text }),
    mark.length > 0 &&
      chunk(` ${mark}`, {
        fg:
          status === "success"
            ? palette.success
            : status === "failure"
              ? palette.error
              : palette.faint,
      }),
    preview !== null &&
      chunk(
        `  ${clip(onOneRow(preview, width), Math.max(8, width - label.length - mark.length - 8))}`,
        {
          fg: palette.dim,
        },
      ),
  );
}

/** The changed-files tree under the message that produced a checkpoint. */
function changedFilesLines(
  checkpoint: OrchestrationCheckpointSummary,
  ctx: RowContext,
): TimelineLine[] {
  const { palette, width } = ctx;
  const turnCount = checkpoint.checkpointTurnCount;
  const tree = buildFileTree(checkpoint.files);
  const allDirs = collectDirPaths(tree);
  const collapsed = ctx.view.collapsedDirs.get(turnCount) ?? new Set<string>();
  const rows = flattenFileTree(tree, collapsed);
  const { count, additions, deletions } = checkpointFileTotals(checkpoint);
  const allCollapsed = allDirs.length > 0 && allDirs.every((path) => collapsed.has(path));
  const nameRoom = Math.max(8, width - 20);
  const stats = (add: number, del: number) => [
    chunk(`  +${formatDiffCount(add)}`, { fg: palette.success }),
    chunk(` -${formatDiffCount(del)}`, { fg: palette.error }),
  ];
  const lines: TimelineLine[] = [
    line(
      styled(
        chunk(`changed files (${count})`, { fg: palette.dim }),
        ...stats(additions, deletions),
        chunk("   ▸ diff", { fg: palette.dim }),
      ),
      "diff.open",
      { turnCount },
      allDirs.length > 0
        ? {
            text: styled(chunk(allCollapsed ? "expand all" : "collapse all", { fg: palette.dim })),
            action: "timeline.files.toggleAll",
            payload: { turnCount },
          }
        : null,
    ),
  ];
  for (const row of rows.slice(0, CHANGED_FILES_ROW_CAP)) {
    const indent = "  ".repeat(row.depth + 1);
    if (row.kind === "dir") {
      lines.push(
        line(
          styled(
            chunk(`${indent}${row.collapsed ? "▸" : "▾"} `, { fg: palette.dim }),
            chunk(clip(`${row.name}/`, nameRoom), { fg: palette.text }),
            ...stats(row.additions, row.deletions),
          ),
          "timeline.files.toggleDir",
          { turnCount, path: row.path },
        ),
      );
      continue;
    }
    const typeColor = fileTypeColor(row.path);
    lines.push(
      line(
        styled(
          chunk(`${indent}${fileGlyph(row.path)} `, {
            fg: typeColor ? ansi(typeColor) : palette.faint,
          }),
          chunk(clip(row.name, nameRoom), { fg: palette.text }),
          ...stats(row.additions, row.deletions),
        ),
        "diff.open",
        { turnCount, path: row.path },
      ),
    );
  }
  // The files the cap leaves off the list, those of a closed folder there included.
  const more = rows.slice(CHANGED_FILES_ROW_CAP).reduce((sum, row) => {
    if (row.kind === "file") return sum + 1;
    if (!row.collapsed) return sum;
    return sum + checkpoint.files.filter((file) => file.path.startsWith(`${row.path}/`)).length;
  }, 0);
  if (more > 0) {
    lines.push(line(styled(chunk(`  +${more} more`, { fg: palette.dim }))));
  }
  // The files the MC did not send: only the turn's diff has them.
  const missing = count - checkpoint.files.length;
  if (missing > 0) {
    lines.push(
      line(
        styled(
          chunk(`  ${missing} more ${missing === 1 ? "file" : "files"} in the full diff`, {
            fg: palette.dim,
          }),
        ),
        "diff.open",
        { turnCount },
      ),
    );
  }
  return lines;
}

/** Every folder path of a checkpoint's tree, for "collapse all". */
export function checkpointDirPaths(
  detail: OrchestrationThread | null,
  turnCount: number,
): string[] {
  const checkpoint = detail?.checkpoints.find((entry) => entry.checkpointTurnCount === turnCount);
  return checkpoint ? collectDirPaths(buildFileTree(checkpoint.files)) : [];
}
