import {
  type ChatAttachment,
  type ChatFileAttachment,
  type MessageId,
  PROVIDER_SEND_TURN_MAX_ATTACHMENTS,
  type OrchestrationThread,
  type ProviderApprovalDecision,
  type TimestampFormat,
  type KnownComposerContextRecord,
} from "@hal-c2/contracts";
import { checkpointFileTotals } from "@hal-c2/client-runtime/state/thread-checkpoints";
import { effectiveSnoozed } from "@hal-c2/client-runtime/state/thread-settled";
import type { ShellNotification } from "@hal-c2/contracts/shell";
import { formatComposerContextReference } from "@hal-c2/shared/composerContextReferences";
import type { PropertyMap } from "opentui-qml";

import { withoutFileLinks } from "../fileMentions.ts";
import { TOOL_ICONS } from "../icons.ts";
import {
  approvalTitle,
  askKey,
  describeApproval,
  derivePendingApprovals,
  PROVIDER_GONE,
  type PendingApproval,
} from "../approvals.ts";
import type { TuiClient } from "../connection.ts";
import { isCutDiff, type DiffChange } from "../diffSplit.ts";
import type { ReviewDiff } from "../featureClient.ts";
import { placeInDiff, type DiffFocus, type DiffPlace } from "./diffFocus.ts";
import { type AnswerGuard, createAnswerGuard } from "./answerGuard.ts";
import { approvalForm, TOO_SHORT, type ApprovalForm } from "./approvalPanel.ts";
import { createDiffSections } from "./diffSections.ts";
import { limitedRun } from "../limitedThread.ts";
import { latestActionableProposedPlan } from "../proposedPlan.ts";
import type { SaidPlace, Store, StoreState } from "../store.ts";
import { printable } from "../controlCharacters.ts";
import { requestKey } from "../requestKey.ts";
import { type CommandOutput, parseCommandOutput, parseToolResult } from "../commandOutput.ts";
import { clip, oneLine } from "../format.ts";
import { relativeTime, resolveThreadStatus, THEME, visibleWokeAt, type Palette } from "../theme.ts";
import { rewindableMessages, rewindPoint, whyNoRewind, whyNoRoom } from "../rewind.ts";
import { drawnMessageText, isSideChat, type TuiThreadExtras } from "../orchestrationV2Adapter.ts";
import { otherLabel, sentByOther } from "../sentByOthers.ts";
import { revertableCheckpoints } from "../timeline.ts";
import {
  type UserInputQuestion,
  derivePendingUserInputs,
  type PendingUserInput,
} from "../userInput.ts";
import type { AnswerField, AnswerOwner, Composer, OutgoingRow } from "./composerState.ts";
import type { DraftFile } from "./draft.ts";
import { type Uploads, WAIT_FOR_UPLOADS } from "./uploads.ts";
import { createUnlistedLinks } from "./unlistedLinks.ts";
import { createAttachmentPreviews } from "./attachmentPreviews.ts";
import { createAutomationTitles } from "./automationTitles.ts";
import { skillsIn, withoutSkill } from "./answerSkills.ts";
import { createAwayThreads } from "./awayThreads.ts";
import { findAll } from "./findText.ts";
import { type CopiedImages, IMAGES_COPIED } from "./copiedImages.ts";
import { copyOfMessage, openAutomation, senderThreadLink, titleOfSender } from "./othersMessage.ts";
import { createCatchUp } from "./catchUp.ts";
import { heldRow } from "./heldRow.ts";
import { buildImageViewerState, type TuiImageViewerState } from "./imageViewer.ts";
import { imageGroup, type ImageGroup } from "./toolImages.ts";
import type { TuiMode, TuiSize } from "./layoutState.ts";
import { createCodeColours, type CodeColours } from "./codeColours.ts";
import { createMermaidDiagrams, type MermaidDiagrams } from "./mermaidDiagrams.ts";
import { memoryMutedThreads, type MutedThreadsStore } from "./mutedThreads.ts";
import type { PaletteCommand } from "./paletteState.ts";
import type { TextChunk } from "@opentui/core";
import { createSetupBase } from "./setupBase.ts";
import { chunk, styled } from "./styledText.ts";
import { QUESTION_ROWS, questionLines } from "./questionLines.ts";
import type { SecretReference } from "./sections/providerInstance.ts";
import {
  type CardReference,
  referenceOnCard,
  secretLines,
  signInAddress,
  signInLabel,
  takesReference,
} from "./secretCard.ts";
import { drawnLabel, proseChunks, readsRtl } from "./textDirection.ts";
import type { AssistantCitation, OrchestrationV2ThreadFindMatch } from "@hal-c2/contracts";
import { locateCitation, renderedReply } from "../citation.ts";
import { workspaceRelative } from "../toolSummary.ts";
import { deriveTimelineEntries, type FoldableRow, type TimelineRow } from "../timeline.ts";
import type { WorkLogEntry } from "../worklog.ts";
import { isLaunchOf } from "../subagents.ts";
import { parseThreadLink } from "../threadLinks.ts";
import { threadLinkLabels } from "./linkedThread.ts";
import { mayShow } from "./hiddenThreads.ts";
import {
  nextThreadAlerts,
  OPEN_THREAD_ACTION,
  threadTransitions,
  type ThreadAlert,
} from "./notificationsState.ts";
import {
  buildTimelineState,
  checkpointDirPaths,
  EMPTY_TIMELINE_VIEW,
  REST_OF_TURN_KEY,
  TIMELINE_WINDOW_SIZE,
  type CellPixels,
  type TimelineMark,
  type TimelineState,
  type TimelineView,
  planLimitRecovery,
} from "./timelineState.ts";
import { effortName, speedMarker } from "../controls.ts";
import { statedFor } from "../models.ts";
import { latestPromptNotice } from "../timelineMarks.ts";
import { DEFAULT_KEY_NAMES, keyed, keyPair, type KeyNameOf } from "../keymap.ts";

// The open thread's view state (port of the timeline, approval, question,
// plan, revert and diff parts of ChatView). Publishes `timeline`,
// `timelineScroll`, `approvals`, `userInput`, `threadHints`, `revert`, `diff`,
// `imageViewer` and `notifications`, and handles their actions.

/** Options a question panel shows at once, scrolled around the highlight. */
export const USER_INPUT_OPTION_WINDOW = 8;
/** Rows of the terminal a question's card needs besides the question and its options. */
const QUESTION_AROUND_ROWS = 4;
/** The most pages of earlier turns a followed citation asks for. */
const CITATION_PAGES = 20;
/** How long a copied code block or table shows that it was copied. */
const COPIED_MARK_MS = 2000;

export interface ThreadViewOptions {
  /** The keys as they are bound now, for the text that names one. */
  readonly keyName?: KeyNameOf;
  readonly store: Store;
  readonly client: TuiClient;
  readonly state: PropertyMap;
  readonly mode: () => TuiMode;
  /** The host's mode switch; "compose" resolves through `composeMode`. */
  readonly setMode: (mode: TuiMode) => void;
  readonly nowMs: () => number;
  /** Runs once `ms` have passed, unless the returned function is called first. */
  readonly after: (ms: number, run: () => void) => () => void;
  /** Now by the clock of the open thread's MC, which stamped its work (default: `nowMs`). */
  readonly mcNowMs?: () => number;
  /** How this device writes times (default: the locale's). */
  readonly timestampFormat?: () => TimestampFormat;
  /** The MC's own environment id, once its config has said. */
  readonly environmentId?: () => string | null;
  /** Alerts that are no thread's, shown before the threads' (`machineFacts.ts`). */
  readonly otherAlerts?: () => ReadonlyArray<ShellNotification>;
  readonly palette?: Palette;
  /** The terminal draws inline images: load previews for image attachments. */
  readonly inlineImages?: boolean;
  /** Pixel size of a terminal cell, when known (sizes previews and the viewer). */
  readonly cellPixels?: () => CellPixels | null;
  /** The rows of the whole terminal. */
  readonly terminalRows?: () => number;
  /** The approvals (`askKey`) the last frame drew whole; null where nothing draws them. */
  readonly drawnAsks?: () => ReadonlySet<string> | null;
  /** Whether the open thread's conversation is on the screen, not something in its place. */
  readonly conversationShown?: () => boolean;
  /** The terminal size (the image viewer fills it). */
  readonly size: () => TuiSize;
  /** The prompt's text: what Alt+R tells the agent when it declines an approval. */
  readonly promptText?: () => string;
  /** Empty the prompt's text (its attachments stay) once a reply was sent. */
  readonly clearPromptText?: () => void;
  /** Add what was written for a closed question to its thread's draft. */
  readonly giveBack?: (
    threadId: string,
    text: string,
    records: ReadonlyArray<KnownComposerContextRecord>,
    files: ReadonlyArray<DraftFile>,
  ) => void;
  /** The files on their way to the MC, an answer's among them. */
  readonly uploads?: () => Pick<Uploads, "attachments" | "status" | "retry"> | undefined;
  /** The messages sent to a thread that have not started there yet. */
  readonly outgoing?: (threadId: string) => ReadonlyArray<OutgoingRow>;
  /** As the composer's `cannotResume`: a stopped turn of this provider needs a message. */
  readonly cannotResume?: (instanceId: string) => boolean;
  /** As the composer's `handsOff`: the thread's next message goes to another provider. */
  readonly handsOff?: (detail: OrchestrationThread) => boolean;
  /** What the provider of this instance is called. */
  readonly agentName?: (instanceId: string | null) => string | undefined;
  /** What a model's reference in a message reads; null for one not on offer. */
  readonly modelLabel?: (reference: string) => string | null;
  /** The open thread's MC can show one commit (`features/commits.ts`). */
  readonly commitDiffs?: () => boolean;
  /** What "Edit from a message" asks of the composer (its draft, images and provider list). */
  readonly rewind?: () => Composer["rewind"] | undefined;
  /** The connection to the environment is lost: nothing can be sent. */
  readonly offline?: () => boolean;
  /** The composer's width (the question panel inside it clips to it). */
  readonly composerWidth?: () => number;
  /** What `answers` gave when the client last left this environment. */
  readonly answers?: HeldAnswers | undefined;
  /** A key changed the open question's answer, which read `before`. */
  readonly onAnswerTyped?: (before: string, answer: AnswerField) => void;
  /** Whether the agent has a skill of this name. */
  readonly offersSkill?: (name: string) => boolean;
  /** The open question appeared, moved, or was set aside or answered. */
  readonly onQuestionChange?: () => void;
  /** Resolves once this client's own changes on the thread (a model pick's save) are answered. */
  readonly ownChangesSettled?: (threadId: string) => Promise<void>;
  /** The diff or image view opened or closed over the conversation pane. */
  readonly paneReplacedChanged?: () => void;
  /** Show a file of the thread's workspace, over whatever has the conversation pane. */
  readonly openFile?: (path: string) => void;
  /** This device's muted threads (default: kept for this run only). */
  readonly mutedThreads?: MutedThreadsStore | undefined;
  /** Put text on the terminal's clipboard; false when the terminal refuses. */
  readonly copyToClipboard?: ((text: string) => boolean) | undefined;
  /** Put a message's images there, to attach again when pasted; false as above. */
  readonly copyImages?: CopiedImages["copyImages"] | undefined;
  /** The Mermaid diagrams the MC drew, shared with the other panes (default: its own). */
  readonly diagrams?: MermaidDiagrams | undefined;
  /** Code coloured by its language, shared with the other panes (default: its own). */
  readonly codeColours?: CodeColours | undefined;
}

/** The match find in thread has selected, and the text it was found for. */
export type FoundMatch = OrchestrationV2ThreadFindMatch & { readonly query: string };

export interface ThreadView {
  /** Republish what changed between two store states. */
  readonly sync: (next: StoreState, prev: StoreState | null) => void;
  /**
   * Goes to a match of find in thread and marks it; `stay` marks it without moving the view.
   * Null takes the mark away.
   */
  readonly showFound: (match: FoundMatch | null, stay: boolean) => void;
  /** Goes to a message a search of all threads found, in the thread just opened. */
  readonly showSaid: (threadId: string, place: SaidPlace) => void;
  /** The conversation pane's width changed (layout). */
  readonly setPaneWidth: (width: number) => void;
  /** The connection was up and is lost: answers on their way may not have arrived. */
  readonly connectionLost: () => void;
  /** Handle a thread action; false when the action is not ours. */
  readonly dispatch: (action: string, payload: unknown) => boolean;
  /** "userInput" while a question waits for an answer, otherwise "compose". */
  readonly composeMode: () => TuiMode;
  /** The terminal's rows changed, which a question's options are windowed to. */
  readonly terminalResized: () => void;
  /** The conversation pane was resized (the image viewer refits). */
  readonly resize: () => void;
  /** The diff or image view has the conversation pane. */
  readonly paneReplaced: () => boolean;
  /** The diff viewer is open, under the file browser too. */
  readonly diffOpen: () => boolean;
  /** Show the diff again that a page or another thread took the pane from; false for none. */
  readonly resumeDiff: () => boolean;
  /** Open the diff viewer on a diff that is not a checkpoint's (a base ref compare). */
  readonly showReview: (review: DiffReview) => void;
  /** `otherAlerts` changed. */
  readonly alertsChanged: () => void;
  /** The user stopped this turn from this client. */
  readonly turnInterrupted: (turnId: string) => void;
  /**
   * The models on offer changed, or what the thread's MC can do: a message that names a model or
   * links a commit may read otherwise now.
   */
  readonly modelsChanged: () => void;
  /** The answers begun and not sent, for the view that takes over when the client comes back here. */
  readonly answers: () => HeldAnswers;
  /** The thread was deleted: drops the answers written for its questions, with their files. */
  readonly forgetThread: (threadId: string) => void;
  /** The keys were rebound: redraw the hints that name them. */
  readonly keysChanged: () => void;
  /** Stop the timers the view started. */
  readonly dispose: () => void;
  /** The open thread's palette entries (copy the reply, …). */
  readonly paletteCommands: () => PaletteCommand[];
  /** Resolves once attachment links and previews asked for so far have landed. */
  readonly settled: () => Promise<void>;
  /** What a subagent of the open thread asks, for the composer to say; null when none does. */
  readonly childQuestion: () => { readonly text: string; readonly open: boolean } | null;
  /** The question the composer shows (open, not set aside): how many options it lists. */
  readonly question: () => {
    readonly visibleOptions: number;
    readonly primary: string;
    /** Enter would answer the question shown. */
    readonly ready: boolean;
    /** The files attached to its answer. */
    readonly files: ReadonlyArray<DraftFile>;
  } | null;
  /** The question a file attached now is for; null with none open, or one that takes no file. */
  readonly openAnswer: () => AnswerOwner | null;
  /** A file for the answer to `to`; false when that is not the open question any more. */
  readonly attachToAnswer: (file: DraftFile, to: AnswerOwner) => boolean;
  /** The files on the answers begun, each with the thread that asked. */
  readonly answerFiles: () => ReadonlyArray<{
    readonly file: DraftFile;
    readonly threadId: string;
  }>;
  /** A file or a message on its way moved on. */
  readonly uploadsChanged: () => void;
  /** A review comment for the open question's answer; false with no question open. */
  readonly addAnswerContext: (record: KnownComposerContextRecord) => boolean;
  /**
   * Declines every approval the open thread still waits on, for a message that redirects the
   * agent: resolves once the MC took them all, rejects when it refused one. Null with none.
   */
  readonly declineApprovals: () => Promise<void> | null;
}

interface QuestionState {
  readonly requestId: string | null;
  /** Its request's `requestKey`. */
  readonly key: string | null;
  readonly deferred: boolean;
  readonly questionIndex: number;
  /** Where the user moved the highlight; null before any move. */
  readonly optionIndex: number | null;
  readonly selections: Readonly<Record<string, ReadonlyArray<string>>>;
  /** The answer typed for the question shown. */
  readonly customAnswer: string;
  /** The answers typed for each question, by question id. */
  readonly typed: Readonly<Record<string, string>>;
  /** Review comments added to each question's answer. */
  readonly comments: Readonly<Record<string, ReadonlyArray<ReviewComment>>>;
  /** Files attached to each question's answer. */
  readonly files: Readonly<Record<string, ReadonlyArray<DraftFile>>>;
  /** The thread that asked, and its questions in the order it asked them. */
  readonly threadId: string | null;
  readonly asked: ReadonlyArray<UserInputQuestion>;
  /** A subagent of the open thread asked: its question waits set aside until the user takes it. */
  readonly fromChild: boolean;
  /** Where a secret card's answer is kept, sent in place of a typed one. */
  readonly reference: CardReference | null;
  /** Why the MC did not take the answer, until the user changes or sends it again. */
  readonly problem: string | null;
}

/** What answers a question: its text, its picks, or where a secret is kept. */
type Answer = string | string[] | SecretReference;

type ReviewComment = Extract<KnownComposerContextRecord, { kind: "review-comment" }>;

/** Half-written answers by `requestKey` (see `ThreadView.answers`). */
export type HeldAnswers = ReadonlyMap<string, HeldAnswer>;

type HeldAnswer = Pick<
  QuestionState,
  | "requestId"
  | "questionIndex"
  | "selections"
  | "typed"
  | "comments"
  | "files"
  | "threadId"
  | "asked"
  | "reference"
  | "problem"
>;

/** Whether a set of questions reads right to left: all of it votes, so no step turns the card. */
const questionsReadRtl = (questions: ReadonlyArray<UserInputQuestion>) =>
  readsRtl(
    proseChunks(
      questions
        .flatMap(({ header, question, options }) => [
          header,
          question,
          ...options.flatMap(({ label, description }) => [label, description]),
        ])
        // Each text has a vote of its own, as a sentence does.
        .join(". "),
    ),
  );

/** What a `user-input.resolved` activity carries. */
interface EndedQuestion {
  readonly requestId: string;
  readonly requestStatus?: string;
  readonly askedAt?: string;
}

const hasAny = (byQuestion: Record<string, { readonly length: number }>) =>
  Object.values(byQuestion).some((given) => given.length > 0);

const keyOf = (request: PendingApproval | PendingUserInput | null | undefined) =>
  request ? requestKey(request) : null;

const NO_QUESTION: QuestionState = {
  requestId: null,
  key: null,
  deferred: false,
  questionIndex: 0,
  optionIndex: null,
  selections: {},
  customAnswer: "",
  typed: {},
  comments: {},
  files: {},
  threadId: null,
  asked: [],
  fromChild: false,
  reference: null,
  problem: null,
};

type DiffStatus = "loading" | "ready" | "empty" | "error";

interface DiffState {
  readonly open: boolean;
  /** 0 = all changes, 1..N = the revertable checkpoints (newest first). */
  readonly index: number;
  readonly focusPath: string | null;
  readonly view: "unified" | "split";
  readonly status: DiffStatus;
  readonly text: string;
  /** What the MC knows of the changes beyond their lines; null for a checkpoint's. */
  readonly preview?: Omit<ReviewDiff, "diff"> | null;
  /** A diff another area asked for (a base ref compare) instead of a checkpoint's. */
  readonly review?: DiffReview | null;
  /** What `review.focus` came to, once the diff was there to find it in. */
  readonly place?: DiffPlace | null;
}

/** A diff shown in the viewer that is not one of the thread's checkpoints. */
export interface DiffReview {
  /** The scope as the title names it: "main…feature/tax · no whitespace". */
  readonly label: string;
  readonly load: () => Promise<ReviewDiff>;
  /** What the viewer says when there is nothing to show (default: "no changes"). */
  readonly empty?: string;
  /** The file, and the line of it, to open at. */
  readonly focus?: DiffFocus;
  /** The tool call whose diff it is. */
  readonly call?: {
    readonly id: string;
    /** Where the call worked: its files open from their names while the thread is still there. */
    readonly workspace: Workspace;
  };
}

/** A folder and its project, which says the machine: two can have the same path. */
interface Workspace {
  readonly projectId: string | null;
  readonly root: string | null;
}

/** What the viewer says of a call's diff that is not known to be in the files. */
const UNAPPLIED: Readonly<Record<string, string>> = {
  failed: "This edit failed and was not applied.",
  cancelled: "This edit was stopped and may not have been applied.",
  interrupted: "This edit was stopped and may not have been applied.",
  pending: "This edit has not finished.",
  running: "This edit has not finished.",
  waiting: "This edit has not finished.",
};

/** The files a cut diff names without their lines; the rest are counted. */
const UNSHOWN_FILES_CAP = 12;

const CHANGE_TYPES: Readonly<Record<string, DiffChange>> = {
  new: "added",
  deleted: "deleted",
  "rename-pure": "renamed",
  "rename-changed": "renamed",
};

const fileLabel = (...parts: ReadonlyArray<string | null | undefined>) =>
  parts
    .filter(Boolean)
    .map((part) => `  · ${part}`)
    .join("");

/** The sections the user folded in a thread's diffs: the path of each, by its key. */
type FoldedSections = ReadonlyMap<string, string>;

const CLOSED_DIFF: DiffState = {
  open: false,
  index: 0,
  focusPath: null,
  view: "unified",
  status: "loading",
  text: "",
};

const field = (payload: unknown, name: string): unknown =>
  typeof payload === "object" && payload !== null
    ? (payload as Record<string, unknown>)[name]
    : undefined;

const errorText = (error: unknown): string =>
  error instanceof Error ? error.message : String(error);

/** Cells one Alt+←/→ slides a code block (the planner list's step). */
const CODE_PAN_STEP = 16;

const toggled = (set: ReadonlySet<string>, id: string): Set<string> => {
  const next = new Set(set);
  if (!next.delete(id)) next.add(id);
  return next;
};

export function createThreadView(options: ThreadViewOptions): ThreadView {
  const { store, client, state } = options;
  const keyName = options.keyName ?? DEFAULT_KEY_NAMES;
  const palette = options.palette ?? THEME;

  let detail: OrchestrationThread | null = null;
  let page: StoreState["threadPage"] = null;
  let paneWidth = 1;
  let composerWidth = 0;
  /** The selected project's title while a project row (not a thread) is selected. */
  let projectHint: string | null = null;
  let view: TimelineView = EMPTY_TIMELINE_VIEW;
  let timeline: TimelineState | null = null;
  // A citation or a find match on its way, while earlier turns are asked for until it is held.
  let following: {
    readonly threadId: string;
    /** Shows it; false while the turns held do not have it. */
    readonly show: () => boolean;
    /** How many pages to ask for at most. */
    readonly limit: number;
    /** What the status line says when a page fails, and when no page has it. */
    readonly failed: string;
    readonly missing: string;
    pages: number;
    /** The page state when the last page was asked for: until it moves, that one is out. */
    asked: StoreState["threadPage"];
  } | null = null;
  let marked: TimelineMark | null = null;
  /** The match find in thread has selected: what `marked` shows, or `following` goes to. */
  let found: FoundMatch | null = null;
  // Set while Ctrl+Home loads the turns before the ones held, a page at a time, to reach the first message.
  let pendingStart: string | null = null;
  let pendingOlder: { readonly detailId: string; readonly rowCount: number } | null = null;
  let scrollSeq = 0;

  let approvals: PendingApproval[] = [];
  let approvalIndex = 0;
  /** The unanswerable request the user was last told about. */
  let toldGone: string | null = null;
  // The requests the timeline draws on their call's row; the panel shows the others.
  let rowedApprovals = "";
  // Answers sent and not yet settled, by request, with the thread that asked.
  const answeringApprovals = new Map<string, string>();
  /** Why the last answer to a request of the open thread did not get there, until it gets another. */
  const failedApprovals = new Map<string, string>();
  // The keys answer what is shown, which news from the MC can change under a press.
  const approvalGuard = createAnswerGuard(options.nowMs);
  const questionGuard = createAnswerGuard(options.nowMs);
  /** Which waiting calls' rows (`askKey`) are whole in view, as the timeline last said. */
  let rowsInView: Readonly<Record<string, boolean>> | null = null;
  /** The rows the conversation's pane has for its panels; null with no pane to say. */
  let panelRoom: number | null = null;
  /** What the panel shows of `approvalOnPanel` (an `askKey`), the request its keys answer. */
  let approvalPanel: ApprovalForm | null = null;
  let approvalOnPanel: string | null = null;
  /** The page of a cut command that is shown, and the `askKey` it was turned on. */
  let commandPage = { key: "", at: 0 };
  let questions: PendingUserInput[] = [];
  /**
   * The subagent of the open thread that last asked the user something, read beside it until
   * the thread is left, so how its request ended is known too.
   */
  let child: {
    readonly threadId: string;
    /** The open thread that waits for it. */
    readonly parent: string;
    stop: () => void;
    detail: OrchestrationThread | null;
  } | null = null;
  /** What that subagent asks while the thread list says it waits for an answer. */
  let childQuestions: PendingUserInput[] = [];
  let question: QuestionState = NO_QUESTION;
  /**
   * Half-written answers by request, kept while the request waits on a thread
   * that is not shown, and dropped once it is over.
   */
  const heldAnswers = new Map<string, HeldAnswer>(options.answers);
  /** Threads that are gone: nothing is held for one. */
  const deleted = new Set<string>();
  /** The requests an answer is on its way for, or went to, until they are over (blocks a second submit). */
  const answering = new Map<string, "sending" | "sent">();
  const away = createAwayThreads(client, () => {
    const before = heldAnswers.size;
    settleHeld();
    // The composer lets go of the files that went with one.
    if (heldAnswers.size !== before) options.onQuestionChange?.();
  });
  let revertIndex = 0;
  let revertConfirming = false;
  /** The picker lists the user's messages ("Edit from a message") instead of checkpoints. */
  let editing = false;
  /** An edit's rollback also puts the workspace's files back. */
  let editFiles = true;
  let diff: DiffState = CLOSED_DIFF;
  /** What the viewer showed in the threads left with it open, and the turn when it was one's. */
  const leftDiffs = new Map<
    string,
    { readonly diff: DiffState; readonly turn: number | null; readonly folded: FoldedSections }
  >();
  /** Kept while the viewer is closed. */
  let foldedFiles: FoldedSections = new Map();
  const sections = createDiffSections();
  /** The section the diff's fold key acts on, by key; the first one shown until the user moves. */
  let diffFile: string | null = null;
  /** How often a link's place was found: tells the viewer a second request for the same one. */
  let diffReveals = 0;
  let diffRequest = 0;
  let alerts: ReadonlyArray<ThreadAlert> = [];
  let alertSeq = 0;
  const announcedTurns = new Set<string>();
  let viewedThreadId: string | null = null;
  const mutedStore = options.mutedThreads ?? memoryMutedThreads();
  /** Threads that raise no alert on this device. */
  const muted = new Set(mutedStore.load());
  /** Turns the user stopped in this session: their work stays open once they settle. */
  const interruptedTurns = new Set<string>();
  /**
   * The failure the user dismissed on each thread, as its run and message: another
   * error, or the same one from a later run, shows again.
   */
  const dismissedErrors = new Map<string, string>();
  /** The error the timeline last drew, to redraw when the shell row says another. */
  let shownRow = "";
  /** The code block or table just copied, and the timer that clears the mark. */
  let copied: string | null = null;
  let copiedTimer: ReturnType<typeof setTimeout> | null = null;
  let imageViewer: TuiImageViewerState | null = null;
  const cellPixels = () => options.cellPixels?.() ?? null;
  const attachments = createAttachmentPreviews({
    client,
    inlineImages: options.inlineImages === true,
    nowMs: options.nowMs,
    onChange: () => {
      publishTimeline();
      if (imageViewer) viewImage(shownImages);
    },
  });
  const diagrams = options.diagrams ?? createMermaidDiagrams(client);
  const stopDiagrams = diagrams.listen(() => publishTimeline());
  const codeColours = options.codeColours ?? createCodeColours();
  const stopCodeColours = codeColours.listen(() => publishTimeline());

  /** The requests that wait: the open thread's own, else those of the subagent that asks. */
  const waitingQuestions = () => (questions.length > 0 ? questions : childQuestions);
  /** The one on the card: it stays there while it waits, whatever else is asked. */
  const activeQuestion = (): PendingUserInput | null => {
    const waiting = waitingQuestions();
    return waiting.find((pending) => requestKey(pending) === question.key) ?? waiting[0] ?? null;
  };
  const questionOpen = () => activeQuestion() !== null && !question.deferred;
  const composeMode = (): TuiMode => (questionOpen() ? "userInput" : "compose");
  /** Enter or leave the question panel when the prompt has the keys. */
  const reconcileMode = () => {
    const mode = options.mode();
    if (mode === "compose" || mode === "userInput") options.setMode("compose");
  };
  const checkpoints = () => (detail ? revertableCheckpoints(detail.checkpoints) : []);

  // --- timeline -----------------------------------------------------------

  const shellThread = (threadId: string) =>
    store.getState().shell?.threads.find((thread) => thread.id === threadId) ?? null;
  const threadTitle = (threadId: string) => shellThread(threadId)?.title ?? null;
  const automations = createAutomationTitles({ client, changed: () => publishTimeline() });
  /** The threads the timeline names by title: a rename or archive of one of those redraws. */
  const namedThreads = new Set<string>();
  const openableTitle = (threadId: string) => {
    const thread = shellThread(threadId);
    return !thread || thread.archivedAt ? null : oneLine(thread.title).trim() || null;
  };
  const unlistedLinks = createUnlistedLinks({ client, changed: () => publishTimeline() });
  /** Thread links as they read now, looked up once per list the MC sends. */
  let labelled: {
    readonly shell: StoreState["shell"];
    readonly own: string | null;
    readonly label: (url: string) => string | null;
  } | null = null;
  /** The thread links and models named on screen: one that reads otherwise now redraws. */
  const linkedUrls = new Set<string>();
  const linkLabel = (url: string) => {
    if (url.startsWith("model:")) return options.modelLabel?.(url) ?? null;
    const shell = store.getState().shell;
    const own = options.environmentId?.() ?? null;
    if (labelled?.shell !== shell || labelled.own !== own) {
      unlistedLinks.listed();
      labelled = { shell, own, label: threadLinkLabels(shell, own, unlistedLinks) };
    }
    return labelled.label(url);
  };
  /** The effort and speed stated for a subagent's thread, when they go with the model it runs. */
  const threadEffort = (threadId: string, model: string | null) => {
    const selection = shellThread(threadId)?.modelSelection;
    if (!selection || !statedFor(selection.model, model)) return null;
    const effort = effortName(selection);
    return [effort && `${effort} effort`, speedMarker(selection)].filter(Boolean).join(" ") || null;
  };
  /**
   * The thread the open one is a subagent or a fork of, from the thread list's lineage. A
   * fork outlives its source, so it names one that can still be opened.
   */
  const parentThread = () => {
    const lineage = detail ? shellThread(detail.id)?.lineage : null;
    const threadId = lineage?.parentThreadId;
    if (!lineage?.relationshipToParent || !threadId || isSideChat({ lineage })) return null;
    const fork = lineage.relationshipToParent === "fork";
    namedThreads.add(threadId);
    const title = fork ? openableTitle(threadId) : (threadTitle(threadId) ?? "its parent thread");
    return title === null ? null : { threadId, title, fork };
  };

  /** The error the thread's shell row reports for its latest run. */
  const threadError = () => {
    const row = detail ? shellThread(detail.id) : null;
    const message = row?.session?.lastError;
    if (!detail || !row || !message) return null;
    const key = `${row.latestTurn?.turnId ?? ""}\u0000${message}`;
    const resetAt = row.usageLimitResetAt ?? null;
    const resetMs = resetAt ? Date.parse(resetAt) : Number.NaN;
    // Offered only when the reset is after the run stopped: the MC refuses to arm a past reset.
    const stoppedMs = Date.parse(row.latestTurn?.completedAt ?? row.updatedAt);
    const recovery = row.limitRecovery;
    const same = recovery?.runId === row.latestTurn?.turnId && recovery?.resetAt === resetAt;
    // The MC carries a choice out only for the agent it was made for (`switched_agent?/2`).
    const switched =
      typeof recovery?.instanceId === "string" &&
      row.modelSelection?.instanceId !== recovery.instanceId;
    const limited = limitedRun(row);
    return {
      message,
      key,
      usageLimit:
        row.lastErrorClass === "usage_limit"
          ? {
              resetAt,
              code: row.lastErrorCode ?? null,
              endedRunId: row.latestTurn?.state === "error" ? row.latestTurn.turnId : null,
              resumeNow: limited ? { threadId: detail.id, runId: limited } : null,
              settled: row.settledOverride === "settled",
              snoozed: effectiveSnoozed(row, { now: new Date(options.nowMs()).toISOString() })
                ? { threadId: detail.id, until: row.snoozedUntil! }
                : null,
              resume:
                row.latestTurn && resetAt && resetMs > stoppedMs
                  ? {
                      threadId: detail.id,
                      runId: row.latestTurn.turnId,
                      resetAt,
                      scheduled: same && recovery?.autoResume === true && !switched,
                    }
                  : null,
            }
          : null,
      dismissed: dismissedErrors.get(detail.id) === key,
    };
  };

  const openRow = () => (detail ? shellThread(detail.id) : null);
  /** Why a selected thread has no conversation to show: the machine that has it is away. */
  const awayHint = (): string | null => {
    const { selection } = store.getState();
    const row = detail === null && selection?.kind === "thread" ? shellThread(selection.id) : null;
    if (!row?.offline) return null;
    return `${printable(row.machine ?? "Its machine")} is offline. The conversation shows once it is back.`;
  };
  const waitingOnBackground = () => openRow()?.waitingOnBackground === true;
  /** The row's word, which the header follows. */
  const rowWord = () => {
    const row = openRow();
    return row ? resolveThreadStatus(row).label : null;
  };
  /** What a delegated subagent of this thread asks the user, as its row says. */
  const childRequest = () => openRow()?.childRequest ?? null;
  const woke = () => {
    const row = openRow();
    return row ? visibleWokeAt(row, new Date(options.nowMs()).toISOString()) !== null : false;
  };
  const handsOff = () => detail !== null && (options.handsOff?.(detail) ?? false);
  /** What the cards say each subagent's own thread runs at, which that thread's row holds. */
  const cardEfforts = () =>
    ((detail as TuiThreadExtras | null)?.subagents ?? []).map(({ childThreadId, model }) =>
      childThreadId === null ? null : threadEffort(childThreadId, model),
    );
  /** What the timeline shows from the shell row and the composer, to tell when it changed. */
  const rowFacts = () =>
    JSON.stringify([
      handsOff(),
      threadError(),
      awayHint(),
      waitingOnBackground(),
      rowWord(),
      childRequest(),
      woke(),
      options.commitDiffs?.(),
      cardEfforts(),
      [...linkedUrls].map(linkLabel),
      [...namedThreads].map((id) => [threadTitle(id), openableTitle(id)]),
    ]);
  /** The code blocks and tables wider than the timeline, in order, with how far each can pan. */
  const wideCode = () =>
    (timeline?.items ?? []).flatMap((item) =>
      item.lines.flatMap((entry) =>
        (entry.parts ?? []).flatMap((part) =>
          part.action === "timeline.code.wrap" || part.action === "timeline.code.pan"
            ? [
                {
                  ...(part.payload as { key: string; farthest: number }),
                  // A table has no wrap to turn off: its cells wrap, and it slides when they cannot.
                  wraps: part.action === "timeline.code.wrap",
                },
              ]
            : [],
        ),
      ),
    );
  /** The block the code keys act on: the one last touched, else the newest wide one. */
  const focusedCode = (blocks = wideCode()) => {
    return blocks.find((block) => block.key === view.codeFocus) ?? blocks.at(-1);
  };

  /** The open thread, with the messages sent to it that wait for their files after its own. */
  const withOutgoing = () => {
    const there = new Set<string>(detail?.messages.map(({ id }) => id));
    const waiting = (detail && options.outgoing?.(detail.id))?.filter(({ id }) => !there.has(id));
    if (!detail || !waiting?.length) return detail;
    const at = new Date((options.mcNowMs ?? options.nowMs)()).toISOString();
    return {
      ...detail,
      messages: [
        ...detail.messages,
        ...waiting.map((outgoing) => ({
          id: outgoing.id as MessageId,
          role: "user" as const,
          text: outgoing.text,
          turnId: null,
          streaming: false,
          createdAt: at,
          updatedAt: at,
          attachments: outgoing.attachments as never,
          outgoing,
        })),
      ],
    };
  };

  const setupBase = createSetupBase(client, () => publishTimeline());
  const catchUp = createCatchUp({ after: options.after, changed: () => publishTimeline() });

  const publishTimeline = () => {
    linkedUrls.clear();
    namedThreads.clear();
    const threadKeys = keyPair(keyName("thread.previous"), keyName("thread.next"));
    timeline = buildTimelineState({
      keyName,
      detail: withOutgoing(),
      hasOlderTurns: page?.hasMore ?? false,
      loadingOlderTurns: page?.loadingOlder ?? false,
      partialTurn: page?.partialTurn ?? null,
      olderTurnsError: page?.error ?? null,
      unreachable: page?.unreachable ?? null,
      catchingUp: catchUp.shown(),
      approvalCount: approvals.length,
      approvals,
      activeApprovalId: approvals[approvalIndex]?.requestId ?? null,
      answeringApprovals,
      failedApprovals,
      questionCount: questions.length,
      waitingOnBackground: waitingOnBackground(),
      setupBase: setupBase.base(),
      row: openRow(),
      childRequest: childRequest()?.kind ?? null,
      woke: woke(),
      view,
      openTurns: interruptedTurns,
      copied,
      threadTitle: (threadId) => {
        namedThreads.add(threadId);
        return threadTitle(threadId);
      },
      automations,
      openableTitle: (threadId) => {
        namedThreads.add(threadId);
        return openableTitle(threadId);
      },
      agentName: options.agentName?.(detail?.session?.providerInstanceId ?? null),
      linkLabels: (url) => {
        const label = linkLabel(url);
        if (url.startsWith("model:") || parseThreadLink(url)) linkedUrls.add(url);
        return label;
      },
      commitDiffs: options.commitDiffs?.(),
      marked,
      threadEffort,
      ...(options.cannotResume ? { cannotResume: options.cannotResume } : {}),
      handoffPending: handsOff(),
      parent: parentThread(),
      paneWidth,
      nowMs: (options.mcNowMs ?? options.nowMs)(),
      timestampFormat: options.timestampFormat?.() ?? "locale",
      palette,
      emptyHint: projectHint
        ? `${projectHint} — Enter to expand, then ${threadKeys ? `${threadKeys} to pick a thread` : "pick a thread"}.`
        : (awayHint() ?? "Select a thread to view its conversation."),
      error: threadError(),
      attachments: attachments.get,
      cellPixels: cellPixels(),
      diagrams: diagrams.get,
      codeColours: codeColours.lines,
      commandOutput: (id) => {
        const held = commandOutputs.get(id);
        return held?.failed ? { failed: true } : (held?.output ?? null);
      },
      workspaceRoot: workspaceRoot(),
    });
    state.set("timeline", timeline);
    shownRow = rowFacts();
    // Paging or a fold moves a request between its row and the panel.
    const rowed = `${timeline.width}\n${timeline.approvalAnchors.map((anchor) => anchor.ask).join("\n")}`;
    if (rowed !== rowedApprovals) {
      rowedApprovals = rowed;
      publishApprovals();
    }
  };

  // --- image viewer --------------------------------------------------------

  /** The images shown together with the open one, and its place among them. */
  let shownImages: ImageGroup | null = null;

  const viewImage = (group: ImageGroup | null) => {
    shownImages = group;
    const attachment = group?.images[group.index];
    const wasOpen = imageViewer !== null;
    if (group && attachment) {
      const { image, draws } = attachments.get(attachment.id, "image", attachment);
      imageViewer = buildImageViewerState({
        attachment,
        image: image ?? (draws ? "loading" : "unavailable"),
        position: group.images.length > 1 ? `${group.index + 1} of ${group.images.length}` : null,
        size: options.size(),
        cellPixels: cellPixels(),
      });
    } else imageViewer = null;
    state.set("imageViewer", imageViewer);
    if (wasOpen !== (imageViewer !== null)) options.paneReplacedChanged?.();
  };

  const openImage = (id: unknown) => {
    if (typeof id !== "string") return;
    const group = imageGroup(
      timelineRows(),
      id,
      (row) => view.expandedFolds.has(row.id) === startsOpen(row.turnId),
      workspaceRoot(),
    );
    const image = group?.images[group.index];
    if (!image || !attachments.get(id, "image", image).draws) return;
    viewImage(group);
    options.setMode("imagePreview");
  };

  /** Steps to the image before or after the open one, past either end to the other. */
  const stepImage = (by: 1 | -1) => {
    if (!imageViewer || !shownImages) return;
    const { images, index } = shownImages;
    viewImage({ images, index: (index + by + images.length) % images.length });
  };

  /** Close the viewer; the timeline under it never moved. */
  const closeImage = () => {
    if (!imageViewer) return;
    viewImage(null);
    if (options.mode() === "imagePreview") options.setMode("compose");
  };

  // --- clipboard -------------------------------------------------------------

  const tellCopied = (copied: boolean, said: string) => {
    store.setStatus(
      copied ? said : "Clipboard not supported by this terminal.",
      copied ? "success" : "warning",
    );
    return copied;
  };
  const copy = (text: string, label: string) =>
    tellCopied(options.copyToClipboard?.(text) ?? false, `${label} copied.`);

  /** Mark a code block or table as just copied; the mark clears itself. */
  const showCopied = (key: string) => {
    if (copiedTimer) clearTimeout(copiedTimer);
    copied = key;
    publishTimeline();
    copiedTimer = setTimeout(() => {
      copiedTimer = null;
      copied = null;
      publishTimeline();
    }, COPIED_MARK_MS);
    copiedTimer.unref?.();
  };

  /** The agent's latest finished reply, as it was written (its markdown). */
  const latestReply = () =>
    detail?.messages.findLast(
      (message) =>
        message.role === "assistant" && !message.streaming && message.text.trim().length > 0,
    ) ?? null;

  /** The keyboard's way to what automations and other agents sent, and to what an opened one offers. */
  const othersCommands = (): PaletteCommand[] => {
    const named = (detail?.messages ?? []).flatMap((message) => {
      const sender = sentByOther(message);
      if (!sender) return [];
      const label = otherLabel(
        sender,
        titleOfSender(sender, { threadTitle, automations }),
        drawnMessageText(message),
      );
      const title = [label.name, label.detail].filter((part) => part !== "").join(" · ");
      return [{ message, sender, title: clip(title, 80) }];
    });
    if (named.length === 0) return [];
    // The one opened last.
    const opened = [...view.expandedMessages]
      .flatMap((id) => named.find(({ message }) => message.id === id) ?? [])
      .at(-1);
    const automation = opened ? openAutomation(opened.sender, { automations }) : null;
    return [
      {
        id: "others-open",
        title: "Open a message from an automation or agent…",
        keywords: "unfold expand scheduled task sender",
        action: "palette.submenu",
        options: () =>
          named.toReversed().map(({ message, title }) => ({
            title,
            hint: relativeTime(message.createdAt),
            action: "timeline.message.show",
            payload: { id: message.id },
          })),
      },
      ...(opened
        ? [
            {
              id: "others-fold",
              title: `Fold message: ${opened.title}`,
              keywords: "close collapse",
              action: "timeline.message.toggle",
              payload: { id: opened.message.id },
            },
            {
              id: "others-copy",
              title: `Copy message: ${opened.title}`,
              keywords: "clipboard prompt",
              action: "timeline.copy",
              payload: copyOfMessage(opened.message),
            },
          ]
        : []),
      ...(opened && automation
        ? [
            {
              id: "others-automation",
              title: `Open automation: ${opened.title}`,
              keywords: "scheduled task",
              action: "section.open",
              payload: automation,
            },
          ]
        : []),
      ...(opened?.sender.kind === "agent" && opened.sender.threadId !== null
        ? [
            {
              id: "others-thread",
              title: `Open thread: ${opened.title}`,
              keywords: "sender agent",
              action: "link.open",
              payload: { url: senderThreadLink(opened.sender.threadId) },
            },
          ]
        : []),
    ];
  };

  const paletteCommands = (): PaletteCommand[] => [
    ...(viewedThreadId !== null
      ? [
          {
            id: "mute-alerts",
            title: muted.has(viewedThreadId)
              ? "Unmute alerts for this thread"
              : "Mute alerts for this thread",
            keywords: "mute unmute alerts notifications",
            action: "thread.alerts.toggleMute",
          },
        ]
      : []),
    ...(viewedThreadId !== null
      ? [
          {
            id: "scroll-to-end",
            title: "Jump to latest",
            keywords: "scroll end bottom",
            action: "timeline.showEnd",
          },
        ]
      : []),
    ...(latestReply()
      ? [
          {
            id: "copy-reply",
            title: "Copy reply",
            keywords: "clipboard markdown answer",
            action: "timeline.reply.copy",
          },
        ]
      : []),
    ...othersCommands(),
    ...noticeCommands(),
  ];

  /** `by` rows, or `page` view-heights (the timeline knows its height, less two rows so the last rows read stay in view). */
  const requestScroll = (
    to: "top" | "bottom" | null,
    by = 0,
    page = 0,
    reveal: { readonly key: string; readonly line: number } | null = null,
  ) => {
    // Any scroll the user makes cancels a Ctrl+Home, citation or match still waiting on pages.
    pendingStart = null;
    following = null;
    scrollSeq += 1;
    state.set("timelineScroll", { seq: scrollSeq, to, by, page, reveal });
  };

  // --- command output -----------------------------------------------------

  /** What an opened command showed last, and which version of the item that was. */
  const commandOutputs = new Map<
    string,
    {
      output: CommandOutput | null;
      failed: boolean;
      seq: number;
      key: string;
      at: number;
      timer: ReturnType<typeof setTimeout> | null;
    }
  >();
  /** Fewest ms between two fetches of one command's output while it prints. */
  const COMMAND_OUTPUT_MS = 100;
  /** The command just opened, whose output is brought into view when it arrives. */
  let openedCommand: string | null = null;
  /** Numbers the fetches, so a reply that is not for the newest one is dropped. */
  let commandSeq = 0;

  /** The folder the thread works in: its worktree, else its project's. */
  const workspaceRoot = (): string | null =>
    detail?.worktreePath ??
    store.getState().shell?.projects.find((project) => project.id === detail?.projectId)
      ?.workspaceRoot ??
    null;

  const workspace = (): Workspace => ({
    projectId: detail?.projectId ?? null,
    root: workspaceRoot(),
  });

  /** The call's turn item as the thread holds it now. */
  const callItem = (id: string): Record<string, unknown> | null => {
    for (const activity of detail?.activities ?? []) {
      const item = (activity.payload as { turnItem?: Record<string, unknown> } | null)?.turnItem;
      if (item?.id === id) return item;
    }
    return null;
  };

  /** The calls whose output the opened details of background work show. */
  const detailedLaunches = (): ReadonlyArray<string> => {
    const work = timeline?.items.findLast((item) => item.kind === "background");
    const opened = new Set(work?.lines.map((row) => row.opened?.id));
    const tasks =
      (detail as (OrchestrationThread & TuiThreadExtras) | null)?.pendingBackgroundTasks ?? [];
    return tasks.flatMap(({ taskId, launchId, printed }) =>
      printed && launchId && opened.has(`background:${taskId}`) ? [launchId] : [],
    );
  };

  const syncDetails = () => {
    for (const id of detailedLaunches()) syncCommand(id);
  };

  const showsOutput = (id: string) => view.openCommands.has(id) || detailedLaunches().includes(id);

  /**
   * Fetches an opened command's output when what the thread says of it moved: more
   * printed, or it ended. While it prints, at most every `COMMAND_OUTPUT_MS`.
   */
  const syncCommand = (id: string) => {
    if (!detail || !showsOutput(id)) return;
    const item = callItem(id);
    const key = `${String(item?.status)}:${String(item?.outputSize ?? "")}`;
    const held = commandOutputs.get(id);
    if (held?.key === key) return;
    if (held?.timer) return;
    const wait = held ? held.at + COMMAND_OUTPUT_MS - Date.now() : 0;
    const fetchNow = () => {
      const current = commandOutputs.get(id);
      if (current) current.timer = null;
      if (!detail || !showsOutput(id)) return;
      const latest = callItem(id);
      const latestKey = `${String(latest?.status)}:${String(latest?.outputSize ?? "")}`;
      const threadId = detail.id;
      const seq = ++commandSeq;
      commandOutputs.set(id, {
        output: current?.output ?? null,
        failed: false,
        seq,
        key: latestKey,
        at: Date.now(),
        timer: null,
      });
      client.getCommandOutput(threadId as never, id).then(
        ({ output }) => {
          const now = commandOutputs.get(id);
          if (!now || now.seq !== seq || detail?.id !== threadId) return;
          const parse = latest?.type === "dynamic_tool" ? parseToolResult : parseCommandOutput;
          now.output = parse(output);
          publishTimeline();
          revealAnswered(id);
          syncCommand(id);
        },
        () => {
          const now = commandOutputs.get(id);
          if (!now || now.seq !== seq) return;
          // Kept as the answer, so the row says so rather than loading for good; the
          // next change to the command asks again.
          now.failed = true;
          now.key = "";
          publishTimeline();
          revealAnswered(id);
        },
      );
    };
    if (wait > 0) {
      const timer = setTimeout(fetchNow, wait);
      if (held) held.timer = timer;
    } else {
      fetchNow();
    }
  };

  const dropCommandOutputs = () => {
    for (const held of commandOutputs.values()) if (held.timer) clearTimeout(held.timer);
    commandOutputs.clear();
  };

  const toggleCommand = (id: string) => {
    const open = new Set(view.openCommands);
    if (open.has(id)) {
      open.delete(id);
      const held = commandOutputs.get(id);
      if (held?.timer) clearTimeout(held.timer);
      commandOutputs.delete(id);
      setView({ openCommands: open });
      syncDetails();
      return;
    }
    open.add(id);
    setView({ openCommands: open });
    openedCommand = id;
    syncCommand(id);
  };

  /** What a click opens or closes stays where it is on screen (`heldRow.ts`). */
  const holdRow = (action: string, payload: unknown) => {
    const hold = heldRow(timeline?.items ?? [], action, payload);
    if (!hold) return;
    scrollSeq += 1;
    state.set("timelineScroll", { seq: scrollSeq, to: null, by: 0, page: 0, reveal: null, hold });
  };

  const toggleThought = (id: string) => {
    setView({ openThoughts: toggled(view.openThoughts, id) });
    if (view.openThoughts.has(id)) revealOpened(id);
  };

  /** Shows what a call the user just opened came to: its output, or that there is none to be had. */
  const revealAnswered = (id: string) => {
    if (openedCommand !== id) return;
    openedCommand = null;
    revealOpened(id);
  };

  /** Scrolls until what the call opened into is in view, unless its own row has left the view. */
  const revealOpened = (id: string) => {
    for (const { key, lines } of timeline?.items ?? []) {
      const at = lines.findIndex((row) => row.opened?.id === id);
      if (at < 0) continue;
      const line = lines.slice(0, at).reduce((sum, row) => sum + (row.image?.rows ?? 1), 0);
      const reveal = { key, line, through: line + lines[at]!.opened!.rows };
      scrollSeq += 1;
      state.set("timelineScroll", { seq: scrollSeq, to: null, by: 0, page: 0, reveal });
      return;
    }
  };

  const setView = (next: Partial<TimelineView>) => {
    view = { ...view, ...next };
    publishTimeline();
  };

  const showOlder = () => {
    if (!detail || !timeline) return;
    if (timeline.windowStart > 0) {
      setView({ windowEnd: timeline.windowStart });
    } else if (page?.hasMore && !page.loadingOlder) {
      pendingStart = null;
      pendingOlder = { detailId: detail.id, rowCount: timeline.rowCount };
      client.loadOlderThreadTurns(detail.id as never);
      // The page lands above the row being read; the timeline keeps that row in place.
      return;
    }
    requestScroll("top");
  };

  /** Loads the rest of the turn the loaded history starts inside. */
  const loadRestOfTurn = () => {
    if (detail && page?.partialTurn && !page.loadingOlder)
      client.loadOlderThreadTurns(detail.id as never, "run");
  };

  /** Folds or opens a turn's work; opening one that is loaded in part loads the rest. */
  const toggleFold = (id: string) => {
    const showsRest = () => timeline?.items.some((row) => row.key === REST_OF_TURN_KEY) ?? false;
    const before = showsRest();
    setView({ expandedFolds: toggled(view.expandedFolds, id) });
    if (!before && showsRest()) loadRestOfTurn();
  };

  /** Back to the newest rows and the bottom, from wherever the window and scroll are. */
  const showEnd = () => {
    marked = null;
    if (view.windowEnd !== null) setView({ windowEnd: null });
    requestScroll("bottom");
  };

  /**
   * The thread's first message, like the desktop's Home: the turns not loaded yet are asked for
   * (a page at a time, as "load earlier turns" does) and the view lands on the first rows once
   * they are all here.
   */
  const showStart = () => {
    pendingStart = null;
    if (detail && page?.hasMore) {
      // A "load earlier turns" already out is Home's first page now: Home drives it to the start.
      pendingOlder = null;
      pendingStart = detail.id;
      if (!page.loadingOlder) client.loadOlderThreadTurns(detail.id as never);
      return;
    }
    scrollToFirstRows();
  };

  const scrollToFirstRows = () => {
    if (timeline && timeline.windowStart > 0) {
      const end = Math.min(timeline.rowCount, TIMELINE_WINDOW_SIZE);
      setView({ windowEnd: end === timeline.rowCount ? null : end });
    }
    requestScroll("top");
  };

  /** Keeps asking for earlier pages while Ctrl+Home waits, then shows the start. */
  const settleStart = () => {
    if (pendingStart === null) return;
    if (pendingStart !== detail?.id) {
      pendingStart = null;
    } else if (page?.loadingOlder) {
      return;
    } else if (page?.error) {
      // Starting a request clears the error (threads.ts loadEarlier), so one here means the last
      // request failed; hasMore is still true, and asking again would loop on the same failure.
      pendingStart = null;
      store.setStatus(`Could not load earlier turns: ${page.error}`, "error");
    } else if (page?.hasMore) {
      // The last request ended with the cursor moved: ask for the next page. (One asked too early
      // is answered "busy" by the history controller.)
      client.loadOlderThreadTurns(detail.id as never);
    } else {
      pendingStart = null;
      scrollToFirstRows();
    }
  };

  const follow = (what: Omit<NonNullable<typeof following>, "pages" | "asked">) => {
    following = { ...what, pages: 0, asked: null };
    pendingStart = null;
    pendingOlder = null;
    settleFollowing();
  };

  /** Asks for earlier pages until what is followed is held, then shows it. */
  const settleFollowing = () => {
    if (!following) return;
    const selected = store.getState().selection;
    if (selected?.kind !== "thread" || selected.id !== following.threadId) {
      following = null;
      return;
    }
    // The thread is still opening.
    if (detail?.id !== following.threadId) return;
    if (following.show()) {
      following = null;
      return;
    }
    if (page?.loadingOlder || (following.pages > 0 && page === following.asked)) return;
    if (following.pages > 0 && page?.error) {
      store.setStatus(following.failed, "error");
    } else if (page?.hasMore && following.pages < following.limit) {
      following.pages += 1;
      following.asked = page;
      client.loadOlderThreadTurns(detail.id as never);
      return;
    } else {
      store.setStatus(following.missing, "warning");
    }
    following = null;
  };

  const followCitation = (citation: AssistantCitation) => {
    found = null;
    follow({
      threadId: citation.threadId,
      limit: CITATION_PAGES,
      failed: "Could not load the cited response",
      missing: "Could not open the cited response",
      show: () => {
        const reply = detail!.messages.find(
          (message) => message.id === citation.messageId && message.role === "assistant",
        );
        if (!reply) return false;
        const place = locateCitation(renderedReply(reply.text), citation);
        const shown = showRow(isMessage(reply.id), { messageId: reply.id, place });
        if (shown && !place) store.setStatus("The quoted text has changed", "warning");
        return shown;
      },
    });
  };

  const showSaid = (threadId: string, { role, createdAt, query }: SaidPlace) => {
    found = null;
    const at = Date.parse(createdAt);
    follow({
      threadId,
      limit: Infinity,
      failed: "Could not load the message that was found",
      missing: "The message that was found is not in the thread",
      show: () => {
        const message = detail!.messages.find(
          (held) => held.role === role && Date.parse(held.createdAt) === at,
        );
        if (!message) return false;
        // Found by its words in any order: the longest one says where, if they are apart.
        const longest = query.split(/\s+/).toSorted((a, b) => b.length - a.length)[0]!;
        const words = [query, longest].find((text) => findAll(message.text, text).count > 0);
        const place = words === undefined ? null : { query: words, occurrence: 0 };
        return showRow(isMessage(message.id), { messageId: message.id, place });
      },
    });
  };

  const isMessage = (id: string) => (row: FoldableRow) =>
    row.kind === "message" && row.message.id === id;

  /**
   * Goes to the match find in thread has selected and marks it, however far back its turn is;
   * `stay` only marks it, for a thread counted again while it is read. Null marks none.
   */
  const showFound = (match: FoundMatch | null, stay: boolean) => {
    const moved =
      match?.entryId !== found?.entryId ||
      match?.occurrence !== found?.occurrence ||
      match?.query !== found?.query;
    if (stay && !moved) return;
    const onItsWay = found !== null && following !== null;
    found = match;
    if (!match) {
      if (onItsWay) following = null;
      marked = null;
      publishTimeline();
    } else if (!stay) {
      follow({
        threadId: detail?.id ?? "",
        limit: Infinity,
        failed: "Could not load the turn this match is in",
        missing: "This match is not shown in the thread",
        show: () => found !== null && showMatch(found),
      });
    } else if (!onItsWay) {
      marked = markOf(match);
      publishTimeline();
    }
  };

  const markOf = ({ entryId, query, occurrence }: FoundMatch): TimelineMark => {
    // The MC counts the matches in the prefix an older one wrote too, which is not drawn.
    const message = detail?.messages.find(({ id }) => id === entryId);
    const sender = message ? sentByOther(message) : null;
    const prefix = sender?.kind === "automation" ? sender.prefix : "";
    const drawn = occurrence - (prefix === "" ? 0 : findAll(prefix, query).count);
    return { messageId: entryId, place: drawn < 0 ? null : { query, occurrence: drawn } };
  };

  const showMatch = (match: FoundMatch): boolean => {
    if (showRow(isMessage(match.entryId), markOf(match))) return true;
    // A question has its row among the turn's work; a plan is drawn at the end, and only the one
    // that waits for the user. The turn of one that has no row says where it was.
    const asked = (entry: WorkLogEntry) => entry.item?.id === match.entryId;
    if (showCall(asked)) return true;
    const turnId = match.runId as string | null;
    if (turnId === null) return false;
    const plan = detail?.proposedPlans.find((held) => held.id === timeline?.plan?.id);
    if (plan?.turnId === turnId) {
      showEnd();
      return true;
    }
    return showRow(
      (row) =>
        row.kind === "message"
          ? row.message.turnId === turnId
          : row.groupedEntries.some((entry) => entry.turnId === turnId),
      null,
    );
  };

  const showCall = (is: (entry: WorkLogEntry) => boolean) =>
    showRow((row) => row.kind === "work" && row.groupedEntries.some(is), null, is);

  /** Goes to the call that launched background work, however far back its turn is. */
  const showLaunch = (taskId: string) => {
    if (!detail) return;
    found = null;
    follow({
      threadId: detail.id,
      limit: Infinity,
      failed: "Could not load the turn this was started in",
      missing: "The call that started this is not in the thread",
      show: () => showCall(({ item }) => item !== undefined && isLaunchOf(taskId, item)),
    });
  };

  const timelineRows = (): ReadonlyArray<TimelineRow> => {
    const shown = withOutgoing();
    return shown
      ? deriveTimelineEntries(
          shown.messages,
          shown.activities,
          shown.latestTurn ?? null,
          page?.partialTurn ?? null,
        )
      : [];
  };

  /** Whether a turn starts open: it was cut off, or it is the last one and failed. */
  const startsOpen = (turnId: string) =>
    interruptedTurns.has(turnId) ||
    (detail?.latestTurn?.state === "error" && detail.latestTurn.turnId === turnId);

  /**
   * Mounts the rows around the last one `holds` accepts, opens what folds it away, draws `mark`
   * and scrolls to it, or to the call `is` accepts in it. False when no turn held has such a row.
   */
  const showRow = (
    holds: (row: FoldableRow) => boolean,
    mark: TimelineMark | null,
    is?: (entry: WorkLogEntry) => boolean,
  ): boolean => {
    if (!detail || !timeline) return false;
    const rows = timelineRows();
    const inside = (row: TimelineRow): ReadonlyArray<FoldableRow> => {
      if (row.kind === "turn-fold") return row.hiddenRows;
      return row.kind === "message" || row.kind === "work" ? [row] : [];
    };
    const index = rows.findLastIndex((row) => inside(row).some(holds));
    const row = rows[index];
    const held = row && inside(row).findLast(holds);
    if (!row || !held) return false;
    const open = row.kind === "turn-fold" && startsOpen(row.turnId);
    // What starts open is in the set once it was closed.
    const opened = (set: ReadonlySet<string>, id: string) => {
      const next = new Set(set);
      if (open) next.delete(id);
      else next.add(id);
      return next;
    };
    const mounted = index >= timeline.windowStart && index < timeline.windowEnd;
    const end = Math.min(rows.length, index + TIMELINE_WINDOW_SIZE / 2);
    marked = mark;
    setView({
      ...(row.kind === "turn-fold" ? { expandedFolds: opened(view.expandedFolds, row.id) } : {}),
      ...(held.kind === "work"
        ? { expandedGroups: opened(view.expandedGroups, held.id) }
        : { expandedMessages: new Set(view.expandedMessages).add(held.message.id) }),
      windowEnd: mounted ? view.windowEnd : end === rows.length ? null : end,
    });
    const shown = timeline.items.find((entry) => entry.key === held.id);
    const call = is && held.kind === "work" ? held.groupedEntries.findLast(is)?.id : undefined;
    const above = shown?.lines.findIndex((row) => call !== undefined && row.call === call) ?? 0;
    const line =
      shown?.marked ??
      shown?.lines.slice(0, Math.max(0, above)).reduce((n, row) => n + (row.image?.rows ?? 1), 0) ??
      0;
    requestScroll(null, 0, 0, { key: held.id, line });
    return true;
  };

  /** The keyboard's way to the prompt HAL-C2 sent for itself (after a restart), and back. */
  const noticeCommands = (): PaletteCommand[] => {
    const id = latestPromptNotice(detail?.activities ?? []);
    if (id === null) return [];
    const open = view.expandedMessages.has(id);
    return [
      {
        id: "notice-prompt",
        title: open ? "Fold what HAL-C2 told the agent" : "Show what HAL-C2 told the agent",
        keywords: "restart resumed notice prompt",
        action: open ? "timeline.message.toggle" : "timeline.notice.show",
        payload: { id },
      },
    ];
  };
  const showNotice = (id: string) => {
    view = { ...view, expandedMessages: new Set(view.expandedMessages).add(id) };
    showRow(
      (row) => row.kind === "work" && row.groupedEntries.some((entry) => entry.id === id),
      null,
    );
  };

  const showNewer = () => {
    if (!timeline) return;
    const end = Math.min(timeline.rowCount, timeline.windowEnd + TIMELINE_WINDOW_SIZE);
    setView({ windowEnd: end === timeline.rowCount ? null : end });
    requestScroll("top");
  };

  /** Once an older page lands, keep the window on the rows that arrived. */
  const settleOlderPage = () => {
    // A request goes on for pages until a turn starts; the place is found once it is done.
    if (!pendingOlder || !timeline || page?.loadingOlder) return;
    if (pendingOlder.detailId !== detail?.id) {
      pendingOlder = null;
    } else if (timeline.rowCount > pendingOlder.rowCount) {
      // Everything still fits the window: the page just grows the timeline upward.
      if (timeline.rowCount <= TIMELINE_WINDOW_SIZE) {
        pendingOlder = null;
        return;
      }
      const end = timeline.rowCount - pendingOlder.rowCount;
      pendingOlder = null;
      setView({ windowEnd: end });
      requestScroll("top");
    } else {
      pendingOlder = null;
    }
  };

  const toggleDir = (turnCount: number, path: string) => {
    const collapsedDirs = new Map(view.collapsedDirs);
    collapsedDirs.set(turnCount, toggled(collapsedDirs.get(turnCount) ?? new Set(), path));
    setView({ collapsedDirs });
  };

  const toggleAllDirs = (turnCount: number) => {
    const all = checkpointDirPaths(detail, turnCount);
    const collapsed = view.collapsedDirs.get(turnCount) ?? new Set<string>();
    const allCollapsed = all.length > 0 && all.every((path) => collapsed.has(path));
    const collapsedDirs = new Map(view.collapsedDirs);
    collapsedDirs.set(turnCount, allCollapsed ? new Set() : new Set(all));
    setView({ collapsedDirs });
  };

  // --- approvals, questions, plan -----------------------------------------

  const publishApprovals = () => {
    const count = approvals.length;
    const index = Math.min(approvalIndex, Math.max(0, count - 1));
    const active = approvals[index] ?? null;
    // What the panel says: the requests with no row, and the selected one while its
    // row is off screen, so nothing is answered that cannot be seen.
    const unrowed = approvals.filter(
      (approval) =>
        !rowOf(approval) || (approval === active && rowsInView?.[rowOf(approval)!] === false),
    );
    const spoken = active && unrowed.includes(active) ? active : null;
    const said = spoken ? describeApproval(spoken, keyName) : null;
    // With the selected request on its row, the panel names another and how to reach it.
    const named = spoken ?? unrowed[0] ?? null;
    const chooseKeys = keyPair(keyName("approval.previous"), keyName("approval.next"));
    // The icon a call waiting for the user has on a row.
    const icon = TOOL_ICONS.userInput.glyph;
    const countText = named && count > 1 ? `${approvals.indexOf(named) + 1}/${count}` : "";
    // What kind of permission the selected request wants.
    const title = named ? approvalTitle(named.requestKind) : "";
    const items = unrowed.map((approval) => {
      const label = `${approval.requestKind}${approval.detail ? `: ${approval.detail}` : ""}`;
      return {
        requestId: approval.requestId,
        label,
        active: approval === active,
        failure: failedApprovals.get(approval.requestId) ?? "",
        ask: askKey(detail?.id ?? "", approval, label),
      };
    });
    // The answer chords are offered only for the request they would answer.
    const select = keyed(chooseKeys, said ? "select" : "select it to answer").join("");
    approvalOnPanel = items.find((item) => item.active)?.ask ?? null;
    const read = approvalOnPanel ?? items[0]?.ask ?? "";
    if (commandPage.key !== read) commandPage = { key: read, at: 0 };
    approvalPanel = named
      ? approvalForm(
          {
            icon,
            countText,
            title,
            items,
            reason: said?.reason ?? "",
            why: said?.why ?? "",
            warnings: said?.warnings ?? [],
            answers: said?.answers ?? [],
            answerKeys: said?.canRespond
              ? (keyPair(keyName("approval.approve"), keyName("approval.decline")) ?? "")
              : "",
            select: said && (count < 2 || !said.canRespond) ? "" : select,
            problem: said?.problem ?? "",
            moreKey: (keyName("timeline.pageDown") ?? "").replace("PageDown", "PgDn"),
          },
          Math.max(8, (timeline?.width ?? 80) - 2),
          panelRoom ?? Infinity,
          commandPage.at,
          palette,
        )
      : null;
    state.set("approvals", {
      count,
      index,
      panel: unrowed.length > 0,
      countText,
      title,
      items,
      // What Approvals.qml draws, fitted to the pane.
      form: approvalPanel,
      options: said?.options ?? [],
      warnings: said?.warnings ?? [],
      reason: said?.reason ?? "",
      why: said?.why ?? "",
      canRespond: said?.canRespond ?? false,
      problem: said?.problem ?? "",
      hint: said
        ? said.canRespond
          ? [...(count > 1 && select !== "" ? [select] : []), ...said.chords].join(" · ")
          : ""
        : named
          ? select
          : "",
    });
    // They offer only what can be answered now.
    publishHints();
    // Say once why a request cannot be answered.
    if (active?.notResumable && toldGone !== active.requestId) {
      toldGone = active.requestId;
      store.setStatus(PROVIDER_GONE, "error");
    }
  };

  /**
   * The answer button, as the desktop's: "Next question" until the last question,
   * which sends every answer ("Submit answers", or "Submit answer" for one).
   */
  const answerButton = () => {
    const questions = activeQuestion()?.questions ?? [];
    // On the last question with another still unanswered, the button goes back to it.
    const last =
      question.questionIndex >= questions.length - 1 &&
      questions.every(
        (entry, index) => index === question.questionIndex || answerOf(entry) !== null,
      );
    if (!last) return "Next question";
    return questions.length > 1 ? "Submit answers" : "Submit answer";
  };

  const childName = () => (child && threadTitle(child.threadId)) || "A subagent";

  const offersSkill = (name: string) => options.offersSkill?.(name) ?? false;

  /** A button of the card and the key that does the same; `link` is what the terminal opens. */
  const buttonText = (label: string, action: string, link?: string) => {
    const key = keyName(action, "userInput");
    return styled(
      chunk(label, { fg: palette.accent, ...(link === undefined ? {} : { link }) }),
      key === null ? null : chunk(` ${key}`, { fg: palette.dim }),
    );
  };
  const chunkLine = (text: string, shown: boolean) =>
    styled(chunk(text, { fg: shown ? palette.accent : palette.dim }));

  /**
   * The rows a question and its options take. On a short terminal both take fewer, so the
   * option Enter would send is always on the screen.
   */
  const questionRoom = (current: UserInputQuestion) => {
    const room = Math.max(2, (options.terminalRows?.() ?? Infinity) - QUESTION_AROUND_ROWS);
    const drawn = questionLines(
      current.question,
      questionWidth(),
      questionsReadRtl(activeQuestion()?.questions ?? []),
      palette,
      Math.min(QUESTION_ROWS, Math.ceil(room / 2)),
      options.commitDiffs?.(),
    );
    const window = Math.min(USER_INPUT_OPTION_WINDOW, Math.max(1, room - drawn.rows));
    return { drawn, window };
  };
  /** ComposerPendingUserInputPanel: labels clip to the composer, less its frame and marker. */
  const questionWidth = () => Math.max(8, (options.composerWidth?.() ?? 64) - 8);

  const publishUserInput = () => {
    publishQuestion();
    options.onQuestionChange?.();
  };
  const publishQuestion = () => {
    const pending = activeQuestion();
    const current = pending?.questions[question.questionIndex] ?? null;
    if (!pending || !current) {
      state.set("userInput", { pending: false, active: false, deferred: false, options: [] });
      return;
    }
    const selected = question.selections[current.id] ?? [];
    const count = current.options.length;
    const at = highlight();
    const { drawn, window } = questionRoom(current);
    const start = Math.min(Math.max(0, at - window + 1), Math.max(0, count - window));
    const total = pending.questions.length;
    const rtl = questionsReadRtl(pending.questions);
    /** A row's parts from the side the card reads from. */
    const ordered = (...parts: Array<TextChunk | null>) =>
      styled(...(rtl ? parts.reverse() : parts));
    const labelRoom = questionWidth();
    const signIn = current.secret ? signInAddress(current.signInUrl) : null;
    const { reference } = question;
    const waiting = waitingQuestions();
    const nextCard = waiting.length > 1 ? keyName("userInput.nextQuestion", "userInput") : null;
    state.set("userInput", {
      pending: true,
      active: !question.deferred,
      deferred: question.deferred,
      requestId: pending.requestId,
      // Whose answer the field holds: what was typed for another is never undone into it.
      document: `${requestKey(pending)} ${question.questionIndex}`,
      header: current.header,
      question: current.question,
      questionIndex: question.questionIndex,
      count: total,
      countText: total > 1 ? `(${question.questionIndex + 1} of ${total})` : "",
      multiSelect: current.multiSelect,
      // The answer field is there only for a question that takes a typed answer.
      typedAnswer: current.allowCustomAnswer !== false,
      answerPlaceholder:
        current.options.length === 0
          ? "Type your answer"
          : current.multiSelect
            ? "pick an option above, or type your own, then Enter"
            : "Type your own answer, or leave blank to use the selected option",
      windowStart: start,
      options: current.options.slice(start, start + window).map((option, offset) => {
        const index = start + offset;
        const isSelected = selected.includes(option.label);
        const highlighted = index === at;
        const label = clip(option.label, labelRoom);
        const room = labelRoom - Bun.stringWidth(label) - 2;
        const about = option.description === option.label ? "" : oneLine(option.description);
        const box = current.multiSelect ? (isSelected ? "[x]" : "[ ]") : isSelected ? "(•)" : "( )";
        return {
          index,
          label: option.label,
          description: option.description,
          highlighted,
          selected: isSelected,
          text: `${highlighted ? "▸" : " "} ${box} ${option.label}`,
          line: ordered(
            chunk(highlighted ? (rtl ? " ◂" : "▸ ") : "  ", {
              fg: highlighted ? palette.accent : palette.dim,
            }),
            chunk(rtl ? ` ${box}` : `${box} `, { fg: isSelected ? palette.accent : palette.dim }),
            chunk(drawnLabel(label, labelRoom), { fg: highlighted ? palette.text : palette.dim }),
            about && room > 3 ? chunk("  ") : null,
            about && room > 3 ? chunk(drawnLabel(about, room), { fg: palette.dim }) : null,
          ),
        };
      }),
      customAnswer: question.customAnswer,
      secret: current.secret === true,
      signIn: signIn && {
        href: signIn.href,
        text: buttonText(
          signInLabel(signIn.host, labelRoom - 5),
          "userInput.signIn.open",
          signIn.href,
        ),
      },
      reference:
        current.secret && takesReference(pending.requestId)
          ? {
              key: requestKey(pending),
              held: reference,
              text: buttonText(
                reference
                  ? clip(referenceOnCard(reference), labelRoom - 5)
                  : "From a secret provider…",
                "userInput.reference",
              ),
            }
          : null,
      problem: question.problem,
      cards:
        waiting.length > 1
          ? waiting.map((entry) => {
              const key = requestKey(entry);
              const shown = key === requestKey(pending);
              const sent = answering.has(key);
              const label = clip(printable(oneLine(entry.questions[0]!.header)), 24);
              return {
                key,
                shown,
                text: chunkLine(`${sent ? "✓" : shown ? "▸" : "·"} ${label}`, shown),
              };
            })
          : [],
      comments: (question.comments[current.id] ?? []).map((record) => `▪ ${record.label}`),
      rtl,
      skills: takesMore(current)
        ? skillsIn(question.customAnswer, offersSkill).map((name) => ({
            name,
            label: `$${clip(printable(name), labelRoom - 3)}`,
          }))
        : [],
      files: (question.files[current.id] ?? []).map(({ id, name }) => {
        const upload = options.uploads?.()?.status(id);
        const failed = upload?.phase === "failed";
        const label = failed
          ? `↻ ${upload.reason}`
          : `× ${printable(name)}${upload?.phase === "done" ? "" : " · uploading"}`;
        return { id, failed, text: clip(label, labelRoom) };
      }),
      headerLine: ordered(
        question.fromChild
          ? chunk(`${clip(childName(), Math.floor(labelRoom / 2))} asks · `, { fg: palette.dim })
          : null,
        chunk(drawnLabel(current.header, labelRoom), { fg: palette.accent }),
        total > 1 ? chunk("  ") : null,
        total > 1
          ? chunk(`(${question.questionIndex + 1} of ${total})`, { fg: palette.dim })
          : null,
        // The options are a window on a longer list.
        count > window
          ? chunk(`  ${start + 1}–${start + window} of ${count} options`, { fg: palette.dim })
          : null,
      ),
      drawnQuestion: current.secret
        ? secretLines(current, labelRoom, rtl, palette, options.size().rows)
        : drawn,
      hint: [
        ...(current.multiSelect
          ? ["↑/↓ move", "Space toggle"]
          : current.options.length > 0
            ? ["↑/↓ select"]
            : []),
        "Enter submit",
        ...(nextCard ? [`${nextCard} next request`] : []),
        "Esc defer",
      ].join(" · "),
      primaryActionLabel: answerButton(),
    });
  };

  /** Key hints the thread adds to the prompt's own (^Y, ^A/^R, a set-aside question). */
  const publishHints = () => {
    const plan = detail ? latestActionableProposedPlan(detail) : null;
    const asked = activeApproval();
    const decline = keyName("approval.decline");
    const walk = keyPair(keyName("approval.previous"), keyName("approval.next"));
    // A key that answers nothing now is not offered.
    const answers = tooShort()
      ? keyed(decline, "decline")
      : keyed(
          keyPair(keyName("approval.approve"), decline),
          approvals.length > 1 && walk ? `approve (${walk})` : "approve",
        );
    const items = [
      ...(plan ? keyed(keyName("plan.implement"), "implement") : []),
      ...(asked ? answers : []),
    ];
    const reopen = keyName("userInput.reopen");
    const banner =
      activeQuestion() && question.deferred
        ? `⚠ question pending${reopen === null ? "" : ` — ${reopen} to answer`}`
        : null;
    state.set("threadHints", { items, text: items.join(" · "), banner });
  };

  const publishInteraction = () => {
    publishApprovals();
    publishUserInput();
  };

  const setQuestion = (next: Partial<QuestionState>) => {
    question = { ...question, ...next };
    publishUserInput();
    publishHints();
    reconcileMode();
  };

  const activeApproval = () => approvals[Math.min(approvalIndex, approvals.length - 1)] ?? null;

  const APPROVAL_STATUS: Record<ProviderApprovalDecision, [string, string, string]> = {
    accept: ["Approving…", "Approved.", "Approval failed"],
    acceptForSession: ["Approving…", "Approved for this session.", "Approval failed"],
    acceptAlways: ["Approving…", "Always approved.", "Approval failed"],
    decline: ["Declining…", "Declined.", "Decline failed"],
    cancel: ["Cancelling…", "Request cancelled.", "Cancel failed"],
  };

  /** Says that a press was held back, when it may have been meant for the request before this one. */
  const heldBack = (guard: AnswerGuard): boolean => {
    if (!guard.holds()) return false;
    store.setStatus("Another request took its place. Press again to answer this one.", "info");
    return true;
  };

  /** The answer did not get to `approval` of the thread `threadId`: it can be given again. */
  const approvalFailed = (threadId: string, approval: PendingApproval, why: string) => {
    const { requestId } = approval;
    if (threadId === detail?.id) {
      const now = approvals.find((entry) => entry.requestId === requestId);
      // Another was asked under its id, with an answer of its own.
      if (now && requestKey(now) !== requestKey(approval)) return;
      if (now) failedApprovals.set(requestId, why);
    }
    answeringApprovals.delete(requestId);
    publishTimeline();
    publishApprovals();
  };

  /** The `askKey` of the row that asks for `approval`; undefined without one. */
  const rowOf = (approval: PendingApproval): string | undefined =>
    timeline?.approvalAnchors.find(({ requestId }) => requestId === approval.requestId)?.ask;

  /** There is no room to show what the selected request asks for. */
  const tooShort = (): boolean =>
    approvalOnPanel === null ? panelRoom === 0 : approvalPanel?.readable === false;

  /** Why the selected request cannot be approved now: the screen does not show it. */
  const unread = (approval: PendingApproval): string | null => {
    if (options.conversationShown?.() === false)
      return "Go back to the conversation to read what it asks for.";
    if (tooShort()) return `${TOO_SHORT} what it asks for.`;
    const drawn = options.drawnAsks?.() ?? null;
    return drawn === null || drawn.has(approvalOnPanel ?? rowOf(approval) ?? "")
      ? null
      : "It is shown now: press again to approve it.";
  };

  const answerApproval = (decision: ProviderApprovalDecision, reply?: string) => {
    const approval = activeApproval();
    if (!detail || !approval || answeringApprovals.has(approval.requestId)) return;
    if (heldBack(approvalGuard)) return;
    if (approval.notResumable) {
      store.setStatus(PROVIDER_GONE, "error");
      return;
    }
    // Declining and stopping need no reading.
    const approves = decision !== "decline" && decision !== "cancel";
    // A click may have chosen another than the panel holds.
    if (approves) publishApprovals();
    const held = approves ? unread(approval) : null;
    if (held !== null) {
      store.setStatus(held, "warning");
      publishTimeline();
      return;
    }
    const [busy, done, failed] = APPROVAL_STATUS[decision];
    store.setStatus(busy, "busy");
    const threadId = detail.id;
    answeringApprovals.set(approval.requestId, threadId);
    if (failedApprovals.delete(approval.requestId)) publishApprovals();
    publishTimeline();
    // A reply is the user's draft: it leaves the prompt only once the MC took it, so a
    // provider that refuses it (every one but Claude) leaves it to edit, or to ^R without.
    client.approve(threadId as never, approval.requestId as never, decision, reply).then(
      () => {
        if (reply !== undefined) options.clearPromptText?.();
        store.setStatus(reply === undefined ? done : "Declined with your reply.", "success");
      },
      (error) => {
        const why = `${failed}: ${printable(errorText(error))}`;
        approvalFailed(threadId, approval, why);
        store.setStatus(why, "error");
      },
    );
  };

  const declineApprovals = (): Promise<void> | null => {
    const threadId = detail?.id;
    const waiting = approvals.filter(
      (approval) => !approval.notResumable && !answeringApprovals.has(approval.requestId),
    );
    if (threadId === undefined || waiting.length === 0) return null;
    for (const { requestId } of waiting) {
      answeringApprovals.set(requestId, threadId);
      failedApprovals.delete(requestId);
    }
    publishTimeline();
    // Every answer is awaited, also after one failed: a retry leaves out the ones on their way.
    return Promise.allSettled(
      waiting.map((approval) =>
        client
          .approve(threadId as never, approval.requestId as never, "decline")
          .catch((error: unknown) => {
            const why = `The approval could not be declined: ${printable(errorText(error))}`;
            approvalFailed(threadId, approval, why);
            throw new Error(why);
          }),
      ),
    ).then((answers) => {
      const refused = answers.find((answer) => answer.status === "rejected");
      if (refused) throw refused.reason;
    });
  };

  /** A button on an approval's row answers that request, whichever is selected. */
  const selectApproval = (payload: unknown) => {
    const requestId = (payload as { requestId?: unknown } | null | undefined)?.requestId;
    const index = approvals.findIndex((approval) => approval.requestId === requestId);
    if (index >= 0) {
      approvalIndex = index;
      approvalGuard.chose(requestKey(approvals[index]!));
    } else if (requestId !== undefined) return false;
    return approvals.length > 0;
  };

  /**
   * The highlighted option, which Enter takes. Until the user moves, it is the
   * one already picked, else the first; a request of several questions has none,
   * so Enter alone never moves past a question with no answer. Nor has one with a
   * file attached: the file is an answer by itself.
   */
  const highlight = (): number => {
    if (question.optionIndex !== null) return question.optionIndex;
    const pending = activeQuestion();
    const current = pending?.questions[question.questionIndex];
    if (!pending || !current) return -1;
    const picked = current.options.findIndex((option) =>
      question.selections[current.id]?.includes(option.label),
    );
    if (picked >= 0) return picked;
    return current.multiSelect || (pending.questions.length === 1 && !hasFiles(current)) ? 0 : -1;
  };

  /** What the panel shows for one question: what was typed for it, and no move made yet. */
  const shownQuestion = (
    pending: PendingUserInput | null,
    index: number,
    typed: QuestionState["typed"],
  ) => {
    const entry = pending?.questions[index];
    return {
      questionIndex: index,
      optionIndex: null,
      customAnswer: (entry && typed[entry.id]) ?? entry?.initialAnswer ?? "",
    };
  };

  /** Keeps what the user did on the open question for when the thread is opened again. */
  const holdAnswer = () => {
    const { key, threadId } = question;
    if (!key || (threadId && deleted.has(threadId))) return;
    const { requestId, questionIndex, selections, typed, comments, files, asked } = question;
    const { reference, problem } = question;
    heldAnswers.set(key, {
      requestId,
      questionIndex,
      selections,
      typed,
      comments,
      files,
      threadId,
      asked,
      reference,
      problem,
    });
  };

  /** The thread was deleted: what was written for its questions goes, with its files. */
  const forgetThread = (threadId: string) => {
    deleted.add(threadId);
    for (const [key, held] of heldAnswers) {
      if (held.threadId === threadId) heldAnswers.delete(key);
    }
    followAway();
    options.onQuestionChange?.();
  };

  /** Puts what the user wrote for a question nobody answered back in its thread's draft. */
  const giveBack = (threadId: string, { asked, typed, comments, files }: HeldAnswer) => {
    const text = asked
      .flatMap((entry) => {
        if (entry.secret) return [];
        const written = typed[entry.id]?.trim();
        return written && written !== entry.initialAnswer?.trim() ? [written] : [];
      })
      .join("\n\n");
    const records = asked.flatMap((entry) => comments[entry.id] ?? []);
    const attached = asked.flatMap((entry) => files[entry.id] ?? []);
    if (text || records.length > 0 || attached.length > 0)
      options.giveBack?.(threadId, text, records, attached);
  };

  /**
   * Lets go of the held answers whose request is over, giving back those nobody
   * answered. The thread that asked says how it ended, once it is read.
   */
  const settleHeld = () => {
    for (const [key, held] of heldAnswers) {
      const asker =
        [detail, child?.detail].find((thread) => thread?.id === held.threadId) ??
        away.detail(held.threadId ?? "");
      if (!asker || question.key === key) continue;
      const waiting = derivePendingUserInputs(asker.activities).filter(
        (pending) => pending.requestId === held.requestId,
      );
      if (waiting.some((pending) => requestKey(pending) === key)) continue;
      const ended = asker.activities
        .filter((entry) => entry.kind === "user-input.resolved")
        .map((entry) => entry.payload as EndedQuestion)
        .filter((end) => end.requestId === held.requestId);
      const sending = answering.get(key);
      // A send still out may yet deliver it; its failure settles again.
      if (waiting.length + ended.length === 0 || sending === "sending") continue;
      heldAnswers.delete(key);
      answering.delete(key);
      // One asked since under its id says nothing of how this one ended.
      const status = ended.findLast(
        ({ requestId, askedAt }) =>
          !askedAt || requestKey({ requestId, createdAt: askedAt }) === key,
      )?.requestStatus;
      if (sending !== "sent" && status && status !== "resolved") giveBack(asker.id, held);
    }
    followAway();
  };

  /** Reads the threads not shown whose row no longer waits on a question half answered here. */
  const followAway = () => {
    const ids = new Set<string>();
    for (const [key, { threadId, typed, selections, comments, files }] of heldAnswers) {
      if (!threadId || threadId === detail?.id || threadId === child?.threadId) continue;
      if (![typed, selections, comments, files].some(hasAny)) continue;
      const row = shellThread(threadId);
      if (away.has(threadId) || (row && !row.pendingQuestions?.includes(key))) ids.add(threadId);
    }
    away.follow(ids);
  };

  /**
   * The question's answer, or null while it has none: typed text, else the
   * picks, and for the open single-choice question the highlighted option.
   * One with files needs neither: it is then empty.
   */
  const answerOf = (entry: UserInputQuestion): Answer | null => {
    const open = entry.id === activeQuestion()?.questions[question.questionIndex]?.id;
    const typed = question.typed[entry.id];
    const picked = question.selections[entry.id] ?? [];
    // A text edit (Pi's editor dialog) goes back exactly as it stands, even when empty.
    if (entry.initialAnswer !== undefined) {
      const reached = open || picked.length > 0 || typed !== undefined;
      return reached ? (typed ?? entry.initialAnswer) : null;
    }
    const custom = typed?.trim();
    if (custom) return entry.secret ? typed! : custom;
    if (entry.secret && question.reference) {
      const { provider, reference } = question.reference;
      return { provider, reference };
    }
    if (entry.multiSelect) return picked.length > 0 || hasFiles(entry) ? [...picked] : null;
    const option = open ? entry.options[highlight()]?.label : picked[0];
    return option ?? (hasFiles(entry) ? "" : null);
  };

  /** The question a comment made now belongs to: the one open in the composer. */
  const commentedQuestion = () =>
    question.deferred ? undefined : activeQuestion()?.questions[question.questionIndex];

  // Its options, or a secret exactly as typed, are all some take: a comment or a file then
  // goes to the thread's own draft.
  const takesMore = (entry: UserInputQuestion) =>
    entry.allowCustomAnswer !== false && !entry.secret;

  const addAnswerContext = (record: KnownComposerContextRecord): boolean => {
    const current = commentedQuestion();
    if (!current || record.kind !== "review-comment" || !takesMore(current)) return false;
    const held = question.comments[current.id] ?? [];
    setQuestion({ comments: { ...question.comments, [current.id]: [...held, record] } });
    return true;
  };

  const removeAnswerContext = (): boolean => {
    const current = commentedQuestion();
    const held = current ? (question.comments[current.id] ?? []) : [];
    if (!current || held.length === 0) return false;
    setQuestion({ comments: { ...question.comments, [current.id]: held.slice(0, -1) } });
    return true;
  };

  const hasFiles = (entry: UserInputQuestion) => (question.files[entry.id]?.length ?? 0) > 0;
  const openFiles = () => question.files[commentedQuestion()?.id ?? ""] ?? [];

  const setAnswerFiles = (files: ReadonlyArray<DraftFile>) =>
    setQuestion({ files: { ...question.files, [commentedQuestion()!.id]: files } });

  /** Whether the open question's answer is on its way with the files it had: they stay as they are. */
  const answerIsSent = (): boolean => {
    if (!answering.has(question.key ?? "")) return false;
    store.setStatus("The answer is being sent. Its files stay as they are.", "info");
    return true;
  };

  const openAnswer = (): AnswerOwner | null => {
    const current = commentedQuestion();
    const { threadId, key } = question;
    if (!current || !takesMore(current) || !threadId || !key) return null;
    return { threadId, requestKey: key, questionId: current.id };
  };

  const isOpenAnswer = (to: AnswerOwner): boolean => {
    const now = openAnswer();
    return (
      now?.requestKey === to.requestKey &&
      now.questionId === to.questionId &&
      now.threadId === to.threadId
    );
  };

  /** The open question's answer reads `text` from here on. */
  const setAnswerText = (text: string) => {
    const current = activeQuestion()?.questions[question.questionIndex];
    const typed = current ? { ...question.typed, [current.id]: text } : question.typed;
    let selections = question.selections;
    // Typing an answer of one's own lets go of the picks, as on the desktop.
    if (current && current.initialAnswer === undefined && text.trim()) {
      const { [current.id]: _, ...others } = selections;
      selections = others;
    }
    // A typed value takes a reference's place, and is no longer the one that was refused.
    const reference = text.trim() ? null : question.reference;
    question = { ...question, customAnswer: text, typed, selections, reference, problem: null };
    publishUserInput();
  };

  /** The open answer for a picker that outlives the key that opened it. */
  const answerField = (to: AnswerOwner): AnswerField => ({
    text: () => (isOpenAnswer(to) ? question.customAnswer : null),
    set: (text) => {
      if (isOpenAnswer(to)) setAnswerText(text);
    },
  });

  const attachToAnswer = (file: DraftFile, to: AnswerOwner): boolean => {
    if (!isOpenAnswer(to)) return false;
    if (answerIsSent()) return true;
    const held = openFiles();
    // The limit is the message's, which carries the files of every question.
    const count = Object.values(question.files).reduce((sum, files) => sum + files.length, 0);
    if (held.some(({ path }) => path === file.path)) {
      store.setStatus(`${file.name} is already attached.`, "info");
    } else if (count >= PROVIDER_SEND_TURN_MAX_ATTACHMENTS) {
      store.setStatus(
        `An answer can have up to ${PROVIDER_SEND_TURN_MAX_ATTACHMENTS} files.`,
        "warning",
      );
    } else setAnswerFiles([...held, file]);
    return true;
  };

  /** Without an id, the last. */
  const removeAnswerFile = (id: unknown): boolean => {
    const held = openFiles();
    const gone = id === undefined ? held.at(-1) : held.find((file) => file.id === id);
    if (gone && !answerIsSent()) setAnswerFiles(held.filter((file) => file !== gone));
    return gone !== undefined;
  };

  /** Each answer followed by its comments' links, and the records the links name. */
  const withComments = (answers: Record<string, Answer>) => {
    const records: ReviewComment[] = [];
    const linked = { ...answers };
    for (const [id, comments] of Object.entries(question.comments)) {
      if (comments.length === 0) continue;
      records.push(...comments);
      const links = comments.map((record) => formatComposerContextReference(record)).join(" ");
      const answer = linked[id];
      if (Array.isArray(answer)) linked[id] = [...answer, links];
      // A reference takes no comments (`takesMore`).
      else if (typeof answer !== "object") linked[id] = [answer, links].filter(Boolean).join(" ");
    }
    return {
      answers: linked,
      context: records.length > 0 ? { version: 1 as const, records } : undefined,
    };
  };

  const moveOption = (delta: number) => {
    const current = activeQuestion()?.questions[question.questionIndex];
    const count = current?.options.length ?? 0;
    if (count === 0) return;
    const highlighted = highlight();
    const from = highlighted < 0 && delta < 0 ? 0 : highlighted;
    setQuestion({ optionIndex: (from + delta + count) % count });
  };

  const toggleOption = () => {
    const current = activeQuestion()?.questions[question.questionIndex];
    const option = current?.options[highlight()];
    if (!current || !option) return;
    const selected = question.selections[current.id] ?? [];
    const next = current.multiSelect
      ? selected.includes(option.label)
        ? selected.filter((label) => label !== option.label)
        : [...selected, option.label]
      : [option.label];
    setQuestion({ selections: { ...question.selections, [current.id]: next } });
  };

  const submitAnswer = () => {
    const pending = activeQuestion();
    const current = pending?.questions[question.questionIndex];
    if (!detail || !pending || !current) return;
    const answer = answerOf(current);
    if (answer === null) {
      store.setStatus(
        current.allowCustomAnswer === false
          ? "Pick an option first."
          : "Pick an option or type an answer first.",
        "info",
      );
      return;
    }
    // Only picks are stored; typed text stays in `typed`, so erasing it leaves nothing.
    // A text edit is marked as sent on.
    const picks =
      current.initialAnswer !== undefined
        ? [""]
        : !current.multiSelect &&
            typeof answer === "string" &&
            answer !== "" &&
            !question.typed[current.id]?.trim()
          ? [answer]
          : null;
    const selections = picks
      ? { ...question.selections, [current.id]: picks }
      : question.selections;
    if (question.questionIndex < pending.questions.length - 1) {
      setQuestion({
        selections,
        ...shownQuestion(pending, question.questionIndex + 1, question.typed),
      });
      return;
    }
    // One was passed over (Tab): nothing is sent until it has an answer.
    question = { ...question, selections };
    const skipped = pending.questions.findIndex((entry) => answerOf(entry) === null);
    if (skipped >= 0) {
      setQuestion({
        selections,
        ...shownQuestion(pending, skipped, question.typed),
      });
      return;
    }
    const key = requestKey(pending);
    if (answering.has(key)) return;
    // The answer stays as written: it is sent when the user asks again, once connected.
    if (options.offline?.()) {
      setQuestion({ selections });
      store.setStatus("Not sent: not connected.", "error");
      return;
    }
    if (heldBack(questionGuard)) return;
    // An answer cannot be taken back, so it never waits for a file that may yet fail.
    const attached: Record<string, ReadonlyArray<ChatFileAttachment>> = {};
    for (const [id, files] of Object.entries(question.files)) {
      if (files.length === 0) continue;
      const uploaded = options.uploads?.()?.attachments(files);
      if (!uploaded) {
        setQuestion({ selections });
        store.setStatus(WAIT_FOR_UPLOADS, "warning");
        return;
      }
      attached[id] = uploaded;
    }
    const requestId = pending.requestId;
    answering.set(key, "sending");
    question = { ...question, problem: null };
    publishUserInput();
    store.setStatus("Sending answer…", "busy");
    const threadId = question.threadId ?? detail.id;
    const { answers, context } = withComments(
      Object.fromEntries(pending.questions.map((entry) => [entry.id, answerOf(entry)!])),
    );
    // Only what the answer carries is passed on.
    const carried: [typeof context?, typeof attached?] =
      Object.keys(attached).length > 0 ? [context, attached] : context ? [context] : [];
    // A model picked just before answering is saved first, so the answer runs on it.
    void (options.ownChangesSettled?.(threadId) ?? Promise.resolve())
      .then(() =>
        client.respondUserInput(threadId as never, requestId as never, answers, ...carried),
      )
      .then(
        () => {
          answering.set(key, "sent");
          // The request may have ended before the MC's reply to the send.
          if (question.key !== key) {
            settleHeld();
            return publishUserInput();
          }
          // Keep the answer until the stream resolves the request; set the
          // panel aside so it cannot be sent twice meanwhile.
          setQuestion({ deferred: true, ...withoutSecrets(question) });
          // A pick refused or failed while the answer waited still shows.
          const { status: said, statusKind: kind } = store.getState();
          if (kind === "warning" || kind === "error") store.setStatus(`Answer sent. ${said}`, kind);
          else store.setStatus("Answer sent.", "success");
        },
        (error) => {
          answering.delete(key);
          const problem = printable(errorText(error));
          const held = heldAnswers.get(key);
          if (question.key === key) setQuestion({ deferred: false, problem });
          else {
            // Its card says so when the user comes back to it.
            if (held) heldAnswers.set(key, { ...held, problem });
            settleHeld();
            publishUserInput();
            if (!waitingQuestions().some((entry) => requestKey(entry) === key)) return;
          }
          store.setStatus(`answer failed: ${problem}`, "error");
        },
      );
  };

  /** What a sent answer still shows: a secret's value is the MC's from here on. */
  const withoutSecrets = ({ asked, typed, customAnswer }: QuestionState) => {
    const kept = Object.fromEntries(
      Object.entries(typed).filter(
        ([id]) => !asked.some((entry) => entry.id === id && entry.secret),
      ),
    );
    return { typed: kept, customAnswer: asked.some(({ secret }) => secret) ? "" : customAnswer };
  };

  const implementPlan = () => {
    const plan = detail ? latestActionableProposedPlan(detail) : null;
    if (!detail || !plan) return;
    store.setStatus("Implementing plan…", "busy");
    client.implementPlan(detail, plan.id).catch((error: unknown) => {
      store.setStatus(`implement failed: ${errorText(error)}`, "error");
    });
  };

  // --- revert picker -------------------------------------------------------

  /** The revert picker as RevertMenu draws it: eight turns at most, the window ending at the selection. */
  const publishRevert = () => {
    if (editing) return publishEdit();
    const list = checkpoints();
    const open = options.mode() === "revert";
    const index = Math.min(revertIndex, Math.max(0, list.length - 1));
    const windowSize = 8;
    const windowStart = Math.min(
      Math.max(0, index - windowSize + 1),
      Math.max(0, list.length - windowSize),
    );
    const confirming = open && revertConfirming ? (list[index] ?? null) : null;
    state.set("revert", {
      open,
      index,
      // Set once a checkpoint is picked: the rollback waits for a second Enter.
      confirming: confirming?.checkpointTurnCount ?? null,
      title: confirming
        ? styled(
            chunk("revert ▸ ", { fg: palette.error }),
            chunk(`roll back to turn ${confirming.checkpointTurnCount}? This cannot be undone.`, {
              fg: palette.text,
            }),
          )
        : styled(
            chunk("revert ▸ ", { fg: palette.error }),
            chunk("pick a checkpoint — discards changes made after it", { fg: palette.dim }),
          ),
      hint: confirming ? "Enter roll back · Esc cancel" : "↑/↓ select · Enter revert · Esc cancel",
      emptyText: "No checkpoints to revert to yet.",
      rows: list.slice(windowStart, windowStart + windowSize).map((checkpoint, offset) => {
        const active = windowStart + offset === index;
        const fileCount = checkpointFileTotals(checkpoint).count;
        return {
          turnCount: checkpoint.checkpointTurnCount,
          active,
          text: styled(
            chunk(active ? "▸ " : "  ", { fg: active ? palette.accent : palette.dim }),
            chunk(
              `turn ${checkpoint.checkpointTurnCount} · ${fileCount} file${fileCount === 1 ? "" : "s"} · ${relativeTime(checkpoint.completedAt)}`,
              { fg: active ? palette.text : palette.dim },
            ),
          ),
        };
      }),
    });
  };

  const editable = () => (detail ? rewindableMessages(detail) : []);

  /** The picker over the user's messages, newest last; Enter asks, then rewinds. */
  const publishEdit = () => {
    const list = editable();
    const open = options.mode() === "revert";
    const index = Math.min(revertIndex, Math.max(0, list.length - 1));
    const windowSize = 8;
    const windowStart = Math.min(
      Math.max(0, index - windowSize + 1),
      Math.max(0, list.length - windowSize),
    );
    const confirming = open && revertConfirming ? (list[index] ?? null) : null;
    state.set("revert", {
      open,
      index,
      confirming: confirming ? index + 1 : null,
      title: confirming
        ? styled(
            chunk("edit ▸ ", { fg: palette.accent }),
            chunk(
              `rewind to before message ${index + 1}${editFiles ? " and revert its files" : ", keeping the files"}?`,
              { fg: palette.text },
            ),
          )
        : styled(
            chunk("edit ▸ ", { fg: palette.accent }),
            chunk("pick a message — its prompt returns to the composer", { fg: palette.dim }),
          ),
      hint: confirming
        ? `Enter rewind · Tab ${editFiles ? "keep" : "revert"} files · Esc cancel`
        : "↑/↓ select · Enter edit · Esc cancel",
      emptyText: "No messages to edit yet.",
      rows: list.slice(windowStart, windowStart + windowSize).map((message, offset) => {
        const active = windowStart + offset === index;
        return {
          turnCount: windowStart + offset + 1,
          active,
          text: styled(
            chunk(active ? "▸ " : "  ", { fg: active ? palette.accent : palette.dim }),
            chunk(
              `${windowStart + offset + 1} · ${clip(withoutFileLinks(message.text).text.replace(/\s+/g, " ").trim(), 60)}`,
              {
                fg: active ? palette.text : palette.dim,
              },
            ),
          ),
        };
      }),
    });
  };

  const openEdit = () => {
    if (!detail) return;
    editing = true;
    editFiles = true;
    revertIndex = Math.max(0, editable().length - 1);
    revertConfirming = false;
    options.setMode("revert");
    publishRevert();
  };

  /** "Edit from here" on one message: the picker at it, asking. */
  const editFrom = (id: string) => {
    const index = editable().findIndex((message) => message.id === id);
    if (index < 0) return;
    openEdit();
    revertIndex = index;
    confirmEdit();
  };

  const confirmEdit = () => {
    const list = editable();
    const message = list[revertIndex];
    const current = detail;
    const rewind = options.rewind?.();
    if (!message || !current || !rewind) return closeRevert();
    const point = rewindPoint(current, message.id, page?.hasMore !== true);
    if (!point) return closeRevert();
    const refuse = (text: string) => {
      closeRevert();
      store.setStatus(text, "error");
    };
    // Asked on both presses: a turn can start, or images arrive, while the question is open.
    // The prompt's images come back too, so a full composer refuses before the question.
    const why =
      whyNoRewind(current, point, rewind.forgetsHistory(current.modelSelection?.instanceId)) ??
      whyNoRoom(point, { pending: rewind.pending(), attachments: rewind.attachments(current.id) });
    if (why) return refuse(why);
    if (!revertConfirming) {
      revertConfirming = true;
      publishRevert();
      return;
    }
    closeRevert();
    const turnCount = point.turnCount ?? 0;
    const restoreFiles = editFiles;
    store.setStatus("Rewinding…", "busy");
    void (async () => {
      try {
        // The images come first: a rollback may drop what the server holds for them.
        const images: Array<{ name: string; mimeType: string; bytes: Uint8Array }> = [];
        for (const attachment of point.attachments) {
          const url = await client.getAttachmentUrl(attachment.id);
          if (!url) throw new Error(`${attachment.name} is not available`);
          // @effect-diagnostics-next-line globalFetch:off
          const response = await globalThis.fetch(url);
          if (!response.ok) throw new Error(`${attachment.name}: ${response.status}`);
          images.push({
            name: attachment.name,
            mimeType: attachment.mimeType,
            bytes: new Uint8Array(await response.arrayBuffer()),
          });
        }
        await client.revertCheckpoint(current.id as never, turnCount, restoreFiles);
        await rewind.restore(current.id, point.text, images);
        store.setStatus(`Rewound to before message ${point.turn}.`, "success");
      } catch (error) {
        store.setStatus(`rewind failed: ${errorText(error)}`, "error");
      }
    })();
  };

  const openRevert = () => {
    if (!detail) return;
    editing = false;
    revertIndex = 0;
    revertConfirming = false;
    options.setMode("revert");
    publishRevert();
  };

  const closeRevert = () => {
    revertConfirming = false;
    editing = false;
    options.setMode("compose");
    publishRevert();
  };

  /** Enter picks a checkpoint, then asks: a rollback cannot be undone. A second Enter does it. */
  const confirmRevert = () => {
    if (editing) return confirmEdit();
    const checkpoint = checkpoints()[revertIndex];
    if (checkpoint && !revertConfirming) {
      revertConfirming = true;
      publishRevert();
      return;
    }
    closeRevert();
    if (!detail || !checkpoint) return;
    const turnCount = checkpoint.checkpointTurnCount;
    store.setStatus(`Reverting to turn ${turnCount}…`, "busy");
    client.revertCheckpoint(detail.id as never, turnCount).then(
      () => store.setStatus(`Reverted to turn ${turnCount}.`, "success"),
      (error) => store.setStatus(`revert failed: ${errorText(error)}`, "error"),
    );
  };

  // --- diff viewer -------------------------------------------------------

  /** The workspace the shown call's files are in; null once the thread works in another. */
  const callRoot = (): string | null => {
    const then = diff.review?.call?.workspace;
    const now = workspace();
    return then && then.projectId === now.projectId && then.root === now.root ? now.root : null;
  };

  /** What the shown call's own state says of its diff. */
  const callNote = (): string => {
    const call = diff.review?.call;
    return UNAPPLIED[String(call && callItem(call.id)?.status)] ?? "";
  };

  /** What the open viewer took from the thread for the call it shows, to know when that changed. */
  let shownCall: string | null = null;
  /** Whether the open diff's header names the key to choose a commit. */
  let shownCommits: boolean | undefined;
  const callFacts = () => (diff.review?.call ? `${callRoot()}\n${callNote()}` : null);

  /**
   * Where a file the diff names is in the thread's workspace, for a diff whose names open files
   * (an agent may name them by absolute path); null for one outside it, or one it deleted. The MC
   * reads a path that starts with `~` from the home folder.
   */
  const openPath = (file: { path: string; change: DiffChange | null }): string | null => {
    const root = callRoot();
    if (!root || file.change === "deleted") return null;
    const path = workspaceRelative(file.path, root);
    const outside = /^(?:[A-Za-z]:)?[\\/]|^~(?:[\\/]|$)|(?:^|[\\/])\.\.(?:[\\/]|$)/;
    return outside.test(path) ? null : path;
  };

  const publishDiff = () => {
    const list = checkpoints();
    const checkpoint = diff.index > 0 ? list[Math.min(diff.index - 1, list.length - 1)] : null;
    const scopeLabel = diff.review
      ? diff.review.label
      : diff.index === 0
        ? "all changes"
        : `turn ${checkpoint?.checkpointTurnCount ?? "?"}`;
    const shown = diff.status === "ready";
    const cut = shown && isCutDiff(diff.text);
    const allFiles = shown ? sections.of(diff.text) : [];
    const focused = diff.focusPath ? allFiles.filter((file) => file.path === diff.focusPath) : [];
    const files = focused.length > 0 ? focused : allFiles;
    const listed = new Set(allFiles.map((file) => file.path));
    // The files past the cut: what happened to them is known before their lines are.
    const unshown = cut ? (diff.preview?.files ?? []).filter((file) => !listed.has(file.path)) : [];
    const omitted = shown && diff.preview?.truncated === true && diff.preview.files === null;
    shownCall = callFacts();
    shownCommits = options.commitDiffs?.();
    const notice = [
      shown ? callNote() : "",
      shown ? (diff.preview?.notice ?? "") : "",
      cut ? "Too large to show whole: the last changes have no lines." : "",
      shown ? (diff.place?.notice ?? "") : "",
      omitted ? "Some untracked files are left out (too large, or too many)." : "",
    ]
      .filter(Boolean)
      .join(" ");
    // The MC's own counts hold where the patch lacks some of a file's lines.
    const counted = new Map((diff.preview?.files ?? []).map((file) => [file.path, file]));
    const lineCounts = (file: {
      path: string;
      additions: number;
      deletions: number;
      repeated?: boolean;
    }) => {
      const { additions, deletions } = (file.repeated ? null : counted.get(file.path)) ?? file;
      return additions + deletions > 0 ? `+${additions} -${deletions}` : "";
    };
    const count = files.length + unshown.length;
    const current = files.some((file) => file.key === diffFile) ? diffFile : files[0]?.key;
    // None while the link's section is not shown: the viewer then stops looking for it.
    const sought = files.find((file) => file.key === diff.place?.key)?.key ?? "";
    const status: DiffStatus =
      diff.status === "ready" && count === 0 && notice === "" ? "empty" : diff.status;
    state.set("diff", {
      open: diff.open,
      scopeLabel,
      status,
      view: diff.view,
      focusPath: focused.length > 0 ? diff.focusPath : null,
      title: `diff · ${scopeLabel}`,
      header: `  ${count} file${count === 1 ? "" : "s"} · ${diff.view} · ↑/↓ view · s ${
        diff.view === "unified" ? "split" : "stacked"
      } · Tab file · Enter fold${
        files.some((file) => file.key === current && openPath(file) !== null) ? " · o open" : ""
      }${options.commitDiffs?.() ? " · h commits" : ""} · PgUp/PgDn scroll · Esc close`,
      message:
        status === "loading"
          ? "loading…"
          : status === "error"
            ? `failed to load diff${diff.text ? `: ${diff.text}` : ""}`
            : status === "empty"
              ? diff.review
                ? (diff.review.empty ?? "no changes")
                : "no changes in this turn"
              : "",
      notice,
      unshown: unshown.slice(0, UNSHOWN_FILES_CAP).map((file) => ({
        path: file.path,
        label: fileLabel(CHANGE_TYPES[file.changeType ?? ""], lineCounts(file)),
      })),
      unshownMore:
        unshown.length > UNSHOWN_FILES_CAP ? `+${unshown.length - UNSHOWN_FILES_CAP} more` : "",
      reveal: { key: sought, count: diffReveals },
      files: files.map((file) => ({
        key: file.key,
        path: file.path,
        filetype: file.filetype ?? "",
        label: fileLabel(file.change, file.filetype, lineCounts(file)),
        body: file.body,
        folded: foldedFiles.has(file.key),
        current: file.key === current,
        openPath: openPath(file),
        markSide: file.key === diff.place?.key ? (diff.place.line?.side ?? "") : "",
        markLine: file.key === diff.place?.key ? (diff.place.line?.number ?? 0) : 0,
      })),
    });
  };

  const shownDiffFiles = () =>
    (
      state.get("diff") as {
        files: { key: string; path: string; current: boolean; openPath: string | null }[];
      }
    ).files;

  const moveDiffFile = (delta: number) => {
    const files = shownDiffFiles();
    if (files.length === 0) return;
    const at = files.findIndex((file) => file.current);
    diffFile = files[(at + delta + files.length) % files.length]!.key;
    publishDiff();
  };

  /** Fold a file's changes away, or show them again. */
  const toggleDiffFile = (key?: string) => {
    const file = shownDiffFiles().find((each) =>
      key === undefined ? each.current : each.key === key,
    );
    if (!file) return;
    const folded = new Map(foldedFiles);
    if (!folded.delete(file.key)) folded.set(file.key, file.path);
    foldedFiles = folded;
    diffFile = file.key;
    publishDiff();
  };

  /**
   * Fetch the open scope's diff. `keep` leaves what is shown in place until
   * the new text arrives (a refresh), so the viewer keeps its scroll position.
   */
  const loadDiff = (keep = false) => {
    if (!detail || !diff.open) return;
    const list = checkpoints();
    const latestTurnCount = list.reduce((max, c) => Math.max(max, c.checkpointTurnCount), 0);
    const checkpoint = diff.index > 0 ? list[Math.min(diff.index - 1, list.length - 1)] : null;
    const request = diff.review
      ? diff.review.load()
      : diff.index === 0
        ? client.getFullThreadDiff(detail.id as never, latestTurnCount)
        : checkpoint
          ? client.getTurnDiff(detail.id as never, checkpoint.checkpointTurnCount)
          : null;
    if (!(keep && request && diff.status === "ready")) {
      diff = { ...diff, status: request ? "loading" : "empty", text: "" };
      publishDiff();
    }
    if (!request) return;
    const id = ++diffRequest;
    request.then(
      (answer) => {
        if (id !== diffRequest || !diff.open) return;
        const { diff: text, ...preview } =
          typeof answer === "string" ? { diff: answer, truncated: false, files: null } : answer;
        const empty = text.trim().length === 0 && !preview.truncated;
        diff = { ...diff, text, preview, status: empty ? "empty" : "ready" };
        if (diff.status === "ready") findPlace();
        publishDiff();
      },
      (error) => {
        if (id !== diffRequest || !diff.open) return;
        diff = { ...diff, status: "error", text: errorText(error) };
        publishDiff();
      },
    );
  };

  /** Goes to what the review was opened for, once: the user may have moved on before a refresh. */
  const findPlace = () => {
    const focus = diff.review?.focus;
    if (!focus || diff.place) return;
    const whole = diff.preview?.truncated !== true && !isCutDiff(diff.text);
    const place = placeInDiff(sections.of(diff.text), focus, whole);
    diff = { ...diff, place };
    if (place.key === null) return;
    foldedFiles = new Map([...foldedFiles].filter(([key]) => key !== place.key));
    diffFile = place.key;
    diffReveals += 1;
  };

  const openDiff = (turnCount: number | null, path: string | null) => {
    if (!detail) return;
    const index =
      turnCount === null
        ? -1
        : checkpoints().findIndex((checkpoint) => checkpoint.checkpointTurnCount === turnCount);
    const wasOpen = diff.open;
    // A file asked for by name is asked for to be read.
    if (path !== null) {
      foldedFiles = new Map([...foldedFiles].filter(([, folded]) => folded !== path));
    }
    diff = {
      ...diff,
      open: true,
      index: index >= 0 ? index + 1 : 0,
      focusPath: path,
      review: null,
      place: null,
    };
    if (!wasOpen) options.paneReplacedChanged?.();
    options.setMode("diff");
    loadDiff();
  };

  /** Open the viewer on a diff from elsewhere (a compare against a base ref). */
  const showReview = (review: DiffReview) => {
    if (!detail) return;
    const wasOpen = diff.open;
    diff = { ...diff, open: true, index: 0, focusPath: null, review, place: null };
    if (!wasOpen) options.paneReplacedChanged?.();
    options.setMode("diff");
    loadDiff();
  };

  /** Open the viewer on what one tool call changed, which the MC gives only when asked. */
  const openCallDiff = (id: string) => {
    const item = callItem(id);
    if (!detail || item?.type !== "file_change") return;
    const threadId = detail.id;
    const changes = Array.isArray(item.changes) ? item.changes.length : 1;
    const name = workspaceRelative(String(item.fileName), workspaceRoot());
    showReview({
      label: `one tool call · ${changes > 1 ? `${changes} files` : name}`,
      empty: "no patch available for this selection",
      call: { id, workspace: workspace() },
      load: async () => ({
        diff: item.hasDiff ? await client.getFileChangeDiff(threadId as never, id) : "",
        truncated: false,
        files: null,
      }),
    });
  };

  const moveDiff = (delta: number) => {
    const count = checkpoints().length + 1;
    diff = {
      ...diff,
      index: (diff.index + delta + count) % count,
      focusPath: null,
      review: null,
      place: null,
    };
    loadDiff();
  };

  const hideDiff = () => {
    diffRequest += 1;
    const wasOpen = diff.open;
    diff = { ...CLOSED_DIFF, view: diff.view };
    sections.forget();
    if (wasOpen) options.paneReplacedChanged?.();
  };

  const closeDiff = () => {
    hideDiff();
    options.setMode("compose");
    publishDiff();
  };

  /** The viewer gives its pane to a page or another thread, and is back with this one. */
  const leaveDiff = (threadId: string | undefined, turns = checkpoints(), folded = foldedFiles) => {
    if (!diff.open) return;
    const { text: _text, preview: _preview, ...left } = diff;
    const turn = turns[diff.index - 1]?.checkpointTurnCount ?? null;
    hideDiff();
    if (options.mode() === "diff") options.setMode("compose");
    // Kept last: the mode's change would bring it straight back.
    if (threadId) leftDiffs.set(threadId, { diff: { ...left, text: "" }, turn, folded });
    publishDiff();
  };

  /** Shows again what the viewer showed when the open thread was left; false when it was closed. */
  const resumeDiff = (): boolean => {
    const left = detail && !diff.open ? leftDiffs.get(detail.id) : undefined;
    if (!detail || !left) return false;
    leftDiffs.delete(detail.id);
    // Turns that ran since moved the places of those before them.
    const at = checkpoints().findIndex((entry) => entry.checkpointTurnCount === left.turn);
    diff = { ...left.diff, index: left.turn === null ? 0 : at + 1 };
    foldedFiles = left.folded;
    options.paneReplacedChanged?.();
    const mode = options.mode();
    if (mode === "compose" || mode === "userInput") options.setMode("diff");
    loadDiff();
    return true;
  };

  // --- notifications -------------------------------------------------------

  const publishNotifications = () => {
    const { shell } = store.getState();
    state.set("notifications", {
      items: [
        ...(options.otherAlerts?.() ?? []),
        ...alerts
          .filter(({ threadId }) => mayShow(shell, threadId))
          .map(({ threadId: _threadId, ...notification }) => notification),
      ],
    });
  };

  const dismissAlert = (id: unknown) => {
    const next = alerts.filter((alert) => alert.id !== id);
    if (next.length === alerts.length) return;
    alerts = next;
    publishNotifications();
  };

  // --- sync ------------------------------------------------------------------

  /** Reads the subagent that waits for the user's answer, for what it asks. */
  const followChild = () => {
    const request = childRequest();
    const asking = request && request.kind !== "approval" ? request.threadId : null;
    // The open thread can change without a moment of none: one in the client's cache opens at once.
    if (child && (child.parent !== detail?.id || (asking !== null && asking !== child.threadId))) {
      child.stop();
      child = null;
    }
    if (detail && asking !== null && child === null) {
      const next = {
        threadId: asking,
        parent: detail.id,
        detail: client.peekThread(asking as never),
        stop: () => {},
      };
      child = next;
      next.stop = client.subscribeThread(
        asking as never,
        (thread) => {
          next.detail = thread;
          if (child === next) syncChild();
        },
        { beside: true },
      );
    }
    childQuestions =
      asking !== null && child?.detail ? derivePendingUserInputs(child.detail.activities) : [];
  };

  /** Takes up the question that waits now, and what the user already wrote for it. */
  const syncQuestion = (shown = activeQuestion()) => {
    const requestId = shown?.requestId ?? null;
    const key = keyOf(shown);
    const fromChild = requestId !== null && questions.length === 0;
    if (key !== question.key || fromChild !== question.fromChild) {
      holdAnswer();
      const held = (key ? heldAnswers.get(key) : undefined) ?? NO_QUESTION;
      if (key) heldAnswers.delete(key);
      question = {
        ...NO_QUESTION,
        requestId,
        key,
        fromChild,
        // The prompt stays the open thread's until the user takes the subagent's question.
        deferred: requestId !== null && (fromChild || answering.has(key!)),
        selections: held.selections,
        typed: held.typed,
        comments: held.comments,
        files: held.files,
        threadId: requestId === null ? null : ((fromChild ? child?.threadId : detail?.id) ?? null),
        asked: shown?.questions ?? [],
        reference: held.reference,
        problem: held.problem,
        ...shownQuestion(shown, held.questionIndex, held.typed),
      };
    }
    // The keys answer none that is set aside.
    questionGuard.shows(question.deferred ? null : key);
    settleHeld();
  };

  /** The user goes to another request that waits; what was written for this one stays with it. */
  const showCard = (to: PendingUserInput) => {
    syncQuestion(to);
    questionGuard.chose(question.key);
    setQuestion({ deferred: answering.has(question.key!) });
  };

  /** The subagent's question came, changed or went while the open thread stayed as it is. */
  const syncChild = () => {
    followChild();
    syncQuestion();
    publishInteraction();
    reconcileMode();
  };

  const sync = (next: StoreState, prev: StoreState | null) => {
    const selectedThreadId = next.selection?.kind === "thread" ? next.selection.id : null;
    const selectedProject =
      next.selection?.kind === "project"
        ? (next.shell?.projects.find((project) => project.id === next.selection?.id)?.title ?? null)
        : null;
    if (next.shell && prev?.shell !== next.shell) {
      alerts = nextThreadAlerts(
        alerts,
        threadTransitions(prev?.shell?.threads ?? null, next.shell.threads, announcedTurns).filter(
          (transition) => !muted.has(transition.thread.id),
        ),
        selectedThreadId,
        () => `thread-alert:${++alertSeq}`,
      );
    }
    if (selectedThreadId !== viewedThreadId) {
      viewedThreadId = selectedThreadId;
      alerts = alerts.filter((alert) => alert.threadId !== selectedThreadId);
    }
    if (!prev || prev.shell !== next.shell || prev.selection !== next.selection) {
      publishNotifications();
    }

    if (selectedProject !== projectHint) {
      projectHint = selectedProject;
      if (!next.detail) publishTimeline();
    }

    automations.follow(
      next,
      next.detail?.messages.some((message) => sentByOther(message)?.kind === "automation") ?? false,
    );

    if (prev && prev.detail === next.detail && prev.threadPage === next.threadPage) {
      if (prev.shell !== next.shell) followAway();
      if (diff.open && callFacts() !== shownCall) publishDiff();
      // The error and Waiting come from the shell row, which changes without the thread.
      const facts = rowFacts();
      if (facts !== shownRow) {
        publishTimeline();
        syncChild();
      }
      return;
    }
    const threadChanged = (detail?.id ?? null) !== (next.detail?.id ?? null);
    const left = { id: detail?.id, turns: checkpoints(), folded: foldedFiles };
    detail = next.detail;
    page = next.threadPage;
    // While the connection itself is lost, that is what the user is told.
    const { startingAs } = (detail ?? {}) as TuiThreadExtras;
    setupBase.follow(startingAs === "preparing" ? detail!.id : null);
    catchUp.follow(detail?.id ?? null, page?.catchingUp === true && options.offline?.() !== true);
    if (threadChanged) {
      view = EMPTY_TIMELINE_VIEW;
      marked = null;
      found = null;
      pendingOlder = null;
      approvalGuard.chose(null);
      questionGuard.chose(null);
      // Before leaving: that may already bring back this thread's own diff, with its folds.
      foldedFiles = new Map();
      leaveDiff(left.id, left.turns, left.folded);
      if (options.mode() === "revert") closeRevert();
      closeImage();
      attachments.forgetFailures();
    }
    const selected = threadChanged ? null : keyOf(activeApproval());
    const asked = new Set(approvals.map(requestKey));
    approvals = detail ? derivePendingApprovals(detail.activities) : [];
    // The one selected stays so while others come and go around it.
    const stays = approvals.findIndex((approval) => requestKey(approval) === selected);
    approvalIndex =
      stays >= 0
        ? stays
        : Math.min(threadChanged ? 0 : approvalIndex, Math.max(0, approvals.length - 1));
    approvalGuard.shows(keyOf(activeApproval()));
    // A settled request's id is free again: Claude reuses them. One that can no longer
    // be answered has nothing on its way either.
    const still = new Map(
      approvals
        .filter((approval) => threadChanged || asked.has(requestKey(approval)))
        .map((approval) => [approval.requestId, approval]),
    );
    for (const requestId of failedApprovals.keys()) {
      if (threadChanged || !still.has(requestId)) failedApprovals.delete(requestId);
    }
    for (const [requestId, threadId] of answeringApprovals) {
      if (threadId === detail?.id && still.get(requestId)?.notResumable !== false)
        answeringApprovals.delete(requestId);
    }
    questions = detail ? derivePendingUserInputs(detail.activities) : [];
    followChild();
    syncQuestion();
    if (threadChanged) {
      dropCommandOutputs();
    }
    for (const id of view.openCommands) syncCommand(id);
    publishTimeline();
    syncDetails();
    settleOlderPage();
    settleStart();
    settleFollowing();
    publishInteraction();
    if (options.mode() === "revert") publishRevert();
    if (diff.open && callFacts() !== shownCall) publishDiff();
    if (threadChanged && ["compose", "userInput", "list", "filter"].includes(options.mode())) {
      resumeDiff();
    }
    reconcileMode();
  };

  const dispatch = (action: string, payload: unknown): boolean => {
    holdRow(action, payload);
    switch (action) {
      // Chords the prompt shares (^A, ^R, ↑/↓, ^U, ^Y, Space) decline when
      // there is nothing to act on, so the key reaches the focused field.
      case "approval.approve":
        if (!selectApproval(payload)) return false;
        answerApproval("accept");
        return true;
      // Timeline.qml: which waiting calls' rows are whole in view.
      case "approval.rows":
        rowsInView = (payload as { inView: Record<string, boolean> }).inView;
        publishApprovals();
        return true;
      // Conversation.qml: the rows its pane has under the thread's header.
      case "approval.room":
        panelRoom = (payload as { rows: number }).rows;
        publishApprovals();
        return true;
      // PgUp / PgDn read a command the panel has to cut.
      case "approval.page": {
        const pages = approvalPanel?.pages ?? 1;
        if (pages < 2 || options.conversationShown?.() === false) return false;
        const by = Number(field(payload, "by") ?? 1);
        commandPage = {
          ...commandPage,
          at: Math.min(pages - 1, Math.max(0, commandPage.at + by)),
        };
        publishApprovals();
        return true;
      }
      case "approval.decline":
        if (!selectApproval(payload)) return false;
        answerApproval("decline");
        return true;
      // Declines with the prompt's text as the reason the agent is told.
      case "approval.reply": {
        if (approvals.length === 0) return false;
        const reply = (options.promptText?.() ?? "").trim();
        if (reply === "") {
          store.setStatus("Type what to tell the agent first.", "error");
          return true;
        }
        answerApproval("decline", reply);
        return true;
      }
      // Offered only when the provider (or the default set) has the choice.
      case "approval.approveSession":
      case "approval.cancel": {
        const wanted: ReadonlyArray<string> =
          action === "approval.cancel" ? ["cancel"] : ["acceptForSession", "acceptAlways"];
        const option = activeApproval()?.options.find((entry) => wanted.includes(entry.decision));
        if (!option) return false;
        answerApproval(option.decision);
        return true;
      }
      case "approval.next":
      case "approval.previous": {
        if (approvals.length < 2) return false;
        const delta = action === "approval.next" ? 1 : -1;
        approvalIndex = (approvalIndex + delta + approvals.length) % approvals.length;
        approvalGuard.chose(requestKey(activeApproval()!));
        publishTimeline();
        publishApprovals();
        return true;
      }
      case "userInput.move": {
        const delta = Number(field(payload, "delta") ?? 1);
        moveOption(delta < 0 ? -1 : 1);
        return true;
      }
      case "userInput.skip": {
        // Tab / Shift+Tab: to the next or previous question, answered or not.
        const total = activeQuestion()?.questions.length ?? 0;
        const delta = Number(field(payload, "delta") ?? 1);
        const step = delta < 0 ? -1 : 1;
        const to = question.questionIndex + step;
        if (to < 0 || to >= total) {
          // Past a request's own questions is the next request, one already answered left out.
          const waiting = waitingQuestions().filter(
            (entry) => requestKey(entry) === question.key || !answering.has(requestKey(entry)),
          );
          const at = waiting.findIndex((entry) => requestKey(entry) === question.key);
          const next = waiting[(at + step + waiting.length) % waiting.length];
          if (next && waiting.length > 1) showCard(next);
          return true;
        }
        setQuestion(shownQuestion(activeQuestion(), to, question.typed));
        return true;
      }
      case "userInput.card.show": {
        const key = field(payload, "key");
        const to = waitingQuestions().find((entry) => requestKey(entry) === key);
        if (!to || answering.has(requestKey(to))) return false;
        if (key !== question.key || question.deferred) showCard(to);
        return true;
      }
      case "userInput.reference.set": {
        const { key, provider, reference, label } = payload as CardReference & { key: string };
        // The picker was opened for one card: another that took its place is not answered.
        if (question.key !== key || !activeQuestion()) {
          store.setStatus("That card is closed, so the reference was not sent.", "warning");
          return true;
        }
        if (answering.has(key)) return true;
        const next = reference === "" ? null : { provider, reference, label };
        const id = activeQuestion()!.questions[question.questionIndex]!.id;
        setQuestion({
          reference: next,
          problem: null,
          deferred: false,
          ...(next ? { customAnswer: "", typed: { ...question.typed, [id]: "" } } : {}),
        });
        if (next) submitAnswer();
        return true;
      }
      case "userInput.toggle": {
        const current = activeQuestion()?.questions[question.questionIndex];
        // Once something is typed, Space is the answer field's own.
        if (!current?.multiSelect || question.typed[current.id]?.trim()) return false;
        toggleOption();
        return true;
      }
      case "userInput.answer.set": {
        const text = field(payload, "text");
        const current = activeQuestion()?.questions[question.questionIndex];
        if (current?.allowCustomAnswer === false) return false;
        const before = question.customAnswer;
        setAnswerText(typeof text === "string" ? text : "");
        const owner = openAnswer();
        if (owner) options.onAnswerTyped?.(before, answerField(owner));
        return true;
      }
      case "userInput.skill.remove": {
        const name = field(payload, "name");
        const owner = openAnswer();
        const named = skillsIn(question.customAnswer, offersSkill);
        // A palette run has no name: it drops the last chip.
        const gone = typeof name === "string" ? name : named.at(-1);
        if (!owner || gone === undefined) return false;
        answerField(owner).set(withoutSkill(question.customAnswer, gone));
        return true;
      }
      // The palette's "Remove last context chip", while the question holds one.
      case "composer.context.remove":
        return removeAnswerContext();
      case "composer.attachment.remove":
        return removeAnswerFile(field(payload, "id"));
      case "composer.attachment.retry": {
        const id = field(payload, "id");
        const again = openFiles().filter((file) => id === undefined || file.id === id);
        for (const file of again) options.uploads?.()?.retry(file.id);
        return again.length > 0;
      }
      case "userInput.submit":
        submitAnswer();
        return true;
      case "userInput.defer":
        if (activeQuestion()) setQuestion({ deferred: true });
        return true;
      case "userInput.reopen": {
        // The one set aside, or once that is answered, the next that waits.
        const to = [activeQuestion(), ...waitingQuestions()].find(
          (entry) => entry && !answering.has(requestKey(entry)),
        );
        if (!to || !question.deferred) return false;
        showCard(to);
        return true;
      }
      case "plan.implement":
        if (!detail || !latestActionableProposedPlan(detail)) return false;
        implementPlan();
        return true;
      // The working row's time moved on (WorkingIndicator's timer).
      case "timeline.stamp": {
        const full = field(payload, "full");
        if (typeof full === "string") store.setStatus(full, "info");
        return true;
      }
      case "timeline.tick":
        publishTimeline();
        return true;
      case "citation.follow": {
        const citation = field(payload, "citation") as AssistantCitation | undefined;
        if (citation) followCitation(citation);
        return true;
      }
      case "citation.cancel":
        following = null;
        return true;
      case "timeline.showOlder":
        showOlder();
        return true;
      case "timeline.showNewer":
        showNewer();
        return true;
      case "timeline.showEnd":
        showEnd();
        return true;
      case "timeline.showStart":
        showStart();
        return true;
      case "timeline.scroll": {
        const to = field(payload, "to");
        requestScroll(
          to === "top" || to === "bottom" ? to : null,
          Number(field(payload, "by") ?? 0),
          Number(field(payload, "page") ?? 0),
        );
        return true;
      }
      case "timeline.workGroup.toggle":
        setView({ expandedGroups: toggled(view.expandedGroups, String(field(payload, "id"))) });
        syncDetails();
        return true;
      case "timeline.launch.show":
        showLaunch(String(field(payload, "taskId")));
        return true;
      case "command.toggle":
        toggleCommand(String(field(payload, "id")));
        return true;
      case "reasoning.toggle":
        toggleThought(String(field(payload, "id")));
        return true;
      case "timeline.fold.toggle":
        toggleFold(String(field(payload, "id")));
        return true;
      case "timeline.turn.load":
        loadRestOfTurn();
        return true;
      case "timeline.error.dismiss":
      case "timeline.error.show": {
        const error = threadError();
        if (!detail || !error) return true;
        if (action === "timeline.error.dismiss") dismissedErrors.set(detail.id, error.key);
        else dismissedErrors.delete(detail.id);
        publishTimeline();
        return true;
      }
      case "timeline.limit.resume": {
        // The choice the line showed, for the run and reset it showed: never toggled again
        // here, so a change another device made since cannot turn it into its opposite.
        const threadId = field(payload, "threadId");
        const runId = field(payload, "runId");
        const resetAt = field(payload, "resetAt");
        const autoResume = field(payload, "autoResume");
        if (
          typeof threadId !== "string" ||
          typeof runId !== "string" ||
          typeof resetAt !== "string" ||
          typeof autoResume !== "boolean"
        )
          return true;
        const row = shellThread(threadId);
        if (row?.latestTurn?.turnId !== runId || row.usageLimitResetAt !== resetAt) {
          store.setStatus("Not set: the thread has moved past that usage limit.", "error");
          return true;
        }
        void client.setLimitRecovery(row.id, { runId, resetAt, autoResume }).then(
          () =>
            store.setStatus(
              autoResume ? "Saved: resume at the reset." : "Saved: no resume at the reset.",
              "success",
            ),
          (error) =>
            store.setStatus(
              `Not set: ${error instanceof Error ? error.message : String(error)}`,
              "error",
            ),
        );
        return true;
      }
      case "timeline.error.recover": {
        const recovery = planLimitRecovery(threadError()?.usageLimit?.code);
        if (!recovery) return true;
        // The notice says what was copied, so it is the status line on success.
        if (options.copyToClipboard?.(recovery.copies)) store.setStatus(recovery.notice, "success");
        else store.setStatus("Clipboard not supported by this terminal.", "warning");
        return true;
      }
      case "timeline.notice.show":
        showNotice(String(field(payload, "id")));
        return true;
      case "timeline.message.toggle":
        setView({ expandedMessages: toggled(view.expandedMessages, String(field(payload, "id"))) });
        return true;
      case "timeline.message.show":
        showRow(isMessage(String(field(payload, "id"))), null);
        return true;
      case "timeline.files.toggleDir":
        toggleDir(Number(field(payload, "turnCount")), String(field(payload, "path")));
        return true;
      case "timeline.files.toggleAll":
        toggleAllDirs(Number(field(payload, "turnCount")));
        return true;
      case "timeline.copy": {
        const text = field(payload, "text");
        const key = field(payload, "key");
        if (typeof text !== "string" || typeof key !== "string") return true;
        const images = (field(payload, "images") ?? []) as ReadonlyArray<ChatAttachment>;
        const threadId = store.getState().detail?.id;
        const done =
          images.length > 0 && threadId !== undefined
            ? tellCopied(options.copyImages?.(threadId, images) ?? false, IMAGES_COPIED)
            : copy(text, String(field(payload, "label") ?? "Text"));
        if (done) showCopied(key);
        return true;
      }
      // Wrap on or off for a block (a click on its row, or Alt+W for the focused one); wrap on
      // starts it from its left edge again.
      case "timeline.code.wrap":
      case "timeline.code.wrapFocused": {
        const key =
          action === "timeline.code.wrap"
            ? String(field(payload, "key"))
            : focusedCode(wideCode().filter((block) => block.wraps))?.key;
        if (key === undefined) return false;
        const offsets = new Map(view.codeOffsets);
        offsets.delete(key);
        setView({
          unwrappedCode: toggled(view.unwrappedCode, key),
          codeOffsets: offsets,
          codeFocus: key,
        });
        return true;
      }
      // Alt+←/→ slide the focused unwrapped block, as ←/→ slide the planner's list; the wheel
      // slides the block under the pointer (`key`, `by` ±1 steps) and makes it the focused one.
      case "timeline.code.panLeft":
      case "timeline.code.panRight":
      case "timeline.code.pan": {
        const named = action === "timeline.code.pan" ? String(field(payload, "key")) : null;
        const block = named === null ? focusedCode() : wideCode().find((b) => b.key === named);
        if (!block || (block.wraps && !view.unwrappedCode.has(block.key))) return false;
        const at = view.codeOffsets.get(block.key) ?? 0;
        const direction =
          named !== null
            ? Number(field(payload, "by")) < 0
              ? -1
              : 1
            : action === "timeline.code.panLeft"
              ? -1
              : 1;
        const offsets = new Map(view.codeOffsets).set(
          block.key,
          Math.max(0, Math.min(block.farthest, at + direction * CODE_PAN_STEP)),
        );
        setView({ codeOffsets: offsets, codeFocus: block.key });
        return true;
      }
      case "timeline.diagram.toggle":
        setView({ diagramSources: toggled(view.diagramSources, String(field(payload, "key"))) });
        return true;
      case "timeline.reply.copy": {
        const reply = latestReply();
        if (reply) copy(reply.text, "Reply");
        return true;
      }
      case "image.open":
        openImage(field(payload, "id"));
        return true;
      case "image.previous":
        stepImage(-1);
        return true;
      case "image.next":
        stepImage(1);
        return true;
      case "image.close":
        closeImage();
        return true;
      case "link.open": {
        const url = field(payload, "url");
        if (typeof url === "string") store.setStatus(url, "info");
        return true;
      }
      case "diff.open": {
        const turnCount = field(payload, "turnCount");
        const path = field(payload, "path");
        openDiff(
          typeof turnCount === "number" ? turnCount : null,
          typeof path === "string" ? path : null,
        );
        return true;
      }
      case "diff.item":
        openCallDiff(String(field(payload, "id")));
        return true;
      // The file named, else the one Tab is on, in the file viewer.
      case "diff.openFile": {
        const key = field(payload, "key");
        const file = shownDiffFiles().find((shown) =>
          typeof key === "string" ? shown.key === key : shown.current,
        );
        if (file?.openPath) options.openFile?.(file.openPath);
        return true;
      }
      case "diff.all":
        openDiff(null, null);
        return true;
      case "diff.toggleView":
        diff = { ...diff, view: diff.view === "unified" ? "split" : "unified" };
        publishDiff();
        return true;
      case "diff.next":
        moveDiff(1);
        return true;
      case "diff.previous":
        moveDiff(-1);
        return true;
      case "diff.nextFile":
        moveDiffFile(1);
        return true;
      case "diff.previousFile":
        moveDiffFile(-1);
        return true;
      case "diff.toggleFile": {
        const key = field(payload, "key");
        toggleDiffFile(typeof key === "string" ? key : undefined);
        return true;
      }
      case "diff.close":
        closeDiff();
        return true;
      // A page takes the pane; `resumeDiff` brings the diff back once the page closes.
      case "diff.leave":
        leaveDiff(detail?.id);
        return true;
      case "diff.refresh":
        // The same scope again, kept on screen while it loads.
        if (!diff.open) return false;
        loadDiff(true);
        return true;
      case "checkpoint.revert.open":
        openRevert();
        return true;
      case "checkpoint.edit.open":
        openEdit();
        return true;
      case "checkpoint.edit.message":
        editFrom(String(field(payload, "id")));
        return true;
      case "checkpoint.edit.files":
        editFiles = !editFiles;
        publishRevert();
        return true;
      case "checkpoint.revert.move": {
        const count = editing ? editable().length : checkpoints().length;
        if (count > 0) {
          const delta = Number(field(payload, "delta") ?? 1) < 0 ? -1 : 1;
          revertIndex = (revertIndex + delta + count) % count;
          // Moving on to another checkpoint takes the question back.
          revertConfirming = false;
        }
        publishRevert();
        return true;
      }
      case "checkpoint.revert.confirm":
        confirmRevert();
        return true;
      case "checkpoint.revert.cancel":
        closeRevert();
        return true;
      case "thread.alerts.toggleMute": {
        if (viewedThreadId === null) return true;
        const title = detail?.id === viewedThreadId ? detail.title : "this thread";
        if (muted.delete(viewedThreadId)) {
          store.setStatus(`Alerts unmuted for ${title}.`, "success");
        } else {
          muted.add(viewedThreadId);
          // An alert already up for it goes with the mute.
          alerts = alerts.filter((alert) => alert.threadId !== viewedThreadId);
          publishNotifications();
          store.setStatus(`Alerts muted for ${title}.`, "success");
        }
        mutedStore.save([...muted]);
        return true;
      }
      case "notification.dismiss":
        dismissAlert(field(payload, "id"));
        return true;
      case "notification.action": {
        const alert = alerts.find((entry) => entry.id === field(payload, "id"));
        if (!alert) return true;
        dismissAlert(alert.id);
        if (field(payload, "actionId") === OPEN_THREAD_ACTION) {
          store.select({ kind: "thread", id: alert.threadId });
        }
        return true;
      }
      default:
        return false;
    }
  };

  publishDiff();
  publishRevert();
  state.set("imageViewer", imageViewer);

  return {
    sync,
    showFound,
    showSaid,
    alertsChanged: publishNotifications,
    keysChanged: () => {
      publishInteraction();
      publishTimeline();
    },
    // An answer on its way when the connection dropped may never have arrived: what
    // the MC still asks can be answered again, and it refuses a second answer.
    connectionLost: () => {
      if (answeringApprovals.size === 0) return;
      answeringApprovals.clear();
      publishTimeline();
    },
    setPaneWidth: (width) => {
      const nextComposerWidth = options.composerWidth?.() ?? 0;
      if (nextComposerWidth !== composerWidth) {
        composerWidth = nextComposerWidth;
        publishQuestion();
      }
      if (width === paneWidth) return;
      paneWidth = width;
      publishTimeline();
    },
    dispatch,
    composeMode,
    terminalResized: publishQuestion,
    resize: () => {
      publishQuestion();
      if (imageViewer) viewImage(shownImages);
    },
    paneReplaced: () => diff.open || imageViewer !== null,
    diffOpen: () => diff.open,
    resumeDiff,
    showReview,
    modelsChanged: () => {
      if (diff.open && options.commitDiffs?.() !== shownCommits) publishDiff();
      if (rowFacts() !== shownRow) {
        publishTimeline();
        publishQuestion();
      }
      if (question.customAnswer.includes("$")) publishUserInput();
    },
    turnInterrupted: (turnId) => {
      interruptedTurns.add(turnId);
    },
    paletteCommands,
    answers: () => {
      holdAnswer();
      return new Map(heldAnswers);
    },
    forgetThread,
    dispose: () => {
      child?.stop();
      away.follow(new Set());
      automations.dispose();
      setupBase.follow(null);
      catchUp.stop();
      if (copiedTimer) clearTimeout(copiedTimer);
      dropCommandOutputs();
      stopDiagrams();
      stopCodeColours();
    },
    settled: async () => {
      await attachments.settled();
      await diagrams.settled();
      await codeColours.settled();
    },
    addAnswerContext,
    openAnswer,
    attachToAnswer,
    answerFiles: () =>
      [question, ...heldAnswers.values()].flatMap(({ files, threadId }) =>
        threadId === null
          ? []
          : Object.values(files).flatMap((held) => held.map((file) => ({ file, threadId }))),
      ),
    uploadsChanged: () => {
      publishTimeline();
      publishQuestion();
    },
    declineApprovals,
    childQuestion: () => {
      const current = activeQuestion()?.questions[question.questionIndex];
      return current && question.fromChild
        ? { text: `${childName()} asks: ${current.question}`, open: !question.deferred }
        : null;
    },
    question: () => {
      const current = activeQuestion()?.questions[question.questionIndex];
      return current && !question.deferred
        ? {
            // The rows the panel asks for: its options, and the comments and files under them.
            visibleOptions:
              Math.min(current.options.length, questionRoom(current).window) +
              (question.comments[current.id]?.length ?? 0) +
              (question.files[current.id]?.length ?? 0),
            primary: answerButton(),
            ready: answerOf(current) !== null,
            files: question.files[current.id] ?? [],
          }
        : null;
    },
  };
}
